# Runbook: AWS APN Partner Tag Enforcement

## Objective

Ensure **every resource** in **every AWS account** (existing and future) has the following tag applied — with **zero exceptions**:

| Key | Value |
|-----|-------|
| `aws-apn-id` | `pc:5i1utb02rokp4sr02uxk93pzx` |

---

## Enforcement Strategy (Defense in Depth)

Four layers ensure no untagged resource can exist:

| Layer | What It Does | Scope |
|-------|--------------|-------|
| **SCP** | Hard block — denies creation without the tag, denies wrong values, denies tag removal | All org member accounts |
| **Tag Policy** | Compliance reporting in Organizations dashboard | Entire org |
| **AWS Config + Auto-Remediation** | Detects non-compliant resources and auto-applies the tag | All accounts including management |
| **EventBridge + Lambda** | Real-time catch — tags resources the instant they're created | All accounts including management |

**Why the management account needs separate coverage:** SCPs do not apply to the management account. The Config + Lambda layers handle enforcement there.

**Why EventBridge + Lambda on top of SCP:** Service-linked roles and AWS-internal operations can bypass SCPs. The Lambda catches those.

---

## Responsible Parties

| Person | Task | Deadline |
|--------|------|----------|
| **Nicanor Maswili** | Prepare runbook & CloudFormation templates | COB 17 June 2026 |
| **Alice Nyaga** | Apply templates at management account level for org accounts | Tuesday 24 June 2026 |
| **Sysadmin** | Deploy to accounts outside the organisation | Tuesday 24 June 2026 |
| **All** | Status update on all accounts | Friday 20 June 2026 COB |

---

## Prerequisites

These must be in place **before** deploying the enforcement templates:

| Prerequisite | How to Check | How to Enable |
|--------------|--------------|---------------|
| **Tag Policies** enabled | Organizations → Policies → Tag policies | Click "Enable tag policies" |
| **SCPs** enabled | Organizations → Policies → SCPs | Click "Enable service control policies" |
| **AWS Config** running in all accounts + regions | Config → Settings → check Recorder is ON | See "Enabling AWS Config" below |
| **CloudTrail** enabled in all accounts | CloudTrail → Trails → verify a trail exists | See "Enabling CloudTrail" below |
| **Organization Root ID** | Organizations → AWS accounts → Root ID column | Format: `r-xxxx` |
| **OU IDs** for StackSet targets | Organizations → AWS accounts → click into the OU | Format: `ou-xxxx-xxxxxxxx` |

### Enabling AWS Config (per account, per region)

AWS Config must be running in every region where you have resources. Without it, the Config rule and auto-remediation won't work.

**Via Console:** AWS Config → Get started → use defaults → Confirm  
**Via CLI:**
```bash
# 1. Create S3 bucket for Config logs (once per account)
aws s3api create-bucket \
  --bucket config-logs-ACCOUNT_ID \
  --region eu-west-1 \
  --create-bucket-configuration LocationConstraint=eu-west-1

# 2. Apply bucket policy for Config service
aws s3api put-bucket-policy --bucket config-logs-ACCOUNT_ID --policy '{
  "Version":"2012-10-17",
  "Statement":[
    {"Effect":"Allow","Principal":{"Service":"config.amazonaws.com"},"Action":"s3:GetBucketAcl","Resource":"arn:aws:s3:::config-logs-ACCOUNT_ID"},
    {"Effect":"Allow","Principal":{"Service":"config.amazonaws.com"},"Action":"s3:PutObject","Resource":"arn:aws:s3:::config-logs-ACCOUNT_ID/AWSLogs/ACCOUNT_ID/Config/*","Condition":{"StringEquals":{"s3:x-amz-acl":"bucket-owner-full-control"}}}
  ]
}'

# 3. Create Config service role
aws iam create-role --role-name AWSConfigRole \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"config.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

aws iam attach-role-policy --role-name AWSConfigRole \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWS_ConfigRole

# 4. Start the recorder (repeat for each region)
aws configservice put-configuration-recorder \
  --configuration-recorder name=default,roleARN=arn:aws:iam::ACCOUNT_ID:role/AWSConfigRole \
  --recording-group allSupported=true,includeGlobalResourceTypes=true \
  --region eu-west-1

aws configservice put-delivery-channel \
  --delivery-channel name=default,s3BucketName=config-logs-ACCOUNT_ID \
  --region eu-west-1

aws configservice start-configuration-recorder \
  --configuration-recorder-name default \
  --region eu-west-1
```

### Enabling CloudTrail (per account)

CloudTrail is required for the EventBridge + Lambda real-time tagging to work.

**Via Console:** CloudTrail → Create trail → Multi-region → Create  
**Via CLI:**
```bash
# 1. Create S3 bucket for trail logs
aws s3api create-bucket \
  --bucket cloudtrail-logs-ACCOUNT_ID \
  --region eu-west-1 \
  --create-bucket-configuration LocationConstraint=eu-west-1

# 2. Apply bucket policy
aws s3api put-bucket-policy --bucket cloudtrail-logs-ACCOUNT_ID --policy '{
  "Version":"2012-10-17",
  "Statement":[
    {"Effect":"Allow","Principal":{"Service":"cloudtrail.amazonaws.com"},"Action":"s3:GetBucketAcl","Resource":"arn:aws:s3:::cloudtrail-logs-ACCOUNT_ID"},
    {"Effect":"Allow","Principal":{"Service":"cloudtrail.amazonaws.com"},"Action":"s3:PutObject","Resource":"arn:aws:s3:::cloudtrail-logs-ACCOUNT_ID/AWSLogs/ACCOUNT_ID/*","Condition":{"StringEquals":{"s3:x-amz-acl":"bucket-owner-full-control"}}}
  ]
}'

# 3. Create multi-region trail
aws cloudtrail create-trail \
  --name management-trail \
  --s3-bucket-name cloudtrail-logs-ACCOUNT_ID \
  --is-multi-region-trail \
  --region eu-west-1

aws cloudtrail start-logging --name management-trail --region eu-west-1
```

---

## Permissions Setup (Do This First)

The enforcement templates create IAM roles, Lambda functions, Config rules, and EventBridge rules. To deploy via the CloudFormation console without needing admin access personally, deploy the execution role first.

### Deploy the CloudFormation Execution Role

Deploy this **once** in the management account. For standalone accounts, deploy it there too before running Phase 4.

**Via Console:**
1. Go to **CloudFormation → Create stack → Upload a template file**
2. Upload `cfn-execution-role.yaml`
3. Stack name: `apn-tag-cfn-role`
4. Acknowledge IAM capabilities → Create stack

**Via CLI:**
```bash
aws cloudformation create-stack \
  --stack-name apn-tag-cfn-role \
  --template-body file://cfn-execution-role.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --region eu-west-1
```

Once deployed, the role `APNTagEnforcementCFNRole` is available. Select it under **Permissions** when creating stacks in the console.

---

## Deployment Steps

All templates can be deployed via the **CloudFormation Console** or CLI. When using the console, always select **APNTagEnforcementCFNRole** under Permissions on the "Configure stack options" page and acknowledge the IAM capabilities checkbox.

---

### Phase 1: Deploy Organization-Level Enforcement (Alice Nyaga)

**Template:** `cfn-org-tag-policy.yaml`  
**Deploy to:** Management account only (single CloudFormation stack)

**Via Console:**
1. Log into the **management account** → CloudFormation → Create stack → Upload template
2. Upload `cfn-org-tag-policy.yaml`
3. Stack name: `apn-tag-org-enforcement`
4. Parameters: enter your Organization Root ID (e.g. `r-ab12`)
5. Permissions: select **APNTagEnforcementCFNRole**
6. Acknowledge IAM capabilities → Create stack

**Via CLI:**
```bash
aws cloudformation create-stack \
  --stack-name apn-tag-org-enforcement \
  --template-body file://cfn-org-tag-policy.yaml \
  --parameters \
    ParameterKey=OrganizationRootId,ParameterValue=r-YOUR_ROOT_ID \
  --capabilities CAPABILITY_NAMED_IAM \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/APNTagEnforcementCFNRole \
  --region eu-west-1
```

**What this creates:**
- Tag Policy attached to the org root (compliance visibility)
- SCP attached to the org root (hard deny on untagged resource creation)
- SCP also blocks wrong tag values and tag removal

**Verify:**
```bash
aws organizations list-policies --filter SERVICE_CONTROL_POLICY
aws organizations list-policies --filter TAG_POLICY
```

---

### Phase 2: Deploy Config + Auto-Remediation to ALL Accounts (Alice Nyaga)

**Template:** `cfn-tag-enforcement-stackset.yaml`  
**Deploy to:** All org accounts (via StackSet) + management account (direct stack)

#### 2a. Deploy StackSet to all member accounts

**Via Console:**
1. In management account → CloudFormation → **StackSets** → Create StackSet
2. Upload `cfn-tag-enforcement-stackset.yaml`
3. StackSet name: `apn-tag-config-enforcement`
4. Parameters: enter notification email (or leave blank to skip alerts)
5. Permissions: choose **Service-managed permissions**
6. Deployment targets: select your root OU (deploys to all accounts)
7. Regions: select **all regions where you have resources** (e.g. `eu-west-1`, `us-east-1`, `af-south-1`, etc.)
8. Under Deployment options: enable **Automatic deployment** (so new accounts get it too)
9. Acknowledge IAM capabilities → Create StackSet

**Via CLI:**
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
  --deployment-targets OrganizationalUnitIds=ou-YOUR_ROOT_OU \
  --regions eu-west-1 us-east-1 \
  --operation-preferences RegionConcurrencyType=PARALLEL,MaxConcurrentPercentage=100
```

> **Note:** Add all regions where you have or may have resources. The primary region is `eu-west-1` but include others as needed (e.g. `us-east-1` for global services like IAM/CloudFront, `af-south-1` if used).

#### 2b. Deploy directly to management account (StackSets skip it)

**Via Console:**
1. Still in the management account → CloudFormation → Create stack → Upload template
2. Upload `cfn-tag-enforcement-stackset.yaml`
3. Stack name: `apn-tag-config-enforcement`
4. Parameters: enter notification email (or leave blank)
5. Permissions: select **APNTagEnforcementCFNRole**
6. Acknowledge IAM capabilities → Create stack

**Via CLI:**
```bash
aws cloudformation create-stack \
  --stack-name apn-tag-config-enforcement \
  --template-body file://cfn-tag-enforcement-stackset.yaml \
  --parameters \
    ParameterKey=NotificationEmail,ParameterValue=alice.nyaga@kitstek.com \
  --capabilities CAPABILITY_NAMED_IAM \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/APNTagEnforcementCFNRole \
  --region eu-west-1
```

**Verify:**
```bash
# Check StackSet deployment
aws cloudformation describe-stack-set-operation \
  --stack-set-name apn-tag-config-enforcement \
  --operation-id OPERATION_ID

# Check Config rule
aws configservice describe-compliance-by-config-rule \
  --config-rule-names required-apn-tag
```

---

### Phase 3: Tag ALL Existing Resources

The AWS Config auto-remediation will handle this automatically, but it processes resources as they're evaluated (can take up to 24 hours for full coverage).

**For immediate full coverage**, run the bulk tagging script:

```bash
# Dry run first (shows what would be tagged)
./tag-existing-resources.sh --dry-run

# Apply to all regions
./tag-existing-resources.sh

# Or target specific region
./tag-existing-resources.sh --region eu-west-1
```

**For multiple accounts, use assume-role:**

```bash
# Get temporary credentials for each account
CREDS=$(aws sts assume-role \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/OrganizationAccountAccessRole \
  --role-session-name tag-enforcement)

export AWS_ACCESS_KEY_ID=$(echo $CREDS | jq -r '.Credentials.AccessKeyId')
export AWS_SECRET_ACCESS_KEY=$(echo $CREDS | jq -r '.Credentials.SecretAccessKey')
export AWS_SESSION_TOKEN=$(echo $CREDS | jq -r '.Credentials.SessionToken')

./tag-existing-resources.sh
```

---

### Phase 4: Standalone Accounts (Sysadmin)

**Template:** `cfn-tag-enforcement-standalone.yaml`  
**Deploy to:** Each account not in the organization

**Pre-requisite:** Deploy `cfn-execution-role.yaml` first in each standalone account (one-time setup by someone with IAM admin).

**Via Console:**
1. Log into the standalone account → CloudFormation → Create stack → Upload template
2. Upload `cfn-tag-enforcement-standalone.yaml`
3. Stack name: `apn-tag-enforcement`
4. Parameters: enter notification email (or leave blank)
5. Permissions: select **APNTagEnforcementCFNRole**
6. Acknowledge IAM capabilities → Create stack

**Via CLI:**
```bash
aws cloudformation create-stack \
  --stack-name apn-tag-enforcement \
  --template-body file://cfn-tag-enforcement-standalone.yaml \
  --parameters \
    ParameterKey=NotificationEmail,ParameterValue=admin@kitstek.com \
  --capabilities CAPABILITY_NAMED_IAM \
  --role-arn arn:aws:iam::ACCOUNT_ID:role/APNTagEnforcementCFNRole \
  --region eu-west-1
```

**IMPORTANT:** After deploying, add all IAM users to the `APNTagEnforcement` group. The group has the deny policy attached — and **group policies don't count toward the 10-policy-per-user limit**, so you won't hit quota issues.

```bash
# Add all users to the enforcement group
for user in $(aws iam list-users --query 'Users[].UserName' --output text); do
  aws iam add-user-to-group \
    --user-name "$user" \
    --group-name APNTagEnforcement
done
```

For IAM roles (used by services/applications), attach the policy directly:

```bash
# Attach to roles (skip service-linked roles)
for role in $(aws iam list-roles --query 'Roles[?!starts_with(Path, `/aws-service-role/`)].RoleName' --output text); do
  aws iam attach-role-policy \
    --role-name "$role" \
    --policy-arn arn:aws:iam::ACCOUNT_ID:policy/RequireAPNTagPolicy
done
```

Then run the bulk tagging script:

```bash
./tag-existing-resources.sh
```

---

## Verification Checklist

Run these checks after deployment to confirm full enforcement:

### 1. Verify SCP Blocks Untagged Resources
```bash
# This SHOULD fail with AccessDenied
aws ec2 run-instances \
  --image-id ami-12345678 \
  --instance-type t3.micro \
  --subnet-id subnet-xxxxx

# This SHOULD succeed
aws ec2 run-instances \
  --image-id ami-12345678 \
  --instance-type t3.micro \
  --subnet-id subnet-xxxxx \
  --tag-specifications "ResourceType=instance,Tags=[{Key=aws-apn-id,Value=pc:5i1utb02rokp4sr02uxk93pzx}]"
```

### 2. Verify Wrong Value Is Blocked
```bash
# This SHOULD fail (wrong value)
aws s3api create-bucket \
  --bucket test-wrong-value-bucket \
  --create-bucket-configuration LocationConstraint=eu-west-1 \
  --object-lock-enabled-for-bucket \
  --region eu-west-1

# This SHOULD also fail (wrong tag value)
aws ec2 create-vpc --cidr-block 10.0.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=aws-apn-id,Value=wrong-value}]"
```

### 3. Verify Tag Removal Is Blocked
```bash
# This SHOULD fail
aws ec2 delete-tags --resources i-xxxxx --tags Key=aws-apn-id
```

### 4. Check Config Compliance
```bash
aws configservice get-compliance-details-by-config-rule \
  --config-rule-name required-apn-tag \
  --compliance-types NON_COMPLIANT \
  --query 'EvaluationResults[].EvaluationResultIdentifier.EvaluationResultQualifier.ResourceId'
```

### 5. Check Tag Policy Compliance (Org level)
- AWS Console → Organizations → Policies → Tag policies → View compliance

---

## Monitoring & Ongoing Compliance

| Check | Frequency | How |
|-------|-----------|-----|
| Config rule compliance | Daily | AWS Config dashboard |
| Tag Policy compliance | Weekly | Organizations console |
| SNS alerts | Real-time | Email notifications on drift |
| Lambda invocations | Weekly | CloudWatch metrics for `apn-tag-realtime-enforcer` |

---

## Troubleshooting

### "Access Denied" when creating resources with the tag
- Ensure the tag VALUE is exactly `pc:5i1utb02rokp4sr02uxk93pzx` (case-sensitive)
- Check there are no spaces before/after the value

### Config rule shows NON_COMPLIANT but no remediation
- Check the `APNTagRemediationRole` has proper permissions
- Check SSM Automation execution history: Systems Manager → Automation → Execution history
- Some resource types need time for Config to re-evaluate after tagging

### Resources in management account aren't blocked
- This is expected — SCPs don't apply to management accounts
- The Config rule + Lambda provide enforcement for management account
- Consider restricting direct access to the management account

### Lambda not tagging new resources
- Verify CloudTrail is enabled and delivering events to EventBridge
- Check Lambda CloudWatch logs: `/aws/lambda/apn-tag-realtime-enforcer`
- Ensure the EventBridge rule is in ENABLED state

---

## Rollback Procedure

If the enforcement causes operational issues:

### Immediate Relief (< 5 minutes)
```bash
# Detach the SCP (stops blocking new resources)
aws organizations detach-policy \
  --policy-id p-POLICY_ID \
  --target-id r-ROOT_ID
```

### Disable Auto-Remediation
```bash
# Disable the Config remediation
aws configservice delete-remediation-configuration \
  --config-rule-name required-apn-tag
```

### Disable Real-Time Enforcement
```bash
# Disable the EventBridge rule
aws events disable-rule --name apn-tag-resource-creation-monitor
```

### Full Rollback
```bash
# Delete org-level stack
aws cloudformation delete-stack --stack-name apn-tag-org-enforcement

# Delete StackSet instances then StackSet
aws cloudformation delete-stack-instances \
  --stack-set-name apn-tag-config-enforcement \
  --deployment-targets OrganizationalUnitIds=ou-xxxx \
  --regions eu-west-1 us-east-1 \
  --no-retain-stacks

aws cloudformation delete-stack-set --stack-set-name apn-tag-config-enforcement
```

---

## Notes

- The tag key `aws-apn-id` is an AWS Partner Network identifier used for revenue attribution
- This tag does NOT affect resource functionality — it's metadata only
- The tag will appear on cost reports and can be used for cost allocation
- Some AWS-managed resources (CloudWatch metrics, default VPCs, etc.) cannot be tagged — these are excluded
- New accounts added to the Organization will automatically get enforcement via StackSet auto-deployment
