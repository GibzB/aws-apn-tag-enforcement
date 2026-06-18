# AWS APN Partner Tag Enforcement

**Kitsilano Technologies LTD** — Enforce the AWS Partner Network revenue attribution tag across all accounts, all services, all regions. No untagged resources.

---

## Tag

```
Key:   aws-apn-id
Value: pc:5i1utb02rokp4sr02uxk93pzx
```

---

## Enforcement Approach

Four layers ensure no resource exists without the tag:

| Layer | What It Does | Covers |
|-------|--------------|--------|
| **SCP** | Hard block — denies resource creation without the correct tag, denies wrong values, denies tag removal | All member accounts in the org |
| **Tag Policy** | Compliance reporting in the Organizations dashboard | Entire org |
| **AWS Config + Auto-Remediation** | Scans continuously, auto-applies the tag to non-compliant resources | All accounts (including management account) |
| **EventBridge + Lambda** | Catches resource creation in real-time and tags instantly — safety net for service-linked roles and automation that bypass SCPs | All accounts (including management account) |

**Why the management account needs Config + Lambda separately:** SCPs do not apply to the management account, so those layers provide enforcement there.

---

## Files

| File | Purpose | Deploy To |
|------|---------|-----------|
| `cfn-execution-role.yaml` | CloudFormation service role (deploy first) | Each account, one-time setup |
| `cfn-org-tag-policy.yaml` | SCP + Tag Policy attached to the org root | Management account (single stack) |
| `cfn-tag-enforcement-stackset.yaml` | Config rule + Lambda + EventBridge + SNS alerts | All org accounts (StackSet) + management account (direct stack) |
| `cfn-tag-enforcement-standalone.yaml` | Full enforcement for accounts outside the org | Each standalone account (direct stack) |
| `tag-existing-resources.sh` | Bulk-tag all existing untagged resources | Run per account |
| `runbook.md` | Step-by-step deployment guide | Reference |

---

## Prerequisites

| Requirement | Why | How to Check |
|-------------|-----|--------------|
| Tag Policies enabled (Organizations) | Tag compliance reporting | Organizations → Policies → Tag policies |
| SCPs enabled (Organizations) | Block untagged resource creation | Organizations → Policies → SCPs |
| AWS Config running (all accounts/regions) | Detects non-compliant resources + auto-remediation | Config → Settings → Recorder ON |
| CloudTrail enabled (all accounts) | EventBridge real-time detection needs it | CloudTrail → Trails → trail exists |
| Organization Root ID (`r-xxxx`) | Needed as parameter for org template | Organizations → AWS accounts |

See `runbook.md` for step-by-step instructions to enable Config and CloudTrail if not already set up.

---

## Deployment

### 0. Permissions Setup (Do This First)

Deploy `cfn-execution-role.yaml` in the management account (and any standalone accounts). This creates a CloudFormation service role so deployers don't need admin access personally.

**Console:** CloudFormation → Create stack → Upload `cfn-execution-role.yaml` → Stack name: `apn-tag-cfn-role` → Acknowledge IAM → Create

After this, when deploying any enforcement stack via console, select **APNTagEnforcementCFNRole** under **Permissions** on the "Configure stack options" page.

### 1. Org-Level Policies (Management Account)

Requires your Organization Root ID (`r-xxxx` — find in AWS Organizations → AWS accounts).

```bash
aws cloudformation create-stack \
  --stack-name apn-tag-org-enforcement \
  --template-body file://cfn-org-tag-policy.yaml \
  --parameters \
    ParameterKey=OrganizationRootId,ParameterValue=r-XXXX \
  --capabilities CAPABILITY_NAMED_IAM \
  --region eu-west-1
```

### 2. Config + Auto-Remediation (All Org Accounts via StackSet)

```bash
aws cloudformation create-stack-set \
  --stack-set-name apn-tag-config-enforcement \
  --template-body file://cfn-tag-enforcement-stackset.yaml \
  --parameters \
    ParameterKey=NotificationEmail,ParameterValue=alice.nyaga@kitstek.com \
  --capabilities CAPABILITY_NAMED_IAM \
  --permission-model SERVICE_MANAGED \
  --auto-deployment Enabled=true,RetainStacksOnAccountRemoval=false

aws cloudformation create-stack-instances \
  --stack-set-name apn-tag-config-enforcement \
  --deployment-targets OrganizationalUnitIds=ou-XXXX \
  --regions eu-west-1 us-east-1
```

> Add all regions where you have or expect resources. Primary is `eu-west-1` but include others as needed.

**Also deploy directly to the management account** (StackSets skip it):

```bash
aws cloudformation create-stack \
  --stack-name apn-tag-config-enforcement \
  --template-body file://cfn-tag-enforcement-stackset.yaml \
  --parameters \
    ParameterKey=NotificationEmail,ParameterValue=alice.nyaga@kitstek.com \
  --capabilities CAPABILITY_NAMED_IAM
```

### 3. Tag Existing Resources

```bash
./tag-existing-resources.sh --dry-run   # Preview
./tag-existing-resources.sh             # Apply
```

For other accounts, assume-role first:

```bash
CREDS=$(aws sts assume-role \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/OrganizationAccountAccessRole \
  --role-session-name tagging)

export AWS_ACCESS_KEY_ID=$(echo $CREDS | jq -r '.Credentials.AccessKeyId')
export AWS_SECRET_ACCESS_KEY=$(echo $CREDS | jq -r '.Credentials.SecretAccessKey')
export AWS_SESSION_TOKEN=$(echo $CREDS | jq -r '.Credentials.SessionToken')

./tag-existing-resources.sh
```

### 4. Standalone Accounts (Outside the Org)

```bash
aws cloudformation create-stack \
  --stack-name apn-tag-enforcement \
  --template-body file://cfn-tag-enforcement-standalone.yaml \
  --parameters \
    ParameterKey=NotificationEmail,ParameterValue=admin@kitstek.com \
  --capabilities CAPABILITY_NAMED_IAM
```

After deploying, add all IAM users to the `APNTagEnforcement` group (created by the stack). Group policies bypass the 10-policy-per-user limit. Then run `./tag-existing-resources.sh`.

```bash
for user in $(aws iam list-users --query 'Users[].UserName' --output text); do
  aws iam add-user-to-group --user-name "$user" --group-name APNTagEnforcement
done
```

---

## Services Covered

EC2 (instances, volumes, VPCs, subnets, security groups, NAT gateways, EIPs, snapshots, network interfaces), RDS, S3, Lambda, DynamoDB, ECS, EKS, SQS, SNS, ALB/NLB, Target Groups, Kinesis, Firehose, ElastiCache, Redshift, KMS, Secrets Manager, CloudWatch Logs, CloudWatch Alarms, EventBridge, API Gateway, Step Functions, CloudFront, ECR, CodeBuild, CodePipeline, Glue, OpenSearch, MSK (Kafka), SageMaker, CloudFormation, AppSync, Amplify

---

## Verification

```bash
# Should FAIL (no tag)
aws ec2 run-instances --image-id ami-xxx --instance-type t3.micro

# Should FAIL (wrong value)
aws ec2 create-vpc --cidr-block 10.0.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=aws-apn-id,Value=wrong}]"

# Should SUCCEED
aws ec2 run-instances --image-id ami-xxx --instance-type t3.micro \
  --tag-specifications "ResourceType=instance,Tags=[{Key=aws-apn-id,Value=pc:5i1utb02rokp4sr02uxk93pzx}]"

# Check Config compliance
aws configservice get-compliance-details-by-config-rule \
  --config-rule-name required-apn-tag \
  --compliance-types NON_COMPLIANT
```

---

## Rollback

```bash
# Immediate: detach SCP
aws organizations detach-policy --policy-id p-XXXX --target-id r-XXXX

# Disable real-time enforcement
aws events disable-rule --name apn-tag-resource-creation-monitor

# Disable auto-remediation
aws configservice delete-remediation-configuration --config-rule-name required-apn-tag
```

Full rollback details in `runbook.md`.

---

## Contacts

| Person | Role |
|--------|------|
| Jean Marie Keny | Project Manager |
| Riffat Manji-Gidoomal | Managing Director |
| Nicanor Maswili | Runbook & Templates |
| Alice Nyaga | Deployment (org accounts) |
| Karen Ngugi | Team |
| Effie Njoki | Team |
