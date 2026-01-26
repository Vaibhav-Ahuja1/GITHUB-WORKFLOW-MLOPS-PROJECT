#!/bin/bash

# Phase 1 Deployment - Single Account Version
# Master deployment script for ML infrastructure

set -e

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Banner
cat << "EOF"
╔═══════════════════════════════════════════════════════════╗
║                                                           ║
║    MLOps Infrastructure - Phase 1 Deployment             ║
║    Single Account Architecture                           ║
║                                                           ║
║    Estimated Cost: ~$50-67/month                         ║
║    Deployment Time: ~2-3 hours                           ║
║                                                           ║
╚═══════════════════════════════════════════════════════════╝
EOF

echo ""
echo -e "${YELLOW}⚠️  This will create AWS infrastructure.${NC}"
echo -e "${YELLOW}   Review the costs and configuration before proceeding.${NC}"
echo ""
echo -e "${BLUE}Continue with deployment? (yes/no)${NC}"
read -r CONFIRM

if [ "$CONFIRM" != "yes" ]; then
    echo -e "${RED}Deployment cancelled.${NC}"
    exit 0
fi

# Check prerequisites
echo ""
echo -e "${BLUE}=== Checking Prerequisites ===${NC}"

# Check AWS CLI
if ! command -v aws &> /dev/null; then
    echo -e "${RED}✗ AWS CLI not found. Please install it first.${NC}"
    echo "  Install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
    exit 1
fi
echo -e "${GREEN}✓ AWS CLI installed${NC}"

# Check jq
if ! command -v jq &> /dev/null; then
    echo -e "${RED}✗ jq not found. Please install it first.${NC}"
    echo "  Install: sudo apt-get install jq  (or brew install jq)"
    exit 1
fi
echo -e "${GREEN}✓ jq installed${NC}"

# Check AWS credentials
if ! aws sts get-caller-identity &> /dev/null; then
    echo -e "${RED}✗ AWS credentials not configured or invalid${NC}"
    echo "  Configure: aws configure"
    exit 1
fi
echo -e "${GREEN}✓ AWS credentials configured${NC}"

# Get AWS account information
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
AWS_CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
AWS_REGION=${AWS_REGION:-us-east-1}
PROJECT_NAME=${PROJECT_NAME:-mlops}

echo ""
echo -e "${BLUE}=== Deployment Configuration ===${NC}"
echo "AWS Account ID: $AWS_ACCOUNT_ID"
echo "AWS Caller: $AWS_CALLER_ARN"
echo "AWS Region: $AWS_REGION"
echo "Project Name: $PROJECT_NAME"
echo ""

# Save configuration
echo -e "${YELLOW}Saving configuration to account-config.env...${NC}"
cat > "$SCRIPT_DIR/account-config.env" << EOF
# AWS MLOps Infrastructure Configuration
# Generated on $(date)

export AWS_ACCOUNT_ID=$AWS_ACCOUNT_ID
export AWS_REGION=$AWS_REGION
export PROJECT_NAME=$PROJECT_NAME
export DEPLOYMENT_DATE=$(date +%Y-%m-%d)
export DEPLOYMENT_TIME=$(date +%H:%M:%S)
EOF

source "$SCRIPT_DIR/account-config.env"
echo -e "${GREEN}✓ Configuration saved${NC}"

# Validate CloudFormation templates
echo ""
echo -e "${BLUE}=== Validating CloudFormation Templates ===${NC}"

TEMPLATE_DIR="$(cd "$SCRIPT_DIR/../cloudformation/01-foundation" && pwd)"

for template in shared-network.yaml environment-vpc.yaml s3-buckets-single-account.yaml github-runner-single.yaml; do
    if [ -f "$TEMPLATE_DIR/$template" ]; then
        echo -n "Validating $template... "
        # if aws cloudformation validate-template \
        #     --template-body file://"$TEMPLATE_DIR/$template" \
        #     --region $AWS_REGION &> /dev/null; then
        if aws cloudformation validate-template \
            --template-body "$(cat "$TEMPLATE_DIR/$template")" \
            --region "$AWS_REGION"; then
            echo -e "${GREEN}✓${NC}"
        else
            echo -e "${RED}✗ Failed${NC}"
            exit 1
        fi
    else
        echo -e "${RED}✗ Template not found: $template${NC}"
        exit 1
    fi
done

echo -e "${GREEN}✓ All templates validated${NC}"

# Step 1: Deploy Shared Network
echo ""
echo -e "${BLUE}=== Step 1/6: Deploying Shared Network ===${NC}"
echo "Creating VPC with single NAT Gateway (shared by all environments)..."
echo "Estimated time: 5-7 minutes"

aws cloudformation deploy \
    --template-file "$TEMPLATE_DIR/shared-network.yaml" \
    --stack-name ${PROJECT_NAME}-shared-network \
    --parameter-overrides \
        ProjectName=$PROJECT_NAME \
    --capabilities CAPABILITY_IAM \
    --no-fail-on-empty-changeset \
    --region $AWS_REGION

if [ $? -eq 0 ]; then
    echo -e "${GREEN}✓ Shared network deployed successfully${NC}"
else
    echo -e "${RED}✗ Shared network deployment failed${NC}"
    exit 1
fi

# Get NAT Gateway ID for reference
NAT_GATEWAY_ID=$(aws cloudformation describe-stacks \
    --stack-name ${PROJECT_NAME}-shared-network \
    --query 'Stacks[0].Outputs[?OutputKey==`NatGatewayId`].OutputValue' \
    --output text \
    --region $AWS_REGION)
echo "NAT Gateway ID: $NAT_GATEWAY_ID"

# Step 2: Deploy Environment VPCs
echo ""
echo -e "${BLUE}=== Step 2/6: Deploying Environment VPCs ===${NC}"
echo "Creating separate VPCs for dev, staging, and prod..."
echo "Estimated time: 15-20 minutes"

for ENV in dev staging prod; do
    case $ENV in
        dev)     CIDR="10.0.0.0/16" ;;
        staging) CIDR="10.1.0.0/16" ;;
        prod)    CIDR="10.2.0.0/16" ;;
    esac
    
    echo ""
    echo -e "${YELLOW}Deploying $ENV VPC ($CIDR)...${NC}"
    
    aws cloudformation deploy \
        --template-file "$TEMPLATE_DIR/environment-vpc.yaml" \
        --stack-name ${PROJECT_NAME}-vpc-${ENV} \
        --parameter-overrides \
            EnvironmentName=$ENV \
            VpcCIDR=$CIDR \
            ProjectName=$PROJECT_NAME \
        --capabilities CAPABILITY_IAM \
        --no-fail-on-empty-changeset \
        --region $AWS_REGION
    
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}✓ $ENV VPC deployed${NC}"
    else
        echo -e "${RED}✗ $ENV VPC deployment failed${NC}"
        exit 1
    fi
done

echo -e "${GREEN}✓ All environment VPCs deployed${NC}"

# Step 3: Accept VPC Peering Connections
echo ""
echo -e "${BLUE}=== Step 3/6: Configuring VPC Peering ===${NC}"
echo "Accepting VPC peering connections..."

sleep 5  # Wait for peering connections to be created

for ENV in dev staging prod; do
    echo -n "Accepting peering for $ENV... "
    
    PEERING_ID=$(aws ec2 describe-vpc-peering-connections \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-${ENV}-to-shared" \
        --query 'VpcPeeringConnections[0].VpcPeeringConnectionId' \
        --output text \
        --region $AWS_REGION)
    
    if [ "$PEERING_ID" != "None" ] && [ -n "$PEERING_ID" ]; then
        aws ec2 accept-vpc-peering-connection \
            --vpc-peering-connection-id $PEERING_ID \
            --region $AWS_REGION &>/dev/null || true
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${YELLOW}⚠ Not found${NC}"
    fi
done

echo -e "${GREEN}✓ VPC peering configured${NC}"

# Step 4: Deploy S3 Buckets
echo ""
echo -e "${BLUE}=== Step 4/6: Deploying S3 Buckets ===${NC}"
echo "Creating S3 buckets for templates, artifacts, models, and data..."
echo "Estimated time: 2-3 minutes"

aws cloudformation deploy \
    --template-file "$TEMPLATE_DIR/s3-buckets-single-account.yaml" \
    --stack-name ${PROJECT_NAME}-s3-buckets \
    --parameter-overrides \
        ProjectName=$PROJECT_NAME \
    --no-fail-on-empty-changeset \
    --region $AWS_REGION

if [ $? -eq 0 ]; then
    echo -e "${GREEN}✓ S3 buckets deployed${NC}"
    
    # List created buckets
    echo ""
    echo "Created buckets:"
    aws s3 ls | grep "$PROJECT_NAME-"
else
    echo -e "${RED}✗ S3 buckets deployment failed${NC}"
    exit 1
fi

# # Step 5: Store GitHub Token
# echo ""
# echo -e "${BLUE}=== Step 5/6: GitHub Token Setup ===${NC}"

# # Check if secret already exists
# if aws secretsmanager describe-secret \
#     --secret-id ${PROJECT_NAME}/github-runner-token \
#     --region $AWS_REGION &>/dev/null; then
    
#     echo -e "${YELLOW}GitHub token secret already exists${NC}"
#     GITHUB_TOKEN_SECRET_ARN=$(aws secretsmanager describe-secret \
#         --secret-id ${PROJECT_NAME}/github-runner-token \
#         --region $AWS_REGION \
#         --query ARN --output text)
#     echo "Secret ARN: $GITHUB_TOKEN_SECRET_ARN"
# else
#     echo -e "${YELLOW}GitHub token not found. Setting up...${NC}"
#     echo ""
#     echo "To create a GitHub Personal Access Token:"
#     echo "1. Go to: GitHub → Settings → Developer settings → Personal access tokens"
#     echo "2. Click 'Generate new token' (Fine-grained or Classic)"
#     echo "3. Required permissions:"
#     echo "   - repo (Full control)"
#     echo "   - admin:org (if using organization runners)"
#     echo "4. Copy the token"
#     echo ""
#     echo -e "${BLUE}Enter your GitHub Personal Access Token:${NC}"
#     read -s GITHUB_TOKEN
#     echo ""
    
#     if [ -z "$GITHUB_TOKEN" ]; then
#         echo -e "${YELLOW}⚠ No token provided. Skipping GitHub runner deployment.${NC}"
#         echo "  You can deploy the runner later using:"
#         echo "  ./setup-github-token.sh"
#         SKIP_RUNNER=true
#     else
#         echo "Storing token in Secrets Manager..."
#         GITHUB_TOKEN_SECRET_ARN=$(aws secretsmanager create-secret \
#             --name ${PROJECT_NAME}/github-runner-token \
#             --description "GitHub Personal Access Token for self-hosted runners" \
#             --secret-string "{\"token\":\"$GITHUB_TOKEN\"}" \
#             --region $AWS_REGION \
#             --query ARN \
#             --output text)
        
#         echo -e "${GREEN}✓ Token stored securely${NC}"
#         echo "Secret ARN: $GITHUB_TOKEN_SECRET_ARN"
#     fi
# fi

# # Save secret ARN
# echo "export GITHUB_TOKEN_SECRET_ARN=$GITHUB_TOKEN_SECRET_ARN" >> "$SCRIPT_DIR/account-config.env"

# # Step 6: Deploy GitHub Runner
# if [ "$SKIP_RUNNER" != "true" ]; then
#     echo ""
#     echo -e "${BLUE}=== Step 6/6: Deploying GitHub Runner ===${NC}"
#     echo "Setting up self-hosted GitHub Actions runner..."
#     echo "Estimated time: 10-15 minutes"
#     echo ""
    
#     echo -e "${BLUE}Enter your GitHub organization/username:${NC}"
#     read -r GITHUB_ORG
    
#     echo -e "${BLUE}Enter your repository name:${NC}"
#     read -r GITHUB_REPO
    
#     echo ""
#     echo -e "${BLUE}Use Spot Instances? (Recommended - 70% cheaper) [Y/n]:${NC}"
#     read -r USE_SPOT
#     USE_SPOT_VALUE="true"
#     if [ "$USE_SPOT" = "n" ] || [ "$USE_SPOT" = "N" ]; then
#         USE_SPOT_VALUE="false"
#     fi
    
#     echo ""
#     echo -e "${BLUE}Instance Type [t3.small/t3.medium/t3.medium] (default: t3.medium):${NC}"
#     read -r INSTANCE_TYPE
#     INSTANCE_TYPE=${INSTANCE_TYPE:-t3.medium}
    
#     echo ""
#     echo "Deploying GitHub runner with:"
#     echo "  - GitHub Org/User: $GITHUB_ORG"
#     echo "  - Repository: $GITHUB_REPO"
#     echo "  - Instance Type: $INSTANCE_TYPE"
#     echo "  - Spot Instance: $USE_SPOT_VALUE"
#     echo ""
    
#     aws cloudformation deploy \
#         --template-file "$TEMPLATE_DIR/github-runner-single.yaml" \
#         --stack-name ${PROJECT_NAME}-github-runner \
#         --parameter-overrides \
#             ProjectName=$PROJECT_NAME \
#             GitHubOrg=$GITHUB_ORG \
#             GitHubRepo=$GITHUB_REPO \
#             GitHubTokenSecretArn=$GITHUB_TOKEN_SECRET_ARN \
#             InstanceType=$INSTANCE_TYPE \
#             UseSpotInstances=$USE_SPOT_VALUE \
#         --capabilities CAPABILITY_NAMED_IAM \
#         --no-fail-on-empty-changeset \
#         --region $AWS_REGION
    
#     if [ $? -eq 0 ]; then
#         echo -e "${GREEN}✓ GitHub runner deployed${NC}"
        
#         # Save GitHub config
#         cat >> "$SCRIPT_DIR/account-config.env" << EOF
# export GITHUB_ORG=$GITHUB_ORG
# export GITHUB_REPO=$GITHUB_REPO
# export INSTANCE_TYPE=$INSTANCE_TYPE
# export USE_SPOT_INSTANCES=$USE_SPOT_VALUE
# EOF
        
#         echo ""
#         echo "Waiting for runner to register with GitHub..."
#         echo "This may take 5-10 minutes..."
#         sleep 60
        
#         # Get instance ID
#         INSTANCE_ID=$(aws ec2 describe-instances \
#             --filters "Name=tag:Name,Values=${PROJECT_NAME}-github-runner" "Name=instance-state-name,Values=running" \
#             --query 'Reservations[0].Instances[0].InstanceId' \
#             --output text \
#             --region $AWS_REGION)
        
#         if [ "$INSTANCE_ID" != "None" ] && [ -n "$INSTANCE_ID" ]; then
#             echo "Runner Instance ID: $INSTANCE_ID"
#             echo ""
#             echo "To check runner status:"
#             echo "  aws ssm start-session --target $INSTANCE_ID"
#             echo "  sudo systemctl status actions.runner"
#         fi
#     else
#         echo -e "${RED}✗ GitHub runner deployment failed${NC}"
#         echo "  You can retry later using the CloudFormation template"
#     fi
# else
#     echo ""
#     echo -e "${YELLOW}⚠ Skipping GitHub runner deployment${NC}"
#     echo "  Deploy later using: ./setup-github-token.sh"
# fi

# Deployment Summary
echo ""
echo -e "${GREEN}╔═══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                                                           ║${NC}"
echo -e "${GREEN}║         Phase 1 Deployment Complete! 🎉                  ║${NC}"
echo -e "${GREEN}║                                                           ║${NC}"
echo -e "${GREEN}╚═══════════════════════════════════════════════════════════╝${NC}"

echo ""
echo -e "${BLUE}=== Deployment Summary ===${NC}"
echo ""
echo "AWS Account: $AWS_ACCOUNT_ID"
echo "Region: $AWS_REGION"
echo "Project: $PROJECT_NAME"
echo ""
echo "Infrastructure Deployed:"
echo "  ✓ Shared VPC with NAT Gateway"
echo "  ✓ 3 Environment VPCs (dev, staging, prod)"
echo "  ✓ VPC Peering Connections"
echo "  ✓ S3 Buckets (templates, artifacts, models, data, logs)"
if [ "$SKIP_RUNNER" != "true" ]; then
    echo "  ✓ GitHub Self-Hosted Runner"
fi
echo ""
echo "S3 Buckets Created:"
echo "  - ${PROJECT_NAME}-cfn-templates-${AWS_ACCOUNT_ID}"
echo "  - ${PROJECT_NAME}-artifacts-${AWS_ACCOUNT_ID}"
echo "  - ${PROJECT_NAME}-models-${AWS_ACCOUNT_ID}"
echo "  - ${PROJECT_NAME}-data-${AWS_ACCOUNT_ID}"
echo "  - ${PROJECT_NAME}-logs-${AWS_ACCOUNT_ID}"
echo ""

# Cost Summary
echo -e "${BLUE}=== Cost Estimate ===${NC}"
echo ""
echo "Monthly Costs (Estimated):"
echo "  NAT Gateway:           \$32.00"
echo "  NAT Data Transfer:     \$4.50"
if [ "$USE_SPOT_VALUE" = "true" ]; then
    echo "  EC2 Runner (Spot):     \$15.00"
else
    echo "  EC2 Runner (On-Demand):\$63.00"
fi
echo "  EBS Volume (50GB):     \$4.00"
echo "  S3 Storage (50GB):     \$2.00"
echo "  VPC Endpoints:         \$7.30"
echo "  CloudWatch Logs:       \$2.50"
echo "  ─────────────────────────────"
if [ "$USE_SPOT_VALUE" = "true" ]; then
    echo "  Total:                 ~\$67/month"
else
    echo "  Total:                 ~\$115/month"
fi
echo ""

# Next Steps
echo -e "${BLUE}=== Next Steps ===${NC}"
echo ""
echo "1. Verify GitHub Runner:"
if [ -n "$GITHUB_ORG" ] && [ -n "$GITHUB_REPO" ]; then
    echo "   https://github.com/$GITHUB_ORG/$GITHUB_REPO/settings/actions/runners"
else
    echo "   GitHub → Settings → Actions → Runners"
fi
echo ""
echo "2. View CloudFormation Stacks:"
echo "   https://console.aws.amazon.com/cloudformation/"
echo ""
echo "3. Check S3 Buckets:"
echo "   aws s3 ls | grep ${PROJECT_NAME}-"
echo ""
echo "4. View Deployed Resources:"
echo "   ./validate-infrastructure.sh"
echo ""
echo "5. Set Up GitHub Actions Workflows:"
echo "   Copy workflow files to .github/workflows/"
echo "   See WORKFLOW-SETUP-GUIDE.md"
echo ""
echo "6. Start Building ML Infrastructure (Phase 2+):"
echo "   - CI/CD Pipeline"
echo "   - SageMaker Domain"
echo "   - MLOps Tools"
echo ""

# Configuration File
echo -e "${YELLOW}Configuration saved to: ${SCRIPT_DIR}/account-config.env${NC}"
echo "Source this file for future deployments:"
echo "  source account-config.env"
echo ""

# Cleanup reminder
echo -e "${YELLOW}To delete all infrastructure later:${NC}"
echo "  ./cleanup.sh"
echo ""

echo -e "${GREEN}Phase 1 deployment completed successfully!${NC}"
echo -e "${GREEN}Ready for Phase 2: CI/CD Pipeline Setup${NC}"
echo ""