#!/bin/bash
set -euo pipefail

# Request Fargate vCPU quota increase for all regions in the config.
#
# Usage:
#   ./scripts/request-vcpu-quota.sh [--config FILE] [--vcpus NUMBER]
#
# The Fargate On-Demand vCPU quota code is L-3032A538.

export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${PROJECT_ROOT}/config/regions.json"
DESIRED_VCPUS=200

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            CONFIG_FILE="$2"
            shift 2
            ;;
        --vcpus)
            DESIRED_VCPUS="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [--config FILE] [--vcpus NUMBER]"
            exit 1
            ;;
    esac
done

QUOTA_CODE="L-3032A538"
SERVICE_CODE="fargate"
REGIONS=$(jq -r '.regions | keys[]' "${CONFIG_FILE}")

echo "=========================================="
echo "Fargate vCPU Quota Request"
echo "=========================================="
echo "Desired vCPUs: ${DESIRED_VCPUS}"
echo "Quota Code:    ${QUOTA_CODE}"
echo ""

for region in ${REGIONS}; do
    echo "--- ${region} ---"

    # Get current quota
    CURRENT=$(aws service-quotas get-service-quota \
        --region "${region}" \
        --service-code "${SERVICE_CODE}" \
        --quota-code "${QUOTA_CODE}" \
        --query 'Quota.Value' \
        --output text 2>/dev/null || echo "unknown")

    echo "  Current quota: ${CURRENT} vCPUs"

    if [[ "${CURRENT}" != "unknown" ]] && (( $(echo "${CURRENT} >= ${DESIRED_VCPUS}" | bc -l) )); then
        echo "  Already at or above ${DESIRED_VCPUS} vCPUs. Skipping."
        echo ""
        continue
    fi

    # Request increase
    CASE_ID=$(aws service-quotas request-service-quota-increase \
        --region "${region}" \
        --service-code "${SERVICE_CODE}" \
        --quota-code "${QUOTA_CODE}" \
        --desired-value "${DESIRED_VCPUS}" \
        --query 'RequestedQuota.Id' \
        --output text 2>&1) && {
        echo "  Quota increase requested. Case ID: ${CASE_ID}"
    } || {
        echo "  Failed to request quota increase: ${CASE_ID}"
    }

    echo ""
done

echo "=========================================="
echo "Done. Check the AWS Service Quotas console"
echo "to monitor request status."
echo "=========================================="
