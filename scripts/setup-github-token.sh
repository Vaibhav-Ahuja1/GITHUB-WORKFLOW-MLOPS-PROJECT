#!/bin/bash

# Setup GitHub Token and Deploy Runner
# This script can be run standalone or as part of main deployment

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo -e "${BLUE}=== GitHub Token and Runner Setup ===${NC}"
echo ""

# Load configuration
if [ -f "$SCRIPT_DIR/account-config.env" ]; then
    source "$SCRIPT_DIR/account-config.env"
    echo -e "${GREEN}✓ Configuration loaded${NC}"
else
    echo -e "${RED}✗ Configuration not found${NC}"
    echo "  Please run deploy-phase1-single-account.sh first"
    exit 1
fi

# Check if token already exists
if aws secretsmanager describe-secret \
    --secret-id ${PROJECT_NAME}/github-runner-token \
    --region $AWS_REGION &>/dev/null; then
    
    echo -e "${YELLOW}GitHub token already exists${NC}"
    echo ""
    echo "Options:"
    echo "1) Keep existing token and deploy runner"
    echo "2) Update token"
    echo "3) Exit"
    echo ""
    read -p "Choose option [1-3]: " OPTION
    
    case $OPTION in
        1)
            echo "Using existing token..."
            GITHUB_TOKEN_SECRET_ARN=$(aws secretsmanager describe-secret \
                --secret-id ${PROJECT_NAME}/github-runner-token \
                --region $AWS_REGION \
                --query ARN --output text)
            ;;
        2)
            echo ""
            echo -e "${BLUE}Enter new GitHub Personal Access Token:${NC}"
            read -s GITHUB_TOKEN
            echo ""
            
            if [ -z "$GITHUB_TOKEN" ]; then
                echo -e "${RED}✗ Token cannot be empty${NC}"
                exit 1
            fi
            
            echo "Updating token..."
            aws secretsmanager update-secret \
                --secret-id ${PROJECT_NAME}/github-runner-token \
                --secret-string "{\"token\":\"$GITHUB_TOKEN\"}" \
                --region $AWS_REGION
            
            GITHUB_TOKEN_SECRET_ARN=$(aws secretsmanager describe-secret \
                --secret-id ${PROJECT_NAME}/github-runner-token \
                --region $AWS_REGION \
                --query ARN --output text)
            
            echo -e "${GREEN}✓ Token updated${NC}"
            ;;
        3)
            echo "Exiting..."
            exit 0
            ;;
        *)
            echo -e "${RED}Invalid option${NC}"
            exit 1
            ;;
    esac
else
    echo "GitHub token not found. Creating new secret..."
    echo ""
    echo "To create a GitHub Personal Access Token:"
    echo "1. Go to: GitHub → Settings → Developer settings → Personal access tokens"
    echo "2. Click 'Generate new token'"
    echo "3. Required permissions:"
    echo "   - repo (Full control of private repositories)"
    echo "   - admin:org (Full control of orgs and teams) - if using org runners"
    echo "4. Copy the token"
    echo ""
    echo -e "${BLUE}Enter your GitHub Personal Access Token:${NC}"
    read -s GITHUB_TOKEN
    echo ""
    
    if [ -z "$GITHUB_TOKEN" ]; then
        echo -e "${RED}✗ Token cannot be empty${NC}"
        exit 1
    fi
    
    echo "Storing token in Secrets Manager..."
    GITHUB_TOKEN_SECRET_ARN=$(aws secretsmanager create-secret \
        --name ${PROJECT_NAME}/github-runner-token \
        --description "GitHub Personal Access Token for self-hosted runners" \
        --secret-string "{\"token\":\"$GITHUB_TOKEN\"}" \
        --region $AWS_REGION \
        --query ARN \
        --output text)
    
    echo -e "${GREEN}✓ Token stored securely${NC}"
    echo "Secret ARN: $GITHUB_TOKEN_SECRET_ARN"
fi

# Check if runner stack exists
if aws cloudformation describe-stacks \
    --stack-name ${PROJECT_NAME}-github-runner \
    --region $AWS_REGION &>/dev/null; then
    
    echo ""
    echo -e "${YELLOW}GitHub runner stack already exists${NC}"
    echo ""
    echo "Options:"
    echo "1) Update existing runner"
    echo "2) Delete and recreate runner"
    echo "3) Exit"
    echo ""
    read -p "Choose option [1-3]: " OPTION
    
    case $OPTION in
        1)
            ACTION="update"
            ;;
        2)
            echo "Deleting existing stack..."
            aws cloudformation delete-stack \
                --stack-name ${PROJECT_NAME}-github-runner \
                --region $AWS_REGION
            
            echo "Waiting for deletion to complete..."
            aws cloudformation wait stack-delete-complete \
                --stack-name ${PROJECT_NAME}-github-runner \
                --region $AWS_REGION
            
            echo -e "${GREEN}✓ Stack deleted${NC}"
            ACTION="create"
            ;;
        3)
            echo "Exiting..."
            exit 0
            ;;
        *)
            echo -e "${RED}Invalid option${NC}"
            exit 1
            ;;
    esac
else
    ACTION="create"
fi

# Get GitHub details
echo ""
echo -e "${BLUE}GitHub Configuration${NC}"
echo ""

if [ -z "$GITHUB_ORG" ]; then
    echo -e "${BLUE}Enter your GitHub organization/username:${NC}"
    read -r GITHUB_ORG
fi

if [ -z "$GITHUB_REPO" ]; then
    echo -e "${BLUE}Enter your repository name:${NC}"
    read -r GITHUB_REPO
fi

echo ""
echo -e "${BLUE}Runner Configuration${NC}"
echo ""

if [ -z "$INSTANCE_TYPE" ]; then
    echo "Instance Type options:"
    echo "  - t3.small  (~\$15/month Spot, ~\$30/month On-Demand)"
    echo "  - t3.medium (~\$30/month Spot, ~\$63/month On-Demand) [Recommended]"
    echo "  - t3.large  (~\$60/month Spot, ~\$126/month On-Demand)"
    echo ""
    echo -e "${BLUE}Instance Type [t3.small/t3.medium/t3.large] (default: t3.medium):${NC}"
    read -r INSTANCE_TYPE
    INSTANCE_TYPE=${INSTANCE_TYPE:-t3.medium}
fi

if [ -z "$USE_SPOT_INSTANCES" ]; then
    echo ""
    echo -e "${BLUE}Use Spot Instances? (Recommended - 70% cheaper) [Y/n]:${NC}"
    read -r USE_SPOT
    USE_SPOT_INSTANCES="true"
    if [ "$USE_SPOT" = "n" ] || [ "$USE_SPOT" = "N" ]; then
        USE_SPOT_INSTANCES="false"
    fi
fi

# Deploy runner
echo ""
echo -e "${BLUE}=== Deploying GitHub Runner ===${NC}"
echo ""
echo "Configuration:"
echo "  GitHub Org/User: $GITHUB_ORG"
echo "  Repository: $GITHUB_REPO"
echo "  Instance Type: $INSTANCE_TYPE"
echo "  Spot Instance: $USE_SPOT_INSTANCES"
echo ""

TEMPLATE_FILE="$SCRIPT_DIR/cloudformation/01-foundation/github-runner-single.yaml"

if [ ! -f "$TEMPLATE_FILE" ]; then
    echo -e "${RED}✗ Template not found: $TEMPLATE_FILE${NC}"
    exit 1
fi

aws cloudformation deploy \
    --template-file "$TEMPLATE_FILE" \
    --stack-name ${PROJECT_NAME}-github-runner \
    --parameter-overrides \
        ProjectName=$PROJECT_NAME \
        GitHubOrg=$GITHUB_ORG \
        GitHubRepo=$GITHUB_REPO \
        GitHubTokenSecretArn=$GITHUB_TOKEN_SECRET_ARN \
        InstanceType=$INSTANCE_TYPE \
        UseSpotInstances=$USE_SPOT_INSTANCES \
    --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset \
    --region $AWS_REGION

if [ $? -eq 0 ]; then
    echo -e "${GREEN}✓ GitHub runner deployed successfully${NC}"
    
    # Update config file
    if ! grep -q "GITHUB_ORG" "$SCRIPT_DIR/account-config.env"; then
        cat >> "$SCRIPT_DIR/account-config.env" << EOF

# GitHub Configuration
export GITHUB_ORG=$GITHUB_ORG
export GITHUB_REPO=$GITHUB_REPO
export GITHUB_TOKEN_SECRET_ARN=$GITHUB_TOKEN_SECRET_ARN
export INSTANCE_TYPE=$INSTANCE_TYPE
export USE_SPOT_INSTANCES=$USE_SPOT_INSTANCES
EOF
        echo -e "${GREEN}✓ Configuration updated${NC}"
    fi
    
    # Get instance information
    echo ""
    echo "Waiting for runner to start..."
    sleep 30
    
    INSTANCE_ID=$(aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${PROJECT_NAME}-github-runner" "Name=instance-state-name,Values=running" \
        --query 'Reservations[0].Instances[0].InstanceId' \
        --output text \
        --region $AWS_REGION)
    
    if [ "$INSTANCE_ID" != "None" ] && [ -n "$INSTANCE_ID" ]; then
        echo -e "${GREEN}Runner instance is running${NC}"
        echo "Instance ID: $INSTANCE_ID"
        echo ""
        echo "It may take 5-10 minutes for the runner to register with GitHub."
        echo ""
        echo "Verify runner registration:"
        echo "  https://github.com/$GITHUB_ORG/$GITHUB_REPO/settings/actions/runners"
        echo ""
        echo "Check runner status:"
        echo "  aws ssm start-session --target $INSTANCE_ID"
        echo "  sudo systemctl status actions.runner"
        echo ""
        echo "View runner logs:"
        echo "  aws logs tail /aws/ec2/${PROJECT_NAME}-github-runner --follow"
    else
        echo -e "${YELLOW}⚠ Could not find running instance${NC}"
        echo "  Check CloudFormation stack events for details"
    fi
else
    echo -e "${RED}✗ GitHub runner deployment failed${NC}"
    echo ""
    echo "Troubleshooting:"
    echo "  1. Check CloudFormation events:"
    echo "     aws cloudformation describe-stack-events --stack-name ${PROJECT_NAME}-github-runner"
    echo ""
    echo "  2. Verify GitHub token permissions"
    echo "  3. Check VPC and subnet availability"
    exit 1
fi

echo ""
echo -e "${GREEN}Setup complete!${NC}"