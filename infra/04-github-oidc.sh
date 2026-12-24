#!/usr/bin/env bash
# Step 3 (prerequisite) - GitHub Actions OIDC provider + deploy role (no long-lived keys).
set -euo pipefail
source "$(dirname "$0")/common.sh"
mkdir -p "${SCRIPT_DIR}/tmp"

if [[ -z "${GITHUB_ORG:-}" || -z "${GITHUB_REPO:-}" || "${GITHUB_ORG}" == "your-github-username" ]]; then
  echo "ERROR: set GITHUB_ORG and GITHUB_REPO in infra/.env first." >&2
  exit 1
fi

PROVIDER_ARN="$(aws iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?contains(Arn, 'token.actions.githubusercontent.com')].Arn" \
  --output text 2>/dev/null | head -n1 || true)"
if [[ -z "${PROVIDER_ARN}" || "${PROVIDER_ARN}" == "None" ]]; then
  PROVIDER_ARN="$(aws iam create-open-id-connect-provider \
    --url "https://token.actions.githubusercontent.com" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "6938fd4d98bab03faadb97b34396831e3780aea1" "1c58a3a8518e8759bf075b76b750d4f2df264fcd" \
    --tags "Key=Project,Value=${PROJECT}" \
    --query 'OpenIDConnectProviderArn' --output text)"
  echo "Created OIDC provider ${PROVIDER_ARN}"
else
  echo "OIDC provider exists: ${PROVIDER_ARN}"
fi

TRUST_FILE="${SCRIPT_DIR}/tmp/github-oidc-trust.json"
cat > "${TRUST_FILE}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Federated": "${PROVIDER_ARN}"},
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": "repo:${GITHUB_ORG}/${GITHUB_REPO}:ref:refs/heads/main"
        }
      }
    }
  ]
}
EOF

if ! aws iam get-role --role-name "${GITHUB_ROLE}" >/dev/null 2>&1; then
  aws iam create-role --role-name "${GITHUB_ROLE}" \
    --assume-role-policy-document "file://${TRUST_FILE}" \
    --max-session-duration 3600 \
    --tags "Key=Project,Value=${PROJECT}" >/dev/null
else
  aws iam update-assume-role-policy --role-name "${GITHUB_ROLE}" \
    --policy-document "file://${TRUST_FILE}"
fi
GITHUB_ROLE_ARN="$(aws iam get-role --role-name "${GITHUB_ROLE}" --query 'Role.Arn' --output text)"

render_template "${SCRIPT_DIR}/policies/github-deploy-policy.json" > "${SCRIPT_DIR}/tmp/github-deploy-policy.json"
aws iam put-role-policy --role-name "${GITHUB_ROLE}" \
  --policy-name "FraudGitHubDeployPolicy" \
  --policy-document "file://${SCRIPT_DIR}/tmp/github-deploy-policy.json"

save_state GITHUB_ROLE_ARN "${GITHUB_ROLE_ARN}"

cat <<EOF

Step 3 IAM setup complete.
Role ARN: ${GITHUB_ROLE_ARN}
Trusted repo/branch: repo:${GITHUB_ORG}/${GITHUB_REPO}:ref:refs/heads/main

Add these GitHub repository VARIABLES (Settings -> Secrets and variables -> Actions -> Variables):
  AWS_REGION            = ${AWS_REGION}
  AWS_DEPLOY_ROLE_ARN   = ${GITHUB_ROLE_ARN}
  ECR_REPOSITORY        = ${ECR_REPO}
  FRONTEND_BUCKET       = ${FRONTEND_BUCKET}
  API_BASE_URL          = ${API_URL:-http://<your-alb-dns-or-cloudflare-hostname>}
EOF
