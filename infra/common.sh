#!/usr/bin/env bash
# Shared helpers for the ECE4307 Case Study #2 AWS lab scripts.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/.env"
  set +a
fi
if [[ -f "${SCRIPT_DIR}/.state.sh" ]]; then
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/.state.sh"
fi

export AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_DEFAULT_REGION="${AWS_REGION}"
export PROJECT="${PROJECT:-fraud}"
export AWS_PAGER=""

ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
export ACCOUNT_ID

export ARTIFACT_BUCKET="${ARTIFACT_BUCKET:-${PROJECT}-artifacts-${ACCOUNT_ID}}"
export FRONTEND_BUCKET="${FRONTEND_BUCKET:-${PROJECT}-frontend-${ACCOUNT_ID}}"
export ECR_REPO="${ECR_REPO:-${PROJECT}-api}"
export ECR_URI="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${ECR_REPO}"
export CUSTOMERS_TABLE="${PROJECT}-customers"
export TRANSACTIONS_TABLE="${PROJECT}-transactions"
export ALERTS_TABLE="${PROJECT}-alerts"
export ALERT_QUEUE="${PROJECT}-alerts-queue"
export ALERT_DLQ="${PROJECT}-alerts-dlq"
export SNS_TOPIC="${PROJECT}-alerts-topic"
export ALERT_LAMBDA="${PROJECT}-alert-worker"
export APP_ROLE="${PROJECT}-app-instance-role"
export JUMP_ROLE="${PROJECT}-jump-role"
export LAMBDA_ROLE="${PROJECT}-alert-lambda-role"
export GITHUB_ROLE="${PROJECT}-github-deploy-role"
export BUDGET_NAME="${PROJECT}-monthly-budget"
export LOG_GROUP="/fraud/api"

save_state() {
  local key="$1" value="$2"
  python3 - "${SCRIPT_DIR}/.state.sh" "${key}" "${value}" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
key, value = sys.argv[2], sys.argv[3]
lines = path.read_text().splitlines() if path.exists() else []
lines = [line for line in lines if not line.startswith(f"export {key}=")]
lines.append(f"export {key}={value!r}")
path.write_text("\n".join(lines) + "\n")
PY
}

render_template() {
  local src="$1"
  sed \
    -e "s|__ACCOUNT_ID__|${ACCOUNT_ID}|g" \
    -e "s|__REGION__|${AWS_REGION}|g" \
    -e "s|__PROJECT__|${PROJECT}|g" \
    -e "s|__ARTIFACT_BUCKET__|${ARTIFACT_BUCKET}|g" \
    -e "s|__FRONTEND_BUCKET__|${FRONTEND_BUCKET}|g" \
    -e "s|__ECR_REPO__|${ECR_REPO}|g" \
    -e "s|__ALERT_QUEUE_ARN__|${ALERT_QUEUE_ARN:-}|g" \
    -e "s|__SNS_TOPIC_ARN__|${SNS_TOPIC_ARN:-}|g" \
    "${src}"
}

ensure_bucket() {
  local bucket="$1"
  if ! aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
    if [[ "${AWS_REGION}" == "us-east-1" ]]; then
      aws s3api create-bucket --bucket "${bucket}" >/dev/null
    else
      aws s3api create-bucket --bucket "${bucket}" \
        --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
    fi
    echo "Created bucket ${bucket}"
  else
    echo "Bucket exists: ${bucket}"
  fi
}

wait_for_ssm_online() {
  local instance_id="$1"
  for _ in $(seq 1 40); do
    local status
    status="$(aws ssm describe-instance-information \
      --filters "Key=InstanceIds,Values=${instance_id}" \
      --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)"
    if [[ "${status}" == "Online" ]]; then
      echo "SSM agent online for ${instance_id}"
      return 0
    fi
    sleep 6
  done
  echo "WARN: ${instance_id} did not register with SSM within 4 minutes" >&2
  return 1
}

require_env() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "ERROR: ${name} is not set. Copy infra/env.example.sh to infra/.env and edit it." >&2
    exit 1
  fi
}
