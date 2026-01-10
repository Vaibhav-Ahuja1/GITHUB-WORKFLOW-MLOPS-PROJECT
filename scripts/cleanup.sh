#!/bin/bash

# Cleanup Script - Delete all Phase 1 infrastructure
# ⚠️  WARNING: This will permanently delete all resources

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo -e "${RED}╔═══════════════════════════════════════════════════════════╗${NC}"
echo -e "${RED}║                                                           ║${NC}"
echo -e "${RED}║              ⚠️  WARNING: DESTRUCTIVE ACTION ⚠️           ║${NC}"
echo -e "${RED}║                                                           ║${NC}"
echo -e "${RED}║  This will permanently delete ALL infrastructure:        ║${NC}"
echo -e "${RED}║  - VPCs and networking                                    ║${NC}"
echo -e "${RED}║  - S3 buckets and all data                                ║${NC}"
echo -e "${RED}║  - GitHub runner                                          ║${NC}"
echo -e "${RED}║  - CloudWatch logs                                        ║${NC}"
echo -e "${RED}║  - Secrets Manager secrets                                ║${NC}"
echo -e "${RED}║                                                           ║${NC}"
echo -e "${RED}╚═══════════════════════════════════════════════════════════╝${NC}"

echo ""

# Load configuration
if [ -f "$SCRIPT_DIR/account-config.env" ]; then
    source "$SCRIPT_DIR/account-config.env"
    echo "Configuration loaded:"
    echo "  Account: $AWS_ACCOUNT_ID"
    echo "  Region: $AWS_REGION"
    echo "  Project: $PROJECT_NAME"
else
    echo -e "${YELLOW}Configuration file not found${NC}"
    echo "Using defaults:"
    AWS_REGION=${AWS_REGION:-us-east-1}
    PROJECT_NAME=${PROJECT_NAME:-mlops}
    echo "  Region: $AWS_REGION"
    echo "  Project: $PROJECT_NAME"
fi

echo ""
echo -e "${RED}Type 'DELETE' (in capitals) to confirm deletion:${NC}"
read -r CONFIRMATION

if [ "$CONFIRMATION" != "DELETE" ]; then
    echo -e "${GREEN}Cleanup cancelled. No changes made.${NC}"
    exit 0
fi

echo ""
echo -e "${YELLOW}Starting cleanup process...${NC}"
echo ""

# Function to delete stack and wait
delete_stack() {
    local STACK_NAME=$1
    local DESCRIPTION=$2
    
    echo -n "Deleting $DESCRIPTION... "
    
    if aws cloudformation describe-stacks \
        --stack-name $STACK_NAME \
        --region $AWS_REGION &>/dev/null; then
        
        aws cloudformation delete-stack \
            --stack-name $STACK_NAME \
            --region $AWS_REGION
        
        echo -e "${YELLOW}Waiting...${NC}"
        
        aws cloudformation wait stack-delete-complete \
            --stack-name $STACK_NAME \
            --region $AWS_REGION 2>/dev/null || true
        
        echo -e "${GREEN}✓ Deleted${NC}"
    else
        echo -e "${YELLOW}⏭ Not found${NC}"
    fi
}

# Step 1: Delete GitHub Runner
echo -e "${BLUE}=== Step 1/6: Deleting GitHub Runner ===${NC}"
delete_stack "${PROJECT_NAME}-github-runner" "GitHub runner"

# Step 2: Empty and Delete S3 Buckets
echo ""
echo -e "${BLUE}=== Step 2/6: Deleting S3 Buckets ===${NC}"
echo -e "${YELLOW}⚠️  This will permanently delete all data in S3 buckets${NC}"

for BUCKET in cfn-templates artifacts models data logs; do
    BUCKET_NAME="${PROJECT_NAME}-${BUCKET}-${AWS_ACCOUNT_ID}"
    
    echo -n "Emptying $BUCKET_NAME... "
    
    if aws s3 ls s3://$BUCKET_NAME 2>/dev/null; then
        # Delete all objects and versions
        aws s3 rm s3://$BUCKET_NAME --recursive --quiet 2>/dev/null || true
        
        # Delete all versions
        aws s3api list-object-versions \
            --bucket $BUCKET_NAME \
            --query 'Versions[].{Key:Key,VersionId:VersionId}' \
            --output json 2>/dev/null | \
        jq -r '.[] | "--key \"" + .Key + "\" --version-id \"" + .VersionId + "\""' | \
        xargs -I {} aws s3api delete-object --bucket $BUCKET_NAME {} 2>/dev/null || true
        
        # Delete delete markers
        aws s3api list-object-versions \
            --bucket $BUCKET_NAME \
            --query 'DeleteMarkers[].{Key:Key,VersionId:VersionId}' \
            --output json 2>/dev/null | \
        jq -r '.[] | "--key \"" + .Key + "\" --version-id \"" + .VersionId + "\""' | \
        xargs -I {} aws s3api delete-object --bucket $BUCKET_NAME {} 2>/dev/null || true
        
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${YELLOW}⏭ Not found${NC}"
    fi
done

# Delete S3 stack
delete_stack "${PROJECT_NAME}-s3-buckets" "S3 buckets stack"

# Step 3: Delete Environment VPCs
echo ""
echo -e "${BLUE}=== Step 3/6: Deleting Environment VPCs ===${NC}"

for ENV in dev staging prod; do
    # Delete VPC peering connections first
    echo -n "Deleting $ENV VPC peering... "
    PEERING_ID=$(aws ec2 describe-vpc-peering-connections \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-${ENV}-to-shared" \
        --query 'VpcPeeringConnections[0].VpcPeeringConnectionId' \
        --output text \
        --region $AWS_REGION 2>/dev/null || echo "None")
    
    if [ "$PEERING_ID" != "None" ] && [ -n "$PEERING_ID" ]; then
        aws ec2 delete-vpc-peering-connection \
            --vpc-peering-connection-id $PEERING_ID \
            --region $AWS_REGION &>/dev/null || true
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${YELLOW}⏭${NC}"
    fi
    
    # Delete VPC stack
    delete_stack "${PROJECT_NAME}-vpc-${ENV}" "$ENV VPC"
done

# Step 4: Delete Shared Network
echo ""
echo -e "${BLUE}=== Step 4/6: Deleting Shared Network ===${NC}"
delete_stack "${PROJECT_NAME}-shared-network" "Shared network"

# Step 5: Delete CloudWatch Log Groups
echo ""
echo -e "${BLUE}=== Step 5/6: Deleting CloudWatch Log Groups ===${NC}"

LOG_GROUPS=(
    "/aws/ec2/${PROJECT_NAME}-github-runner"
    "/aws/vpc/flowlogs/${PROJECT_NAME}-shared"
    "/aws/vpc/flowlogs/${PROJECT_NAME}-dev"
    "/aws/vpc/flowlogs/${PROJECT_NAME}-staging"
    "/aws/vpc/flowlogs/${PROJECT_NAME}-prod"
)

for LOG_GROUP in "${LOG_GROUPS[@]}"; do
    echo -n "Deleting log group $LOG_GROUP... "
    if aws logs describe-log-groups \
        --log-group-name-prefix "$LOG_GROUP" \
        --region $AWS_REGION 2>/dev/null | grep -q "$LOG_GROUP"; then
        
        aws logs delete-log-group \
            --log-group-name "$LOG_GROUP" \
            --region $AWS_REGION 2>/dev/null || true
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${YELLOW}⏭ Not found${NC}"
    fi
done

# Step 6: Delete Secrets
echo ""
echo -e "${BLUE}=== Step 6/6: Deleting Secrets ===${NC}"

echo -n "Deleting GitHub token secret... "
if aws secretsmanager describe-secret \
    --secret-id ${PROJECT_NAME}/github-runner-token \
    --region $AWS_REGION &>/dev/null; then
    
    aws secretsmanager delete-secret \
        --secret-id ${PROJECT_NAME}/github-runner-token \
        --force-delete-without-recovery \
        --region $AWS_REGION &>/dev/null || true
    echo -e "${GREEN}✓${NC}"
else
    echo -e "${YELLOW}⏭ Not found${NC}"
fi

# Summary
echo ""
echo -e "${GREEN}╔═══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                                                           ║${NC}"
echo -e "${GREEN}║              Cleanup Complete! ✓                          ║${NC}"
echo -e "${GREEN}║                                                           ║${NC}"
echo -e "${GREEN}╚═══════════════════════════════════════════════════════════╝${NC}"

echo ""
echo -e "${BLUE}=== Cleanup Summary ===${NC}"
echo ""
echo "Deleted resources:"
echo "  ✓ GitHub runner and ASG"
echo "  ✓ S3 buckets and all data"
echo "  ✓ Environment VPCs (dev, staging, prod)"
echo "  ✓ Shared network and NAT Gateway"
echo "  ✓ CloudWatch log groups"
echo "  ✓ Secrets Manager secrets"
echo ""

echo -e "${YELLOW}Verification:${NC}"
echo ""
echo "Check remaining stacks:"
echo "  aws cloudformation list-stacks \\"
echo "    --stack-status-filter CREATE_COMPLETE \\"
echo "    --query 'StackSummaries[?starts_with(StackName, \`${PROJECT_NAME}\`)].StackName'"
echo ""
echo "Check S3 buckets:"
echo "  aws s3 ls | grep ${PROJECT_NAME}-"
echo ""

echo -e "${GREEN}All Phase 1 infrastructure has been deleted.${NC}"
echo ""

# Optional: Remove config file
echo -e "${YELLOW}Delete configuration file (account-config.env)? [y/N]:${NC}"
read -r DELETE_CONFIG

if [ "$DELETE_CONFIG" = "y" ] || [ "$DELETE_CONFIG" = "Y" ]; then
    rm -f "$SCRIPT_DIR/account-config.env"
    echo -e "${GREEN}✓ Configuration file deleted${NC}"
else
    echo "Configuration file kept for reference"
fi

echo ""
echo -e "${BLUE}To redeploy infrastructure:${NC}"
echo "  ./deploy-phase1-single-account.sh"
echo ""