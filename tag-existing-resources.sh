#!/bin/bash
# ================================================================
# tag-existing-resources.sh
#
# Bulk-tags ALL existing resources in the current AWS account with
# the aws-apn-id partner tag. Uses the Resource Groups Tagging API
# to discover and tag resources across all services and regions.
#
# Usage:
#   ./tag-existing-resources.sh                    # All regions
#   ./tag-existing-resources.sh --region eu-west-1 # Single region
#   ./tag-existing-resources.sh --dry-run          # Preview only
#
# Prerequisites:
#   - AWS CLI v2 configured with valid credentials
#   - jq installed (sudo apt install jq)
#   - Permissions: tag:GetResources, tag:TagResources, plus
#     service-specific tagging permissions
# ================================================================

set -euo pipefail

# ---- Configuration ----
TAG_KEY="aws-apn-id"
TAG_VALUE="pc:5i1utb02rokp4sr02uxk93pzx"
DRY_RUN=false
REGION=""
TOTAL_TAGGED=0
TOTAL_ALREADY_TAGGED=0
TOTAL_FAILED=0
LOG_FILE="tag-enforcement-$(date +%Y%m%d-%H%M%S).log"

# ---- Argument Parsing ----
while [[ $# -gt 0 ]]; do
    case $1 in
        --region)
            REGION="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Tags all existing AWS resources with the APN partner tag."
            echo ""
            echo "Options:"
            echo "  --region REGION   Target a specific AWS region (default: all regions)"
            echo "  --dry-run         Preview what would be tagged without making changes"
            echo "  --help, -h        Show this help message"
            echo ""
            echo "Tag applied:"
            echo "  Key:   $TAG_KEY"
            echo "  Value: $TAG_VALUE"
            echo ""
            echo "Output:"
            echo "  Results are logged to tag-enforcement-YYYYMMDD-HHMMSS.log"
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1"
            echo "Run with --help for usage information."
            exit 1
            ;;
    esac
done

# ---- Output Formatting ----
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

log() {
    local level=$1
    shift
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
    echo "$msg" >> "$LOG_FILE"

    case $level in
        INFO)  echo -e "${GREEN}[INFO]${NC}  $*" ;;
        WARN)  echo -e "${YELLOW}[WARN]${NC}  $*" ;;
        ERROR) echo -e "${RED}[ERROR]${NC} $*" ;;
        DRY)   echo -e "${BLUE}[DRY]${NC}   $*" ;;
    esac
}

# ---- Functions ----

check_prerequisites() {
    # Check AWS CLI
    if ! command -v aws &> /dev/null; then
        log ERROR "AWS CLI not found. Install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
        exit 1
    fi

    # Check jq
    if ! command -v jq &> /dev/null; then
        log ERROR "jq not found. Install: sudo apt install jq"
        exit 1
    fi

    # Verify credentials
    local identity
    identity=$(aws sts get-caller-identity 2>/dev/null) || {
        log ERROR "AWS credentials not configured or expired."
        exit 1
    }

    local account_id=$(echo "$identity" | jq -r '.Account')
    local arn=$(echo "$identity" | jq -r '.Arn')
    log INFO "Account:  $account_id"
    log INFO "Identity: $arn"
}

get_regions() {
    if [[ -n "$REGION" ]]; then
        echo "$REGION"
    else
        aws ec2 describe-regions \
            --query 'Regions[?OptInStatus!=`not-opted-in`].RegionName' \
            --output text 2>/dev/null || echo "eu-west-1"
    fi
}

tag_resources_in_region() {
    local region=$1
    local pagination_token=""
    local region_tagged=0
    local region_skipped=0
    local first_page=true

    log INFO "Scanning region: ${BOLD}$region${NC}"

    while true; do
        # Build API call
        local cmd="aws resourcegroupstaggingapi get-resources"
        cmd+=" --region $region"
        cmd+=" --resources-per-page 100"

        if [[ -n "$pagination_token" ]]; then
            cmd+=" --pagination-token \"$pagination_token\""
        fi

        # Get all resources
        local result
        result=$(eval "$cmd" 2>/dev/null) || {
            if [[ "$first_page" == "true" ]]; then
                log WARN "  Cannot access resources in $region (may not be enabled)"
            fi
            return
        }
        first_page=false

        # Find resources missing the tag or with wrong value
        local resources_to_tag
        resources_to_tag=$(echo "$result" | jq -r --arg key "$TAG_KEY" --arg val "$TAG_VALUE" '
            .ResourceTagMappingList[] |
            select(
                (.Tags | map(select(.Key == $key and .Value == $val)) | length) == 0
            ) |
            .ResourceARN
        ' 2>/dev/null)

        # Count already-tagged resources
        local already_tagged
        already_tagged=$(echo "$result" | jq -r --arg key "$TAG_KEY" --arg val "$TAG_VALUE" '
            [.ResourceTagMappingList[] |
            select(
                (.Tags | map(select(.Key == $key and .Value == $val)) | length) > 0
            )] | length
        ' 2>/dev/null)
        region_skipped=$((region_skipped + ${already_tagged:-0}))

        # Tag resources in batches of 20 (API limit)
        if [[ -n "$resources_to_tag" ]]; then
            local batch=()
            while IFS= read -r arn; do
                [[ -z "$arn" ]] && continue
                batch+=("$arn")

                if [[ ${#batch[@]} -eq 20 ]]; then
                    apply_tags "$region" "${batch[@]}"
                    region_tagged=$((region_tagged + ${#batch[@]}))
                    batch=()
                fi
            done <<< "$resources_to_tag"

            # Remaining batch
            if [[ ${#batch[@]} -gt 0 ]]; then
                apply_tags "$region" "${batch[@]}"
                region_tagged=$((region_tagged + ${#batch[@]}))
            fi
        fi

        # Check for next page
        pagination_token=$(echo "$result" | jq -r '.PaginationToken // empty')
        if [[ -z "$pagination_token" ]]; then
            break
        fi
    done

    TOTAL_ALREADY_TAGGED=$((TOTAL_ALREADY_TAGGED + region_skipped))

    if [[ $region_tagged -gt 0 ]]; then
        log INFO "  → Tagged: $region_tagged | Already compliant: $region_skipped"
    else
        log INFO "  → All $region_skipped resources already compliant ✓"
    fi
}

apply_tags() {
    local region=$1
    shift
    local arns=("$@")

    if [[ "$DRY_RUN" == "true" ]]; then
        for arn in "${arns[@]}"; do
            log DRY "Would tag: $arn"
        done
        TOTAL_TAGGED=$((TOTAL_TAGGED + ${#arns[@]}))
        return
    fi

    # Use the Resource Groups Tagging API for batch tagging
    local result
    result=$(aws resourcegroupstaggingapi tag-resources \
        --region "$region" \
        --resource-arn-list "${arns[@]}" \
        --tags "${TAG_KEY}=${TAG_VALUE}" 2>&1) || true

    # Check for failures
    local failures
    failures=$(echo "$result" | jq -r '.FailedResourcesMap | keys[]' 2>/dev/null || echo "")

    if [[ -z "$failures" ]]; then
        TOTAL_TAGGED=$((TOTAL_TAGGED + ${#arns[@]}))
    else
        local fail_count=$(echo "$result" | jq '.FailedResourcesMap | length' 2>/dev/null || echo "0")
        local success_count=$((${#arns[@]} - fail_count))
        TOTAL_TAGGED=$((TOTAL_TAGGED + success_count))
        TOTAL_FAILED=$((TOTAL_FAILED + fail_count))

        while IFS= read -r failed_arn; do
            local error=$(echo "$result" | jq -r --arg arn "$failed_arn" '.FailedResourcesMap[$arn].ErrorMessage // "Unknown error"')
            log ERROR "  Failed: $failed_arn - $error"
        done <<< "$failures"
    fi
}

# ---- Main ----
main() {
    echo ""
    echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║   AWS APN Partner Tag - Bulk Enforcement Script     ║${NC}"
    echo -e "${BOLD}╠══════════════════════════════════════════════════════╣${NC}"
    echo -e "${BOLD}║${NC}  Tag:  ${GREEN}$TAG_KEY${NC} = ${GREEN}$TAG_VALUE${NC}  ${BOLD}║${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${NC}"
    echo ""

    if [[ "$DRY_RUN" == "true" ]]; then
        echo -e "${YELLOW}━━━ DRY RUN MODE ━━━ No changes will be made ━━━${NC}"
        echo ""
    fi

    check_prerequisites
    echo ""

    # Process regions
    local regions
    regions=$(get_regions)
    local region_count=$(echo "$regions" | wc -w)
    log INFO "Processing $region_count region(s)..."
    echo ""

    for region in $regions; do
        tag_resources_in_region "$region"
    done

    # Summary
    echo ""
    echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║                    SUMMARY                          ║${NC}"
    echo -e "${BOLD}╠══════════════════════════════════════════════════════╣${NC}"
    echo -e "${BOLD}║${NC}  Resources tagged:            ${GREEN}$TOTAL_TAGGED${NC}"
    echo -e "${BOLD}║${NC}  Already compliant:           ${GREEN}$TOTAL_ALREADY_TAGGED${NC}"
    echo -e "${BOLD}║${NC}  Failed:                      ${RED}$TOTAL_FAILED${NC}"
    echo -e "${BOLD}║${NC}  Log file:                    ${BLUE}$LOG_FILE${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${NC}"
    echo ""

    if [[ "$DRY_RUN" == "true" ]]; then
        log WARN "This was a DRY RUN. Execute without --dry-run to apply tags."
    fi

    if [[ $TOTAL_FAILED -gt 0 ]]; then
        log ERROR "Some resources failed. Review $LOG_FILE for details."
        log ERROR "Common causes: resource doesn't support tagging, permission issues."
        exit 1
    fi

    log INFO "Complete! All resources are now tagged. ✓"
}

main
