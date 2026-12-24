#!/usr/bin/env bash
# Step 5 - remove EVERY temporary AWS resource created by the lab scripts.
# Safe to re-run. Cloudflare DNS / Tunnel / WARP settings must be deleted manually
# in the Cloudflare dashboard (they are not AWS resources).
set -uo pipefail
source "$(dirname "$0")/common.sh"

run() { echo "+ $*"; "$@" >/dev/null 2>&1 || true; }

echo "== 0. Resolving resource IDs from state / tags (account ${ACCOUNT_ID}, region ${AWS_REGION})"
ASG_NAME="${ASG_NAME:-${PROJECT}-app-asg}"
ALB_NAME="${ALB_NAME:-${PROJECT}-alb}"
ALB_ARN="${ALB_ARN:-$(aws elbv2 describe-load-balancers --names "${ALB_NAME}" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)}"
[[ "${ALB_ARN}" == "None" ]] && ALB_ARN=""
TG_ARN="${TG_ARN:-$(aws elbv2 describe-target-groups --names "${PROJECT}-tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)}"
[[ "${TG_ARN}" == "None" ]] && TG_ARN=""
LT_NAME="${LT_NAME:-${PROJECT}-app-lt}"
VPC_ID="${VPC_ID:-$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${PROJECT}-vpc" --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)}"
[[ "${VPC_ID}" == "None" ]] && VPC_ID=""

echo "== 1. Auto Scaling group, ALB, target group, launch template"
run aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "${ASG_NAME}" --force-delete
if [[ -n "${ALB_ARN}" ]]; then
  run aws elbv2 delete-load-balancer --load-balancer-arn "${ALB_ARN}"
  for _ in $(seq 1 30); do
    state="$(aws elbv2 describe-load-balancers --load-balancer-arns "${ALB_ARN}" --query 'LoadBalancers[0].State.Code' --output text 2>/dev/null || echo gone)"
    [[ "${state}" == "gone" || "${state}" == "None" ]] && break
    sleep 5
  done
fi
[[ -n "${TG_ARN}" ]] && run aws elbv2 delete-target-group --target-group-arn "${TG_ARN}"
run aws ec2 delete-launch-template --launch-template-name "${LT_NAME}"

echo "== 2. EC2 instances tagged Project=${PROJECT} (app + jump server)"
INSTANCE_IDS="$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=${PROJECT}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)"
if [[ -n "${INSTANCE_IDS}" && "${INSTANCE_IDS}" != "None" ]]; then
  echo "Terminating: ${INSTANCE_IDS}"
  run aws ec2 terminate-instances --instance-ids ${INSTANCE_IDS}
  for _ in $(seq 1 40); do
    remaining="$(aws ec2 describe-instances --instance-ids ${INSTANCE_IDS} \
      --query 'Reservations[].Instances[?State.Name!=`terminated`].InstanceId' --output text 2>/dev/null || true)"
    [[ -z "${remaining}" || "${remaining}" == "None" ]] && break
    sleep 6
  done
fi

echo "== 3. Lambda alert worker"
run aws lambda delete-function --function-name "${ALERT_LAMBDA}"
for _ in $(seq 1 20); do
  aws lambda get-function --function-name "${ALERT_LAMBDA}" >/dev/null 2>&1 || break
  sleep 3
done

echo "== 4. SQS, SNS, DynamoDB, ECR, CloudWatch logs, budget"
for q in "${PROJECT}-alerts-queue" "${PROJECT}-alerts-dlq"; do
  url="$(aws sqs get-queue-url --queue-name "${q}" --query QueueUrl --output text 2>/dev/null || true)"
  [[ -n "${url}" && "${url}" != "None" ]] && run aws sqs delete-queue --queue-url "${url}"
done
run aws sns delete-topic --topic-arn "arn:aws:sns:${AWS_REGION}:${ACCOUNT_ID}:${PROJECT}-alerts-topic"
for t in "${PROJECT}-customers" "${PROJECT}-transactions" "${PROJECT}-alerts"; do
  run aws dynamodb delete-table --table-name "${t}"
done
run aws ecr delete-repository --repository-name "${PROJECT}-api" --force
run aws logs delete-log-group --log-group-name "/fraud/api"
run aws logs delete-log-group --log-group-name "/aws/lambda/${PROJECT}-alert-worker"
run aws budgets delete-budget --account-id "${ACCOUNT_ID}" --budget-name "${PROJECT}-monthly-budget"

echo "== 4b. CloudWatch alarms, dashboard and metric filters"
run aws cloudwatch delete-alarms --alarm-names fraud-engine-latency-high fraud-alb-5xx-high fraud-dlq-messages fraud-lambda-errors
run aws cloudwatch delete-dashboards --dashboard-names fraud-shield
for mf in FraudDecisionLatency FraudDeclines FraudDecisionsAll; do
  run aws logs delete-metric-filter --log-group-name "/fraud/api" --filter-name "${mf}"
done

echo "== 5. Networking (VPC endpoints, NAT + EIP, security groups, subnets, IGW, VPC)"
if [[ -n "${VPC_ID}" ]]; then
  ep_ids="$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=${VPC_ID}" --query 'VpcEndpoints[].VpcEndpointId' --output text 2>/dev/null || true)"
  if [[ -n "${ep_ids}" && "${ep_ids}" != "None" ]]; then
    for ep in ${ep_ids}; do run aws ec2 delete-vpc-endpoint --vpc-endpoint-id "${ep}"; done
    sleep 10
  fi
  nat_ids="$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=${VPC_ID}" "Name=state,Values=available,pending,failed" --query 'NatGateways[].NatGatewayId' --output text 2>/dev/null || true)"
  alloc_ids=""
  if [[ -n "${nat_ids}" && "${nat_ids}" != "None" ]]; then
    alloc_ids="$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=${VPC_ID}" --query 'NatGateways[].NatGatewayAddresses[].AllocationId' --output text 2>/dev/null || true)"
    for nat in ${nat_ids}; do run aws ec2 delete-nat-gateway --nat-gateway-id "${nat}"; done
    for _ in $(seq 1 40); do
      state="$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=${VPC_ID}" --query 'NatGateways[].State' --output text 2>/dev/null || true)"
      [[ -z "${state}" || "${state}" == "None" || "${state}" == *deleted* ]] && break
      sleep 6
    done
  fi
  if [[ -n "${alloc_ids}" && "${alloc_ids}" != "None" ]]; then
    for alloc in ${alloc_ids}; do [[ "${alloc}" != "None" ]] && run aws ec2 release-address --allocation-id "${alloc}"; done
  fi
  sg_ids="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Project,Values=${PROJECT}" --query 'SecurityGroups[].GroupId' --output text 2>/dev/null || true)"
  for sg in ${sg_ids}; do
    [[ "${sg}" == "None" ]] && continue
    perms="$(aws ec2 describe-security-groups --group-ids "${sg}" --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null || echo '[]')"
    if [[ "${perms}" != "[]" && "${perms}" != "null" ]]; then
      run aws ec2 revoke-security-group-ingress --group-id "${sg}" --ip-permissions "${perms}"
    fi
  done
  for sg in ${sg_ids}; do [[ "${sg}" != "None" ]] && run aws ec2 delete-security-group --group-id "${sg}"; done

  sub_ids="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" --query 'Subnets[].SubnetId' --output text 2>/dev/null || true)"
  rt_ids="$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Project,Values=${PROJECT}" --query 'RouteTables[].RouteTableId' --output text 2>/dev/null || true)"
  for rt in ${rt_ids}; do
    [[ "${rt}" == "None" ]] && continue
    assoc_ids="$(aws ec2 describe-route-tables --route-table-ids "${rt}" --query 'RouteTables[0].Associations[].RouteTableAssociationId' --output text 2>/dev/null || true)"
    for a in ${assoc_ids}; do [[ "${a}" != "None" ]] && run aws ec2 disassociate-route-table --association-id "${a}"; done
    run aws ec2 delete-route-table --route-table-id "${rt}"
  done
  igw_ids="$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=${VPC_ID}" --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null || true)"
  for igw in ${igw_ids}; do
    [[ "${igw}" == "None" ]] && continue
    run aws ec2 detach-internet-gateway --internet-gateway-id "${igw}" --vpc-id "${VPC_ID}"
    run aws ec2 delete-internet-gateway --internet-gateway-id "${igw}"
  done
  for sub in ${sub_ids}; do [[ "${sub}" != "None" ]] && run aws ec2 delete-subnet --subnet-id "${sub}"; done
  run aws ec2 delete-vpc --vpc-id "${VPC_ID}"
fi

echo "== 6. S3 buckets (empty then delete)"
for bucket in "${ARTIFACT_BUCKET}" "${FRONTEND_BUCKET}"; do
  if aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
    run aws s3 rm "s3://${bucket}" --recursive
    run aws s3api delete-bucket --bucket "${bucket}"
  fi
done

echo "== 7. IAM (roles, instance profiles, users, groups, local policies, OIDC provider)"
for role in "${PROJECT}-app-instance-role" "${PROJECT}-jump-role" "${PROJECT}-alert-lambda-role" "${PROJECT}-github-deploy-role"; do
  if aws iam get-role --role-name "${role}" >/dev/null 2>&1; then
    for p in $(aws iam list-attached-role-policies --role-name "${role}" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
      run aws iam detach-role-policy --role-name "${role}" --policy-arn "${p}"
    done
    for p in $(aws iam list-role-policies --role-name "${role}" --query 'PolicyNames[]' --output text 2>/dev/null); do
      run aws iam delete-role-policy --role-name "${role}" --policy-name "${p}"
    done
  fi
done
for profile in "${PROJECT}-app-instance-role-profile" "${PROJECT}-jump-role-profile"; do
  if aws iam get-instance-profile --instance-profile-name "${profile}" >/dev/null 2>&1; then
    for r in $(aws iam get-instance-profile --instance-profile-name "${profile}" --query 'InstanceProfile.Roles[].RoleName' --output text 2>/dev/null); do
      run aws iam remove-role-from-instance-profile --instance-profile-name "${profile}" --role-name "${r}"
    done
    run aws iam delete-instance-profile --instance-profile-name "${profile}"
  fi
done
for role in "${PROJECT}-app-instance-role" "${PROJECT}-jump-role" "${PROJECT}-alert-lambda-role" "${PROJECT}-github-deploy-role"; do
  run aws iam delete-role --role-name "${role}"
done

for user in frontend-dev backend-dev ml-engineer dba-user security-auditor; do
  if aws iam get-user --user-name "${user}" >/dev/null 2>&1; then
    for key in $(aws iam list-access-keys --user-name "${user}" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null); do
      run aws iam delete-access-key --user-name "${user}" --access-key-id "${key}"
    done
    for mfa in $(aws iam list-mfa-devices --user-name "${user}" --query 'MFADevices[].SerialNumber' --output text 2>/dev/null); do
      [[ "${mfa}" == "None" ]] && continue
      run aws iam deactivate-mfa-device --user-name "${user}" --serial-number "${mfa}"
      run aws iam delete-virtual-mfa-device --serial-number "${mfa}"
    done
    run aws iam delete-login-profile --user-name "${user}"
    for g in $(aws iam list-groups-for-user --user-name "${user}" --query 'Groups[].GroupName' --output text 2>/dev/null); do
      run aws iam remove-user-from-group --group-name "${g}" --user-name "${user}"
    done
    run aws iam delete-user --user-name "${user}"
  fi
done
for group in FraudFrontend FraudBackend FraudML FraudDBA FraudSecurityAudit; do
  if aws iam get-group --group-name "${group}" >/dev/null 2>&1; then
    for p in $(aws iam list-attached-group-policies --group-name "${group}" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
      run aws iam detach-group-policy --group-name "${group}" --policy-arn "${p}"
    done
    run aws iam delete-group --group-name "${group}"
  fi
done
for pol in $(aws iam list-policies --scope Local --query "Policies[?starts_with(PolicyName, 'Fraud')].Arn" --output text 2>/dev/null); do
  for ver in $(aws iam list-policy-versions --policy-arn "${pol}" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text 2>/dev/null); do
    [[ "${ver}" == "None" ]] && continue
    run aws iam delete-policy-version --policy-arn "${pol}" --version-id "${ver}"
  done
  run aws iam delete-policy --policy-arn "${pol}"
done
provider="$(aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[?contains(Arn, 'token.actions.githubusercontent.com')].Arn" --output text 2>/dev/null | head -n1 || true)"
[[ -n "${provider}" && "${provider}" != "None" ]] && run aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "${provider}"

echo "== 8. Cleanup verification"
echo "-- Running EC2 instances tagged Project=${PROJECT}:"
aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=${PROJECT}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output text 2>/dev/null || true
echo "-- DynamoDB tables named ${PROJECT}-*:"
aws dynamodb list-tables --query "TableNames[?starts_with(@, '${PROJECT}-')]" --output text 2>/dev/null || true
echo "-- S3 buckets (${ARTIFACT_BUCKET}, ${FRONTEND_BUCKET}):"
for b in "${ARTIFACT_BUCKET}" "${FRONTEND_BUCKET}"; do
  if aws s3api head-bucket --bucket "${b}" >/dev/null 2>&1; then echo "STILL EXISTS: ${b}"; else echo "deleted: ${b}"; fi
done
echo "-- ECR repository:"
aws ecr describe-repositories --repository-names "${PROJECT}-api" --query 'repositories[].repositoryName' --output text 2>/dev/null || echo "deleted"
echo "-- Lambda function:"
aws lambda get-function --function-name "${PROJECT}-alert-worker" --query 'Configuration.FunctionName' --output text 2>/dev/null || echo "deleted"
echo "-- Budget:"
aws budgets describe-budget --account-id "${ACCOUNT_ID}" --budget-name "${PROJECT}-monthly-budget" --query 'Budget.BudgetName' --output text 2>/dev/null || echo "deleted"

echo
echo "AWS cleanup complete. Remember to remove Cloudflare DNS records / Tunnel / WARP devices manually."
