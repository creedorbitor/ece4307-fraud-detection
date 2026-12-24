#!/usr/bin/env bash
# Step 1 - Role-based IAM users/groups with least-privilege policies + budget alert.
# Re-runnable: existing entities are kept and reported.
set -euo pipefail
source "$(dirname "$0")/common.sh"

require_env BUDGET_EMAIL
mkdir -p "${SCRIPT_DIR}/tmp"

echo "== Account ${ACCOUNT_ID} | region ${AWS_REGION} | project ${PROJECT} =="

ensure_policy() {
  local name="$1" file="$2" arn
  arn="arn:aws:iam::${ACCOUNT_ID}:policy/${name}"
  if aws iam get-policy --policy-arn "${arn}" >/dev/null 2>&1; then
    aws iam create-policy-version --policy-arn "${arn}" \
      --policy-document "file://${file}" --set-as-default >/dev/null 2>&1 || true
    echo "${arn}"
  else
    aws iam create-policy --policy-name "${name}" \
      --policy-document "file://${file}" \
      --query 'Policy.Arn' --output text
  fi
}

create_group_user() {
  local group="$1" policy_name="$2" policy_file="$3" user="$4"
  local rendered="${SCRIPT_DIR}/tmp/${policy_name}.json"
  render_template "${SCRIPT_DIR}/policies/${policy_file}" > "${rendered}"
  local policy_arn
  policy_arn="$(ensure_policy "${policy_name}" "${rendered}")"

  aws iam create-group --group-name "${group}" >/dev/null 2>&1 || true
  aws iam attach-group-policy --group-name "${group}" --policy-arn "${policy_arn}" >/dev/null

  aws iam create-user --user-name "${user}" >/dev/null 2>&1 || true
  aws iam add-user-to-group --group-name "${group}" --user-name "${user}"
  aws iam create-login-profile --user-name "${user}" \
    --password "${USER_INITIAL_PASSWORD}" --password-reset-required >/dev/null 2>&1 || true

  echo "  role ${group}: user=${user} policy=${policy_name}"
}

echo "-- Creating groups, users and scoped policies"
create_group_user "FraudFrontend"       "FraudFrontendPolicy"       "frontend-policy.json"        "frontend-dev"
create_group_user "FraudBackend"        "FraudBackendPolicy"        "backend-policy.json"         "backend-dev"
create_group_user "FraudML"             "FraudMLPolicy"             "ml-policy.json"              "ml-engineer"
create_group_user "FraudDBA"            "FraudDBAPolicy"            "dba-policy.json"             "dba-user"
create_group_user "FraudSecurityAudit"  "FraudSecurityAuditPolicy"  "security-auditor-policy.json" "security-auditor"

echo "-- Creating monthly AWS Budget with 50/80/100% alerts (${BUDGET_NAME})"
BUDGET_JSON="${SCRIPT_DIR}/tmp/budget.json"
cat > "${BUDGET_JSON}" <<EOF
{
  "BudgetName": "${BUDGET_NAME}",
  "BudgetLimit": {"Amount": "${MONTHLY_BUDGET}", "Unit": "USD"},
  "TimeUnit": "MONTHLY",
  "BudgetType": "COST",
  "CostFilters": {},
  "CostTypes": {"IncludeTaxes": true, "IncludeSubscription": true, "UseBlended": false, "IncludeRefund": false, "IncludeCredit": false, "IncludeUpfront": true, "IncludeRecurring": true, "IncludeOtherSubscription": true, "IncludeSupport": true, "IncludeDiscount": true, "UseAmortized": false}
}
EOF

NOTIFICATIONS_JSON="$(python3 - "$BUDGET_EMAIL" <<'PY'
import json, sys
email = sys.argv[1]
subs = [{"SubscriptionType": "EMAIL", "Address": email}]
out = []
for threshold in (50, 80, 100):
    out.append({
        "Notification": {
            "NotificationType": "ACTUAL",
            "ComparisonOperator": "GREATER_THAN",
            "Threshold": threshold,
            "ThresholdType": "PERCENTAGE",
        },
        "Subscribers": subs,
    })
out.append({
    "Notification": {
        "NotificationType": "FORECASTED",
        "ComparisonOperator": "GREATER_THAN",
        "Threshold": 100,
        "ThresholdType": "PERCENTAGE",
    },
    "Subscribers": subs,
})
print(json.dumps(out))
PY
)"

if aws budgets describe-budget --account-id "${ACCOUNT_ID}" --budget-name "${BUDGET_NAME}" >/dev/null 2>&1; then
  aws budgets update-budget --account-id "${ACCOUNT_ID}" --budget "file://${BUDGET_JSON}" >/dev/null || true
  echo "Budget already exists: ${BUDGET_NAME} (limit updated; notifications kept)"
else
  aws budgets create-budget --account-id "${ACCOUNT_ID}" \
    --budget "file://${BUDGET_JSON}" \
    --notifications-with-subscribers "${NOTIFICATIONS_JSON}" >/dev/null
  echo "Created budget ${BUDGET_NAME} (limit \$${MONTHLY_BUDGET}/month) -> ${BUDGET_EMAIL}"
fi

cat <<EOF

Step 1 complete.
IAM console: https://console.aws.amazon.com/iam/home#/users
Budgets console: https://console.aws.amazon.com/billing/home#/budgets
Initial lab console password for all 5 users: ${USER_INITIAL_PASSWORD}
Next: enable MFA for every user in the console; create CLI access keys only for the
profiles you need (frontend-dev, dba-user, ...) and store them with 'aws configure --profile NAME'.
EOF
