#!/usr/bin/env bash
# Step 2b - ECR, app IAM role, Jump Server, ALB + Auto Scaling group, S3 frontend and smoke test.
set -euo pipefail
source "$(dirname "$0")/common.sh"
mkdir -p "${SCRIPT_DIR}/tmp"

[[ -n "${VPC_ID:-}" && -n "${ALB_SG:-}" && -n "${APP_SG:-}" && -n "${JUMP_SG:-}" && -n "${ALERT_QUEUE_URL:-}" ]] \
  || { echo "ERROR: run 02-network-data.sh first." >&2; exit 1; }

echo "== ECR repository ${ECR_REPO}"
if ! aws ecr describe-repositories --repository-names "${ECR_REPO}" >/dev/null 2>&1; then
  aws ecr create-repository --repository-name "${ECR_REPO}" \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256 \
    --tags "Key=Project,Value=${PROJECT}" >/dev/null
fi
aws ecr put-lifecycle-policy --repository-name "${ECR_REPO}" --lifecycle-policy-text \
  '{"rules":[{"rulePriority":1,"description":"Keep last 10 images","selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":10},"action":{"type":"expire"}}]}' >/dev/null || true

ensure_role() {
  local role="$1" trust="$2"
  if ! aws iam get-role --role-name "${role}" >/dev/null 2>&1; then
    aws iam create-role --role-name "${role}" --assume-role-policy-document "file://${trust}" \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
  fi
  aws iam get-role --role-name "${role}" --query 'Role.Arn' --output text
}

ensure_instance_profile() {
  local role="$1" profile="$2"
  if ! aws iam get-instance-profile --instance-profile-name "${profile}" >/dev/null 2>&1; then
    sleep 5
    aws iam create-instance-profile --instance-profile-name "${profile}" \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
    aws iam add-role-to-instance-profile --instance-profile-name "${profile}" --role-name "${role}" >/dev/null
    sleep 5
  fi
}

echo "== EC2 IAM roles and instance profiles"
APP_ROLE_ARN="$(ensure_role "${APP_ROLE}" "${SCRIPT_DIR}/policies/ec2-trust.json")"
aws iam attach-role-policy --role-name "${APP_ROLE}" \
  --policy-arn "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" >/dev/null
render_template "${SCRIPT_DIR}/policies/app-instance-policy.json" > "${SCRIPT_DIR}/tmp/app-instance-policy.json"
aws iam put-role-policy --role-name "${APP_ROLE}" \
  --policy-name "FraudAppInstancePolicy" \
  --policy-document "file://${SCRIPT_DIR}/tmp/app-instance-policy.json"
APP_PROFILE="${APP_ROLE}-profile"
ensure_instance_profile "${APP_ROLE}" "${APP_PROFILE}"

JUMP_ROLE_ARN="$(ensure_role "${JUMP_ROLE}" "${SCRIPT_DIR}/policies/ec2-trust.json")"
aws iam attach-role-policy --role-name "${JUMP_ROLE}" \
  --policy-arn "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" >/dev/null
JUMP_PROFILE="${JUMP_ROLE}-profile"
ensure_instance_profile "${JUMP_ROLE}" "${JUMP_PROFILE}"

echo "== Packaging and uploading app code to S3"
python3 - "${REPO_DIR}/app" "/tmp/${PROJECT}-app.zip" <<'PY'
import pathlib, sys, zipfile
root = pathlib.Path(sys.argv[1])
dest = sys.argv[2]
skip_dirs = {"tests", "__pycache__", ".pytest_cache"}
with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
    for p in root.rglob("*"):
        if p.is_dir() or any(part in skip_dirs for part in p.parts):
            continue
        if p.suffix == ".pyc":
            continue
        z.write(p, arcname=str(p.relative_to(root)))
print("packaged", dest)
PY
aws s3 cp "/tmp/${PROJECT}-app.zip" "s3://${ARTIFACT_BUCKET}/app/app.zip" >/dev/null

AMI_ID="$(aws ssm get-parameters \
  --names /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query 'Parameters[0].Value' --output text)"

echo "== Jump Server (SSM Session Manager only, no public SSH port required)"
if [[ -z "${JUMP_INSTANCE_ID:-}" ]] || ! aws ec2 describe-instances \
  --instance-ids "${JUMP_INSTANCE_ID}" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null | grep -Eq 'running|pending'; then
  JUMP_INSTANCE_ID="$(aws ec2 run-instances \
    --image-id "${AMI_ID}" --instance-type t3.micro \
    --subnet-id "${PUB_A}" --security-group-ids "${JUMP_SG}" \
    --iam-instance-profile "Name=${JUMP_PROFILE}" \
    --metadata-options "HttpTokens=required,HttpEndpoint=enabled" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${PROJECT}-jump},{Key=Project,Value=${PROJECT}},{Key=Tier,Value=JumpServer}]" \
    --user-data "#!/bin/bash
systemctl enable --now amazon-ssm-agent || true" \
    --query 'Instances[0].InstanceId' --output text)"
  aws ec2 wait instance-running --instance-ids "${JUMP_INSTANCE_ID}"
fi
wait_for_ssm_online "${JUMP_INSTANCE_ID}" || true

echo "== Launch template for scoring app (Docker build from S3 artifact)"
render_template "${SCRIPT_DIR}/user-data.sh.tpl" \
  | sed -e "s|__AWS_REGION__|${AWS_REGION}|g" \
        -e "s|__CUSTOMERS_TABLE__|${CUSTOMERS_TABLE}|g" \
        -e "s|__TRANSACTIONS_TABLE__|${TRANSACTIONS_TABLE}|g" \
        -e "s|__ALERTS_TABLE__|${ALERTS_TABLE}|g" \
        -e "s|__ALERT_QUEUE_URL__|${ALERT_QUEUE_URL}|g" \
        -e "s|__ECR_URI__|${ECR_URI}|g" > "${SCRIPT_DIR}/tmp/user-data.sh"

LT_NAME="${PROJECT}-app-lt"
python3 - "${SCRIPT_DIR}/tmp/user-data.sh" "${AMI_ID}" "${APP_SG}" "${APP_PROFILE}" "${PROJECT}" "${SCRIPT_DIR}/tmp/launch-template.json" <<'PY'
import base64, json, pathlib, sys
ud_path, ami, sg, profile, project, out = sys.argv[1:7]
user_data = pathlib.Path(ud_path).read_bytes()
data = {
    "ImageId": ami,
    "InstanceType": "t3.micro",
    "SecurityGroupIds": [sg],
    "IamInstanceProfile": {"Name": profile},
    "UserData": base64.b64encode(user_data).decode(),
    "MetadataOptions": {"HttpTokens": "required", "HttpEndpoint": "enabled"},
    "BlockDeviceMappings": [{
        "DeviceName": "/dev/xvda",
        "Ebs": {"VolumeSize": 20, "VolumeType": "gp3", "Encrypted": True, "DeleteOnTermination": True},
    }],
    "TagSpecifications": [
        {"ResourceType": "instance", "Tags": [
            {"Key": "Name", "Value": f"{project}-app"},
            {"Key": "Project", "Value": project},
            {"Key": "Tier", "Value": "App"},
        ]},
        {"ResourceType": "volume", "Tags": [
            {"Key": "Name", "Value": f"{project}-app-volume"},
            {"Key": "Project", "Value": project},
        ]},
    ],
}
pathlib.Path(out).write_text(json.dumps(data))
PY

if aws ec2 describe-launch-templates --launch-template-names "${LT_NAME}" >/dev/null 2>&1; then
  latest_version="$(aws ec2 describe-launch-template-versions --launch-template-name "${LT_NAME}" \
    --query 'LaunchTemplateVersions[0].VersionNumber' --output text)"
  aws ec2 create-launch-template-version --launch-template-name "${LT_NAME}" \
    --source-version "${latest_version}" --launch-template-data "file://${SCRIPT_DIR}/tmp/launch-template.json" >/dev/null
else
  aws ec2 create-launch-template --launch-template-name "${LT_NAME}" \
    --launch-template-data "file://${SCRIPT_DIR}/tmp/launch-template.json" \
    --tag-specifications "ResourceType=launch-template,Tags=[{Key=Project,Value=${PROJECT}},{Key=Name,Value=${LT_NAME}}]" >/dev/null
fi
LT_ID="$(aws ec2 describe-launch-templates --launch-template-names "${LT_NAME}" --query 'LaunchTemplates[0].LaunchTemplateId' --output text)"

echo "== Application Load Balancer and target group"
TG_NAME="${PROJECT}-tg"
TG_ARN="$(aws elbv2 describe-target-groups --names "${TG_NAME}" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
[[ "${TG_ARN}" == "None" ]] && TG_ARN=""
if [[ -z "${TG_ARN}" ]]; then
  TG_ARN="$(aws elbv2 create-target-group --name "${TG_NAME}" --protocol HTTP --port 8000 \
    --vpc-id "${VPC_ID}" --target-type instance \
    --health-check-protocol HTTP --health-check-path /health \
    --health-check-interval-seconds 15 --health-check-timeout-seconds 5 \
    --healthy-threshold-count 2 --unhealthy-threshold-count 3 --matcher HttpCode=200 \
    --tags "Key=Project,Value=${PROJECT}" --query 'TargetGroups[0].TargetGroupArn' --output text)"
fi

ALB_NAME="${PROJECT}-alb"
ALB_ARN="$(aws elbv2 describe-load-balancers --names "${ALB_NAME}" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
[[ "${ALB_ARN}" == "None" ]] && ALB_ARN=""
if [[ -z "${ALB_ARN}" ]]; then
  ALB_ARN="$(aws elbv2 create-load-balancer --name "${ALB_NAME}" --type application \
    --scheme internet-facing --ip-address-type ipv4 \
    --subnets "${PUB_A}" "${PUB_B}" --security-groups "${ALB_SG}" \
    --tags "Key=Project,Value=${PROJECT}" --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
  aws elbv2 wait load-balancer-available --load-balancer-arns "${ALB_ARN}"
fi
ALB_DNS="$(aws elbv2 describe-load-balancers --load-balancer-arns "${ALB_ARN}" --query 'LoadBalancers[0].DNSName' --output text)"

listener_count="$(aws elbv2 describe-listeners --load-balancer-arn "${ALB_ARN}" --query 'Listeners | length(@)' --output text)"
if [[ "${listener_count}" == "0" ]]; then
  aws elbv2 create-listener --load-balancer-arn "${ALB_ARN}" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=${TG_ARN}" >/dev/null
fi

echo "== Auto Scaling group (min 1 / max 2 across two private subnets)"
ASG_NAME="${PROJECT}-app-asg"
if aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "${ASG_NAME}" \
  --query 'AutoScalingGroups | length(@)' --output text 2>/dev/null | grep -qx '1'; then
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "${ASG_NAME}" \
    --launch-template "LaunchTemplateName=${LT_NAME},Version=\$Latest" >/dev/null
else
  aws autoscaling create-auto-scaling-group --auto-scaling-group-name "${ASG_NAME}" \
    --launch-template "LaunchTemplateName=${LT_NAME},Version=\$Latest" \
    --min-size 1 --max-size 2 --desired-capacity 1 \
    --default-cooldown 120 --health-check-type ELB --health-check-grace-period 360 \
    --vpc-zone-identifier "${PRIV_A},${PRIV_B}" \
    --tags "Key=Project,Value=${PROJECT},PropagateAtLaunch=true" \
           "Key=Tier,Value=App,PropagateAtLaunch=true" \
           "Key=Name,Value=${PROJECT}-app,PropagateAtLaunch=true" >/dev/null
fi

if ! aws autoscaling describe-load-balancer-target-groups --auto-scaling-group-name "${ASG_NAME}" \
  --query 'LoadBalancerTargetGroups[].LoadBalancerTargetGroupARN' --output text 2>/dev/null | grep -q "${TG_ARN}"; then
  aws autoscaling attach-load-balancer-target-groups --auto-scaling-group-name "${ASG_NAME}" \
    --target-group-arns "${TG_ARN}" >/dev/null
fi

echo "== Waiting for the first healthy app target (Docker build takes ~1-3 minutes)..."
healthy=""
for _ in $(seq 1 72); do
  healthy="$(aws elbv2 describe-target-health --target-group-arn "${TG_ARN}" \
    --query 'TargetHealthDescriptions[?TargetHealth.State==`healthy`].Target.Id' --output text 2>/dev/null || true)"
  if [[ -n "${healthy}" && "${healthy}" != "None" ]]; then
    echo "Healthy target(s): ${healthy}"
    break
  fi
  sleep 10
done
if [[ -z "${healthy}" || "${healthy}" == "None" ]]; then
  echo "WARN: no healthy target yet. Inspect:"
  echo "  aws elbv2 describe-target-health --target-group-arn ${TG_ARN}"
  echo "  aws ssm start-session --target <app-instance-id> (then: docker logs fraud-api)"
fi

echo "== Publishing the client dashboard to S3 (API URL = ${API_URL:-http://${ALB_DNS}})"
API_URL="${API_URL:-http://${ALB_DNS}}"
sed "s|__API_BASE_URL__|${API_URL}|g" "${REPO_DIR}/client/index.html" > "/tmp/${PROJECT}-index.html"
aws s3 cp "/tmp/${PROJECT}-index.html" "s3://${FRONTEND_BUCKET}/index.html" \
  --content-type "text/html; charset=utf-8" --cache-control "no-cache" >/dev/null

echo "== Smoke test through the ALB"
for _ in $(seq 1 12); do
  if curl -fsS "http://${ALB_DNS}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 5
done
echo -n "GET /health -> "; curl -fsS "http://${ALB_DNS}/health" || true; echo
echo "POST /v1/transactions (safe) -> "
curl -fsS -X POST "http://${ALB_DNS}/v1/transactions" \
  -H "Content-Type: application/json" \
  -d '{"card_token":"tok_visa_4242","amount":24.99,"currency":"USD","country":"US","channel":"pos","merchant_category":"grocery","merchant_id":"M-1001"}' || true
echo
echo "POST /v1/transactions (fraud) -> "
curl -fsS -X POST "http://${ALB_DNS}/v1/transactions" \
  -H "Content-Type: application/json" \
  -d '{"card_token":"tok_highrisk_7777","amount":1800.00,"currency":"USD","country":"NG","ip_country":"NG","channel":"online","merchant_category":"gift_cards","merchant_id":"M-9001"}' || true
echo

save_state ECR_URI "${ECR_URI}"
save_state APP_ROLE_ARN "${APP_ROLE_ARN}"
save_state JUMP_ROLE_ARN "${JUMP_ROLE_ARN}"
save_state JUMP_INSTANCE_ID "${JUMP_INSTANCE_ID}"
save_state LT_NAME "${LT_NAME}"
save_state LT_ID "${LT_ID}"
save_state TG_NAME "${TG_NAME}"
save_state TG_ARN "${TG_ARN}"
save_state ALB_NAME "${ALB_NAME}"
save_state ALB_ARN "${ALB_ARN}"
save_state ALB_DNS "${ALB_DNS}"
save_state ASG_NAME "${ASG_NAME}"
save_state API_URL "${API_URL}"

ALB_ZONE_ID="$(aws elbv2 describe-load-balancers --load-balancer-arns "${ALB_ARN}" --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)"
save_state ALB_ZONE_ID "${ALB_ZONE_ID}"

cat <<EOF

Step 2b complete.
  API (ALB):     http://${ALB_DNS}
  Client (S3):   http://${FRONTEND_BUCKET}.s3-website-${AWS_REGION}.amazonaws.com
  Jump Server:   aws ssm start-session --target ${JUMP_INSTANCE_ID}
EOF
