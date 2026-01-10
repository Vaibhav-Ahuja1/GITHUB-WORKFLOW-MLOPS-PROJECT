#!/bin/bash

# Validate Infrastructure Deployment
# Check that all Phase 1 resources are deployed correctly

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo -e "${BLUE}=== Infrastructure Validation ===${NC}"
echo ""

# Load configuration
if [ -f "$SCRIPT_DIR/account-config.env" ]; then
    source "$SCRIPT_DIR/account-config.env"
    echo "Configuration:"
    echo "  Account: $AWS_ACCOUNT_ID"
    echo "  Region: $AWS_REGION"
    echo "  Project: $PROJECT_NAME"
else
    AWS_REGION=${AWS_REGION:-us-east-1}
    PROJECT_NAME=${PROJECT_NAME:-mlops}
    echo "Using defaults:"
    echo "  Region: $AWS_REGION"
    echo "  Project: $PROJECT_NAME"
fi

echo ""

PASS=0
FAIL=0
WARN=0

# Function to check stack
check_stack() {
    local STACK_NAME=$1
    local DESCRIPTION=$2
    
    echo -n "  $DESCRIPTION... "
    
    if aws cloudformation describe-stacks \
        --stack-name $STACK_NAME \
        --region $AWS_REGION &>/dev/null; then
        
        STATUS=$(aws cloudformation describe-stacks \
            --stack-name $STACK_NAME \
            --region $AWS_REGION \
            --query 'Stacks[0].StackStatus' \
            --output text)
        
        if [ "$STATUS" = "CREATE_COMPLETE" ] || [ "$STATUS" = "UPDATE_COMPLETE" ]; then
            echo -e "${GREEN}✓ $STATUS${NC}"
            ((PASS++))
        else
            echo -e "${YELLOW}⚠ $STATUS${NC}"
            ((WARN++))
        fi
    else
        echo -e "${RED}✗ Not found${NC}"
        ((FAIL++))
    fi
}

# 1. Check CloudFormation Stacks
echo -e "${BLUE}1. CloudFormation Stacks${NC}"
check_stack "${PROJECT_NAME}-shared-network" "Shared Network"
check_stack "${PROJECT_NAME}-vpc-dev" "Dev VPC"
check_stack "${PROJECT_NAME}-vpc-staging" "Staging VPC"
check_stack "${PROJECT_NAME}-vpc-prod" "Production VPC"
check_stack "${PROJECT_NAME}-s3-buckets" "S3 Buckets"
check_stack "${PROJECT_NAME}-github-runner" "GitHub Runner"

# 2. Check VPCs
echo ""
echo -e "${BLUE}2. VPCs${NC}"

for VPC_NAME in shared dev staging prod; do
    echo -n "  $VPC_NAME VPC... "
    
    VPC_ID=$(aws ec2 describe-vpcs \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-${VPC_NAME}-vpc" \
        --query 'Vpcs[0].VpcId' \
        --output text \
        --region $AWS_REGION 2>/dev/null || echo "None")
    
    if [ "$VPC_ID" != "None" ] && [ -n "$VPC_ID" ]; then
        echo -e "${GREEN}✓ $VPC_ID${NC}"
        ((PASS++))
    else
        echo -e "${RED}✗ Not found${NC}"
        ((FAIL++))
    fi
done

# 3. Check NAT Gateway
echo ""
echo -e "${BLUE}3. NAT Gateway${NC}"
echo -n "  NAT Gateway... "

NAT_ID=$(aws ec2 describe-nat-gateways \
    --filter "Name=tag:Name,Values=${PROJECT_NAME}-shared-nat-gateway" \
    --query 'NatGateways[0].NatGatewayId' \
    --output text \
    --region $AWS_REGION 2>/dev/null || echo "None")

if [ "$NAT_ID" != "None" ] && [ -n "$NAT_ID" ]; then
    NAT_STATE=$(aws ec2 describe-nat-gateways \
        --nat-gateway-ids $NAT_ID \
        --query 'NatGateways[0].State' \
        --output text \
        --region $AWS_REGION)
    
    if [ "$NAT_STATE" = "available" ]; then
        echo -e "${GREEN}✓ $NAT_ID ($NAT_STATE)${NC}"
        ((PASS++))
    else
        echo -e "${YELLOW}⚠ $NAT_ID ($NAT_STATE)${NC}"
        ((WARN++))
    fi
else
    echo -e "${RED}✗ Not found${NC}"
    ((FAIL++))
fi

# 4. Check S3 Buckets
echo ""
echo -e "${BLUE}4. S3 Buckets${NC}"

BUCKETS=("cfn-templates" "artifacts" "models" "data" "logs")

for BUCKET in "${BUCKETS[@]}"; do
    BUCKET_NAME="${PROJECT_NAME}-${BUCKET}-${AWS_ACCOUNT_ID}"
    echo -n "  $BUCKET_NAME... "
    
    if aws s3 ls s3://$BUCKET_NAME 2>/dev/null; then
        VERSIONING=$(aws s3api get-bucket-versioning \
            --bucket $BUCKET_NAME \
            --query 'Status' \
            --output text 2>/dev/null || echo "None")
        
        if [ "$VERSIONING" = "Enabled" ]; then
            echo -e "${GREEN}✓ (Versioning: $VERSIONING)${NC}"
            ((PASS++))
        else
            echo -e "${YELLOW}✓ (Versioning: $VERSIONING)${NC}"
            ((WARN++))
        fi
    else
        echo -e "${RED}✗ Not found${NC}"
        ((FAIL++))
    fi
done

# 5. Check GitHub Runner
echo ""
echo -e "${BLUE}5. GitHub Runner${NC}"

echo -n "  Runner instance... "
INSTANCE_ID=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=${PROJECT_NAME}-github-runner" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' \
    --output text \
    --region $AWS_REGION 2>/dev/null || echo "None")

if [ "$INSTANCE_ID" != "None" ] && [ -n "$INSTANCE_ID" ]; then
    INSTANCE_STATE=$(aws ec2 describe-instances \
        --instance-ids $INSTANCE_ID \
        --query 'Reservations[0].Instances[0].State.Name' \
        --output text \
        --region $AWS_REGION)
    
    echo -e "${GREEN}✓ $INSTANCE_ID ($INSTANCE_STATE)${NC}"
    ((PASS++))
else
    echo -e "${YELLOW}⚠ Not running (may be in ASG)${NC}"
    ((WARN++))
fi

echo -n "  Auto Scaling Group... "
ASG_NAME="${PROJECT_NAME}-github-runner-asg"

if aws autoscaling describe-auto-scaling-groups \
    --auto-scaling-group-names $ASG_NAME \
    --region $AWS_REGION &>/dev/null; then
    
    DESIRED=$(aws autoscaling describe-auto-scaling-groups \
        --auto-scaling-group-names $ASG_NAME \
        --query 'AutoScalingGroups[0].DesiredCapacity' \
        --output text \
        --region $AWS_REGION)
    
    echo -e "${GREEN}✓ (Desired: $DESIRED)${NC}"
    ((PASS++))
else
    echo -e "${RED}✗ Not found${NC}"
    ((FAIL++))
fi

# 6. Check VPC Peering
echo ""
echo -e "${BLUE}6. VPC Peering${NC}"

for ENV in dev staging prod; do
    echo -n "  $ENV to shared... "
    
    PEERING_ID=$(aws ec2 describe-vpc-peering-connections \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-${ENV}-to-shared" \
        --query 'VpcPeeringConnections[0].VpcPeeringConnectionId' \
        --output text \
        --region $AWS_REGION 2>/dev/null || echo "None")
    
    if [ "$PEERING_ID" != "None" ] && [ -n "$PEERING_ID" ]; then
        PEERING_STATE=$(aws ec2 describe-vpc-peering-connections \
            --vpc-peering-connection-ids $PEERING_ID \
            --query 'VpcPeeringConnections[0].Status.Code' \
            --output text \
            --region $AWS_REGION)
        
        if [ "$PEERING_STATE" = "active" ]; then
            echo -e "${GREEN}✓ $PEERING_ID ($PEERING_STATE)${NC}"
            ((PASS++))
        else
            echo -e "${YELLOW}⚠ $PEERING_ID ($PEERING_STATE)${NC}"
            ((WARN++))
        fi
    else
        echo -e "${RED}✗ Not found${NC}"
        ((FAIL++))
    fi
done

# 7. Check Secrets
echo ""
echo -e "${BLUE}7. Secrets Manager${NC}"
echo -n "  GitHub token... "

if aws secretsmanager describe-secret \
    --secret-id ${PROJECT_NAME}/github-runner-token \
    --region $AWS_REGION &>/dev/null; then
    
    echo -e "${GREEN}✓ Exists${NC}"
    ((PASS++))
else
    echo -e "${RED}✗ Not found${NC}"
    ((FAIL++))
fi

# 8. Check VPC Endpoints
echo ""
echo -e "${BLUE}8. VPC Endpoints${NC}"

for ENV in dev staging prod; do
    echo -n "  $ENV S3 endpoint... "
    
    VPC_ID=$(aws ec2 describe-vpcs \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-${ENV}-vpc" \
        --query 'Vpcs[0].VpcId' \
        --output text \
        --region $AWS_REGION 2>/dev/null)
    
    if [ "$VPC_ID" != "None" ] && [ -n "$VPC_ID" ]; then
        ENDPOINT_COUNT=$(aws ec2 describe-vpc-endpoints \
            --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.${AWS_REGION}.s3" \
            --query 'length(VpcEndpoints)' \
            --output text \
            --region $AWS_REGION 2>/dev/null || echo "0")
        
        if [ "$ENDPOINT_COUNT" -gt 0 ]; then
            echo -e "${GREEN}✓ Configured${NC}"
            ((PASS++))
        else
            echo -e "${RED}✗ Not found${NC}"
            ((FAIL++))
        fi
    else
        echo -e "${RED}✗ VPC not found${NC}"
        ((FAIL++))
    fi
done

# Summary
echo ""
echo -e "${BLUE}=== Validation Summary ===${NC}"
echo ""
echo -e "Passed:   ${GREEN}$PASS${NC}"
echo -e "Warnings: ${YELLOW}$WARN${NC}"
echo -e "Failed:   ${RED}$FAIL${NC}"
echo ""

TOTAL=$((PASS + WARN + FAIL))
if [ $TOTAL -gt 0 ]; then
    SUCCESS_RATE=$((PASS * 100 / TOTAL))
    echo "Success Rate: $SUCCESS_RATE%"
fi

echo ""

if [ $FAIL -gt 0 ]; then
    echo -e "${RED}✗ Validation failed${NC}"
    echo ""
    echo "Some resources are missing or not properly configured."
    echo "Review the output above and check CloudFormation stacks:"
    echo "  aws cloudformation describe-stacks --stack-name ${PROJECT_NAME}-shared-network"
    exit 1
elif [ $WARN -gt 0 ]; then
    echo -e "${YELLOW}⚠ Validation completed with warnings${NC}"
    echo ""
    echo "Some resources have warnings. Review the output above."
    exit 0
else
    echo -e "${GREEN}✓ All validation checks passed!${NC}"
    echo ""
    echo "Infrastructure is properly deployed and healthy."
    
    if [ -n "$GITHUB_ORG" ] && [ -n "$GITHUB_REPO" ]; then
        echo ""
        echo "Next steps:"
        echo "  1. Verify GitHub runner:"
        echo "     https://github.com/$GITHUB_ORG/$GITHUB_REPO/settings/actions/runners"
        echo ""
        echo "  2. Set up GitHub Actions workflows"
        echo "     See: WORKFLOW-SETUP-GUIDE.md"
    fi
    
    exit 0
fi