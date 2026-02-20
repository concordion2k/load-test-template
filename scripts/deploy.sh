#!/bin/bash
set -euo pipefail

# Disable AWS CLI pager so commands don't block on output
export AWS_PAGER=""

# Multi-Region Load Test Infrastructure Deployment Script
# Orchestrates terraform deployments across primary and satellite regions.
#
# Usage:
#   ./scripts/deploy.sh [OPTIONS]
#
# Options:
#   --config FILE         Path to regions config file (default: config/regions.json)
#   --plan                Run terraform plan instead of apply
#   --destroy             Destroy all infrastructure (satellites first, then primary)
#   --primary-only        Only deploy the primary region
#   --satellite-only REGION  Only deploy a specific satellite region
#   --auto-approve        Skip terraform apply confirmation prompts

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TERRAFORM_DIR="${PROJECT_ROOT}/terraform"

# Defaults
CONFIG_FILE="${PROJECT_ROOT}/config/regions.json"
ACTION="apply"
DESTROY=false
PRIMARY_ONLY=false
SATELLITE_ONLY=""
AUTO_APPROVE=""

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --config)
            CONFIG_FILE="$2"
            shift 2
            ;;
        --plan)
            ACTION="plan"
            shift
            ;;
        --destroy)
            DESTROY=true
            shift
            ;;
        --primary-only)
            PRIMARY_ONLY=true
            shift
            ;;
        --satellite-only)
            SATELLITE_ONLY="$2"
            shift 2
            ;;
        --auto-approve)
            AUTO_APPROVE="-auto-approve"
            shift
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [--config FILE] [--plan] [--destroy] [--primary-only] [--satellite-only REGION] [--auto-approve]"
            exit 1
            ;;
    esac
done

# Validate config file exists
if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "ERROR: Config file not found: ${CONFIG_FILE}"
    exit 1
fi

# Parse config
PRIMARY_REGION=$(jq -r '.primary_region' "${CONFIG_FILE}")
REGIONS=$(jq -r '.regions | keys[]' "${CONFIG_FILE}")

echo "=========================================="
echo "Multi-Region Load Test Infrastructure"
echo "=========================================="
echo "Config: ${CONFIG_FILE}"
echo "Primary Region: ${PRIMARY_REGION}"
echo "Action: ${ACTION}"
echo "Regions:"
for region in ${REGIONS}; do
    max_containers=$(jq -r ".regions[\"${region}\"].max_containers" "${CONFIG_FILE}")
    is_primary=$(jq -r ".regions[\"${region}\"].is_primary // false" "${CONFIG_FILE}")
    role="satellite"
    if [[ "${is_primary}" == "true" ]]; then
        role="primary"
    fi
    echo "  ${region} (${role}): ${max_containers} containers"
done
echo ""

# Get AWS account ID
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "AWS Account: ${ACCOUNT_ID}"

# State bucket configuration
STATE_BUCKET="load-test-terraform-state-${ACCOUNT_ID}"
STATE_REGION="${PRIMARY_REGION}"

# Bootstrap state bucket if it doesn't exist
bootstrap_state_bucket() {
    echo ""
    echo "Checking terraform state bucket..."
    if aws s3api head-bucket --bucket "${STATE_BUCKET}" --region "${STATE_REGION}" 2>/dev/null; then
        echo "State bucket exists: ${STATE_BUCKET}"
    else
        echo "Creating state bucket: ${STATE_BUCKET}"
        aws s3api create-bucket \
            --bucket "${STATE_BUCKET}" \
            --region "${STATE_REGION}" \
            2>/dev/null

        aws s3api put-bucket-versioning \
            --bucket "${STATE_BUCKET}" \
            --versioning-configuration Status=Enabled \
            --region "${STATE_REGION}"

        aws s3api put-bucket-encryption \
            --bucket "${STATE_BUCKET}" \
            --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' \
            --region "${STATE_REGION}"

        aws s3api put-public-access-block \
            --bucket "${STATE_BUCKET}" \
            --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true" \
            --region "${STATE_REGION}"

        echo "State bucket created and configured."
    fi
}

# Deploy primary region
deploy_primary() {
    local max_containers
    max_containers=$(jq -r ".regions[\"${PRIMARY_REGION}\"].max_containers" "${CONFIG_FILE}")

    echo ""
    echo "=========================================="
    echo "Deploying PRIMARY region: ${PRIMARY_REGION}"
    echo "=========================================="

    cd "${TERRAFORM_DIR}/primary"

    terraform init \
        -backend-config="bucket=${STATE_BUCKET}" \
        -backend-config="key=load-tests/primary/terraform.tfstate" \
        -backend-config="region=${STATE_REGION}" \
        -input=false

    if [[ "${ACTION}" == "plan" ]]; then
        terraform plan \
            -var="aws_region=${PRIMARY_REGION}" \
            -var="max_containers=${max_containers}"
    elif [[ "${DESTROY}" == "true" ]]; then
        terraform destroy \
            -var="aws_region=${PRIMARY_REGION}" \
            -var="max_containers=${max_containers}" \
            ${AUTO_APPROVE}
    else
        terraform apply \
            -var="aws_region=${PRIMARY_REGION}" \
            -var="max_containers=${max_containers}" \
            ${AUTO_APPROVE}
    fi

    cd "${PROJECT_ROOT}"
}

# Get primary terraform outputs
get_primary_outputs() {
    cd "${TERRAFORM_DIR}/primary"

    terraform init \
        -backend-config="bucket=${STATE_BUCKET}" \
        -backend-config="key=load-tests/primary/terraform.tfstate" \
        -backend-config="region=${STATE_REGION}" \
        -input=false \
        -reconfigure > /dev/null 2>&1

    S3_BUCKET_NAME=$(terraform output -raw s3_bucket_name 2>/dev/null || echo "")
    S3_BUCKET_ARN=$(terraform output -raw s3_bucket_arn 2>/dev/null || echo "")
    ECR_REPO_URL=$(terraform output -raw ecr_repository_url 2>/dev/null || echo "")

    cd "${PROJECT_ROOT}"

    if [[ -z "${S3_BUCKET_NAME}" || -z "${S3_BUCKET_ARN}" || -z "${ECR_REPO_URL}" ]]; then
        echo "ERROR: Could not retrieve primary terraform outputs."
        echo "  S3_BUCKET_NAME: ${S3_BUCKET_NAME:-<empty>}"
        echo "  S3_BUCKET_ARN: ${S3_BUCKET_ARN:-<empty>}"
        echo "  ECR_REPO_URL: ${ECR_REPO_URL:-<empty>}"
        echo "Make sure the primary region is deployed first."
        return 1
    fi

    echo "Primary outputs:"
    echo "  S3 Bucket: ${S3_BUCKET_NAME}"
    echo "  ECR Repo:  ${ECR_REPO_URL}"
}

# Deploy a satellite region
deploy_satellite() {
    local region="$1"
    local max_containers
    max_containers=$(jq -r ".regions[\"${region}\"].max_containers" "${CONFIG_FILE}")

    echo ""
    echo "=========================================="
    echo "Deploying SATELLITE region: ${region}"
    echo "=========================================="

    cd "${TERRAFORM_DIR}/satellite"

    # Use workspace per region for state isolation
    terraform init \
        -backend-config="bucket=${STATE_BUCKET}" \
        -backend-config="key=load-tests/satellite-${region}/terraform.tfstate" \
        -backend-config="region=${STATE_REGION}" \
        -input=false \
        -reconfigure

    if [[ "${ACTION}" == "plan" ]]; then
        terraform plan \
            -var="aws_region=${region}" \
            -var="primary_region=${PRIMARY_REGION}" \
            -var="primary_s3_bucket_name=${S3_BUCKET_NAME}" \
            -var="primary_s3_bucket_arn=${S3_BUCKET_ARN}" \
            -var="primary_ecr_repository_url=${ECR_REPO_URL}" \
            -var="max_containers=${max_containers}"
    elif [[ "${DESTROY}" == "true" ]]; then
        terraform destroy \
            -var="aws_region=${region}" \
            -var="primary_region=${PRIMARY_REGION}" \
            -var="primary_s3_bucket_name=${S3_BUCKET_NAME}" \
            -var="primary_s3_bucket_arn=${S3_BUCKET_ARN}" \
            -var="primary_ecr_repository_url=${ECR_REPO_URL}" \
            -var="max_containers=${max_containers}" \
            ${AUTO_APPROVE}
    else
        terraform apply \
            -var="aws_region=${region}" \
            -var="primary_region=${PRIMARY_REGION}" \
            -var="primary_s3_bucket_name=${S3_BUCKET_NAME}" \
            -var="primary_s3_bucket_arn=${S3_BUCKET_ARN}" \
            -var="primary_ecr_repository_url=${ECR_REPO_URL}" \
            -var="max_containers=${max_containers}" \
            ${AUTO_APPROVE}
    fi

    cd "${PROJECT_ROOT}"
}

# Main execution
bootstrap_state_bucket

if [[ "${DESTROY}" == "true" ]]; then
    # Destroy satellites first, then primary
    if [[ -z "${SATELLITE_ONLY}" ]] && [[ "${PRIMARY_ONLY}" != "true" ]]; then
        # Need primary outputs for satellite destroy vars
        get_primary_outputs || true

        for region in ${REGIONS}; do
            is_primary=$(jq -r ".regions[\"${region}\"].is_primary // false" "${CONFIG_FILE}")
            if [[ "${is_primary}" != "true" ]]; then
                deploy_satellite "${region}" || echo "WARNING: Failed to destroy satellite ${region}"
            fi
        done
    fi

    if [[ -z "${SATELLITE_ONLY}" ]]; then
        deploy_primary
    fi
else
    # Deploy primary first (unless satellite-only)
    if [[ -z "${SATELLITE_ONLY}" ]]; then
        deploy_primary
    fi

    # Get primary outputs for satellites
    if [[ "${PRIMARY_ONLY}" != "true" ]]; then
        get_primary_outputs

        if [[ -n "${SATELLITE_ONLY}" ]]; then
            deploy_satellite "${SATELLITE_ONLY}"
        else
            for region in ${REGIONS}; do
                is_primary=$(jq -r ".regions[\"${region}\"].is_primary // false" "${CONFIG_FILE}")
                if [[ "${is_primary}" != "true" ]]; then
                    deploy_satellite "${region}"
                fi
            done
        fi
    fi
fi

echo ""
echo "=========================================="
echo "Deployment Complete"
echo "=========================================="
echo "Action: ${ACTION}"
echo "State Bucket: ${STATE_BUCKET}"
for region in ${REGIONS}; do
    max_containers=$(jq -r ".regions[\"${region}\"].max_containers" "${CONFIG_FILE}")
    echo "  ${region}: ${max_containers} containers - arn:aws:states:${region}:${ACCOUNT_ID}:stateMachine:load-test-orchestrator"
done
