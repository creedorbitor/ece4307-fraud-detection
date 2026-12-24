#!/usr/bin/env bash
# Step 2a - Networking, S3, DynamoDB, SQS/SNS, CloudWatch log group and the Lambda alert worker.
set -euo pipefail
source "$(dirname "$0")/common.sh"
mkdir -p "${SCRIPT_DIR}/tmp"

VPC_CIDR="10.20.0.0/16"
VPC_TAG_NAME="${PROJECT}-vpc"

echo "== S3 buckets"
ensure_bucket "${ARTIFACT_BUCKET}"
aws s3api put-public-access-block --bucket "${ARTIFACT_BUCKET}" \
  --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true" >/dev/null

ensure_bucket "${FRONTEND_BUCKET}"
aws s3api put-public-access-block --bucket "${FRONTEND_BUCKET}" \
  --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=false" >/dev/null
render_template "${SCRIPT_DIR}/policies/frontend-bucket-policy.json" > "${SCRIPT_DIR}/tmp/frontend-bucket-policy.json"
aws s3api put-bucket-policy --bucket "${FRONTEND_BUCKET}" \
  --policy "file://${SCRIPT_DIR}/tmp/frontend-bucket-policy.json"
aws s3api put-bucket-website --bucket "${FRONTEND_BUCKET}" \
  --website-configuration '{"IndexDocument":{"Suffix":"index.html"},"ErrorDocument":{"Key":"index.html"}}'

echo "== VPC and subnets"
if [[ -z "${VPC_ID:-}" ]]; then
  VPC_ID="$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${VPC_TAG_NAME}" \
    --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)"
  [[ "${VPC_ID}" == "None" ]] && VPC_ID=""
fi
if [[ -z "${VPC_ID}" ]]; then
  VPC_ID="$(aws ec2 create-vpc --cidr-block "${VPC_CIDR}" \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=${VPC_TAG_NAME}},{Key=Project,Value=${PROJECT}}]" \
    --query 'Vpc.VpcId' --output text)"
fi
aws ec2 modify-vpc-attribute --vpc-id "${VPC_ID}" --enable-dns-hostnames
aws ec2 modify-vpc-attribute --vpc-id "${VPC_ID}" --enable-dns-support

mapfile -t AZS < <(aws ec2 describe-availability-zones --query 'AvailabilityZones[0:2].ZoneName' --output text | tr '\t' '\n')
AZ1="${AZS[0]}"
AZ2="${AZS[1]}"

get_or_create_subnet() {
  local name="$1" cidr="$2" az="$3" tier="$4" public="$5" id
  id="$(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Name,Values=${name}" \
    --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)"
  [[ "${id}" == "None" ]] && id=""
  if [[ -z "${id}" ]]; then
    id="$(aws ec2 create-subnet --vpc-id "${VPC_ID}" --cidr-block "${cidr}" --availability-zone "${az}" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${name}},{Key=Project,Value=${PROJECT}},{Key=Tier,Value=${tier}}]" \
      --query 'Subnet.SubnetId' --output text)"
    if [[ "${public}" == "1" ]]; then
      aws ec2 modify-subnet-attribute --subnet-id "${id}" --map-public-ip-on-launch
    fi
  fi
  echo "${id}"
}

PUB_A="$(get_or_create_subnet "${PROJECT}-public-a"  "10.20.0.0/24"  "${AZ1}" "Public"  "1")"
PUB_B="$(get_or_create_subnet "${PROJECT}-public-b"  "10.20.1.0/24"  "${AZ2}" "Public"  "1")"
PRIV_A="$(get_or_create_subnet "${PROJECT}-private-a" "10.20.10.0/24" "${AZ1}" "Private" "0")"
PRIV_B="$(get_or_create_subnet "${PROJECT}-private-b" "10.20.11.0/24" "${AZ2}" "Private" "0")"

IGW_ID="$(aws ec2 describe-internet-gateways \
  --filters "Name=attachment.vpc-id,Values=${VPC_ID}" \
  --query 'InternetGateways[0].InternetGatewayId' --output text 2>/dev/null || true)"
[[ "${IGW_ID}" == "None" ]] && IGW_ID=""
if [[ -z "${IGW_ID}" ]]; then
  IGW_ID="$(aws ec2 create-internet-gateway \
    --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=${PROJECT}-igw},{Key=Project,Value=${PROJECT}}]" \
    --query 'InternetGateway.InternetGatewayId' --output text)"
  aws ec2 attach-internet-gateway --vpc-id "${VPC_ID}" --internet-gateway-id "${IGW_ID}"
fi

PUB_RT="$(aws ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Name,Values=${PROJECT}-public-rt" \
  --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || true)"
[[ "${PUB_RT}" == "None" ]] && PUB_RT=""
if [[ -z "${PUB_RT}" ]]; then
  PUB_RT="$(aws ec2 create-route-table --vpc-id "${VPC_ID}" \
    --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=${PROJECT}-public-rt},{Key=Project,Value=${PROJECT}}]" \
    --query 'RouteTable.RouteTableId' --output text)"
fi
aws ec2 create-route --route-table-id "${PUB_RT}" --destination-cidr-block "0.0.0.0/0" --gateway-id "${IGW_ID}" >/dev/null 2>&1 || true
aws ec2 associate-route-table --route-table-id "${PUB_RT}" --subnet-id "${PUB_A}" >/dev/null 2>&1 || true
aws ec2 associate-route-table --route-table-id "${PUB_RT}" --subnet-id "${PUB_B}" >/dev/null 2>&1 || true

if [[ -z "${NAT_ID:-}" ]]; then
  EIP_ALLOC="${EIP_ALLOC:-$(aws ec2 allocate-address --domain vpc \
    --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=${PROJECT}-nat-eip},{Key=Project,Value=${PROJECT}}]" \
    --query 'AllocationId' --output text)}"
  NAT_ID="$(aws ec2 create-nat-gateway --subnet-id "${PUB_A}" --allocation-id "${EIP_ALLOC}" \
    --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=${PROJECT}-nat},{Key=Project,Value=${PROJECT}}]" \
    --query 'NatGateway.NatGatewayId' --output text)"
fi
aws ec2 wait nat-gateway-available --nat-gateway-ids "${NAT_ID}"

PRIV_RT="$(aws ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Name,Values=${PROJECT}-private-rt" \
  --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || true)"
[[ "${PRIV_RT}" == "None" ]] && PRIV_RT=""
if [[ -z "${PRIV_RT}" ]]; then
  PRIV_RT="$(aws ec2 create-route-table --vpc-id "${VPC_ID}" \
    --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=${PROJECT}-private-rt},{Key=Project,Value=${PROJECT}}]" \
    --query 'RouteTable.RouteTableId' --output text)"
fi
aws ec2 create-route --route-table-id "${PRIV_RT}" --destination-cidr-block "0.0.0.0/0" --nat-gateway-id "${NAT_ID}" >/dev/null 2>&1 || true
aws ec2 associate-route-table --route-table-id "${PRIV_RT}" --subnet-id "${PRIV_A}" >/dev/null 2>&1 || true
aws ec2 associate-route-table --route-table-id "${PRIV_RT}" --subnet-id "${PRIV_B}" >/dev/null 2>&1 || true

# Free gateway endpoints keep DynamoDB/S3 traffic off the public internet.
for svc in dynamodb s3; do
  existing_ep="$(aws ec2 describe-vpc-endpoints \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=service-name,Values=com.amazonaws.${AWS_REGION}.${svc}" \
    --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null || true)"
  if [[ "${existing_ep}" == "None" || -z "${existing_ep}" ]]; then
    aws ec2 create-vpc-endpoint --vpc-id "${VPC_ID}" \
      --service-name "com.amazonaws.${AWS_REGION}.${svc}" \
      --route-table-ids "${PRIV_RT}" --vpc-endpoint-type Gateway \
      --tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=Name,Value=${PROJECT}-${svc}-endpoint},{Key=Project,Value=${PROJECT}}]" >/dev/null
  fi
done

get_or_create_sg() {
  local name="$1" desc="$2" id
  id="$(aws ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${name}" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)"
  [[ "${id}" == "None" ]] && id=""
  if [[ -z "${id}" ]]; then
    id="$(aws ec2 create-security-group --group-name "${name}" --description "${desc}" --vpc-id "${VPC_ID}" \
      --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=${name}},{Key=Project,Value=${PROJECT}}]" \
      --query 'GroupId' --output text)"
  fi
  echo "${id}"
}

echo "== Security groups"
ALB_SG="$(get_or_create_sg "${PROJECT}-alb-sg" "Public ALB - lock to Cloudflare IPs in Step 4")"
APP_SG="$(get_or_create_sg "${PROJECT}-app-sg" "Private scoring app instances")"
JUMP_SG="$(get_or_create_sg "${PROJECT}-jump-sg" "Jump server - SSM only")"

aws ec2 authorize-security-group-ingress --group-id "${ALB_SG}" \
  --ip-permissions 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description="Temporary HTTP - lock to Cloudflare in Step 4"}]' >/dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "${APP_SG}" \
  --ip-permissions "IpProtocol=tcp,FromPort=8000,ToPort=8000,UserIdGroupPairs=[{GroupId=${ALB_SG},Description=\"ALB to scoring API\"},{GroupId=${JUMP_SG},Description=\"Jump server health checks\"}]" >/dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "${APP_SG}" \
  --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,UserIdGroupPairs=[{GroupId=${JUMP_SG},Description=\"Optional SSH from jump server\"}]" >/dev/null 2>&1 || true
if [[ -n "${MY_IP_CIDR:-}" && "${MY_IP_CIDR}" != "203.0.113.10/32" ]]; then
  aws ec2 authorize-security-group-ingress --group-id "${JUMP_SG}" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${MY_IP_CIDR},Description=\"Admin SSH\"}]" >/dev/null 2>&1 || true
fi

echo "== DynamoDB tables"
create_table_if_missing() {
  local name="$1" key="$2"
  if ! aws dynamodb describe-table --table-name "${name}" >/dev/null 2>&1; then
    aws dynamodb create-table --table-name "${name}" \
      --attribute-definitions "AttributeName=${key},AttributeType=S" \
      --key-schema "AttributeName=${key},KeyType=HASH" \
      --billing-mode PAY_PER_REQUEST \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
    aws dynamodb wait table-exists --table-name "${name}"
    echo "Created table ${name}"
  else
    echo "Table exists: ${name}"
  fi
}
create_table_if_missing "${CUSTOMERS_TABLE}" "card_token"
create_table_if_missing "${TRANSACTIONS_TABLE}" "transaction_id"
create_table_if_missing "${ALERTS_TABLE}" "alert_id"

echo "== SQS queues and SNS topic"
queue_url_or_empty() {
  aws sqs get-queue-url --queue-name "$1" --query QueueUrl --output text 2>/dev/null || true
}
ALERT_DLQ_URL="$(queue_url_or_empty "${ALERT_DLQ}")"
[[ "${ALERT_DLQ_URL}" == "None" ]] && ALERT_DLQ_URL=""
if [[ -z "${ALERT_DLQ_URL}" ]]; then
  ALERT_DLQ_URL="$(aws sqs create-queue --queue-name "${ALERT_DLQ}" \
    --attributes '{"MessageRetentionPeriod":"345600"}' --query QueueUrl --output text)"
fi
ALERT_DLQ_ARN="$(aws sqs get-queue-attributes --queue-url "${ALERT_DLQ_URL}" \
  --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)"

ALERT_QUEUE_URL="$(queue_url_or_empty "${ALERT_QUEUE}")"
[[ "${ALERT_QUEUE_URL}" == "None" ]] && ALERT_QUEUE_URL=""
if [[ -z "${ALERT_QUEUE_URL}" ]]; then
  ALERT_QUEUE_URL="$(aws sqs create-queue --queue-name "${ALERT_QUEUE}" \
    --attributes "{\"VisibilityTimeout\":\"60\",\"MessageRetentionPeriod\":\"345600\",\"RedrivePolicy\":\"{\\\"deadLetterTargetArn\\\":\\\"${ALERT_DLQ_ARN}\\\",\\\"maxReceiveCount\\\":\\\"3\\\"}\"}" \
    --query QueueUrl --output text)"
fi
ALERT_QUEUE_ARN="$(aws sqs get-queue-attributes --queue-url "${ALERT_QUEUE_URL}" \
  --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)"

SNS_TOPIC_ARN="$(aws sns create-topic --name "${SNS_TOPIC}" --tags "Key=Project,Value=${PROJECT}" --query TopicArn --output text)"
if [[ -n "${ALERT_EMAIL:-}" && "${ALERT_EMAIL}" != *"example.com"* ]]; then
  if ! aws sns list-subscriptions-by-topic --topic-arn "${SNS_TOPIC_ARN}" \
    --query "Subscriptions[?Endpoint=='${ALERT_EMAIL}'].SubscriptionArn" --output text | grep -q .; then
    aws sns subscribe --topic-arn "${SNS_TOPIC_ARN}" --protocol email --notification-endpoint "${ALERT_EMAIL}" >/dev/null
    echo "SNS e-mail subscription created - confirm it from your inbox."
  fi
else
  echo "WARN: ALERT_EMAIL is not configured; skipping SNS e-mail subscription."
fi

echo "== CloudWatch log group ${LOG_GROUP}"
if ! aws logs describe-log-groups --log-group-name-prefix "${LOG_GROUP}" \
  --query "logGroups[?logGroupName=='${LOG_GROUP}'].logGroupName" --output text | grep -q .; then
  aws logs create-log-group --log-group-name "${LOG_GROUP}"
  aws logs put-retention-policy --log-group-name "${LOG_GROUP}" --retention-in-days 7
fi

echo "== Lambda alert worker (SQS -> DynamoDB alerts + card freeze + SNS)"
if ! aws iam get-role --role-name "${LAMBDA_ROLE}" >/dev/null 2>&1; then
  aws iam create-role --role-name "${LAMBDA_ROLE}" \
    --assume-role-policy-document "file://${SCRIPT_DIR}/policies/lambda-trust.json" \
    --tags "Key=Project,Value=${PROJECT}" >/dev/null
fi
LAMBDA_ROLE_ARN="$(aws iam get-role --role-name "${LAMBDA_ROLE}" --query 'Role.Arn' --output text)"
render_template "${SCRIPT_DIR}/policies/lambda-alert-policy.json" > "${SCRIPT_DIR}/tmp/lambda-alert-policy.json"
aws iam put-role-policy --role-name "${LAMBDA_ROLE}" \
  --policy-name "FraudAlertLambdaPolicy" \
  --policy-document "file://${SCRIPT_DIR}/tmp/lambda-alert-policy.json"

python3 - "${REPO_DIR}/lambda/alert_worker.py" "/tmp/${PROJECT}-alert-worker.zip" <<'PY'
import sys, zipfile
src, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
    z.write(src, arcname="alert_worker.py")
PY

LAMBDA_ENV="Variables={ALERTS_TABLE=${ALERTS_TABLE},CUSTOMERS_TABLE=${CUSTOMERS_TABLE},SNS_TOPIC_ARN=${SNS_TOPIC_ARN}}"
if aws lambda get-function --function-name "${ALERT_LAMBDA}" >/dev/null 2>&1; then
  aws lambda update-function-code --function-name "${ALERT_LAMBDA}" \
    --zip-file "fileb:///tmp/${PROJECT}-alert-worker.zip" >/dev/null
  aws lambda wait function-updated --function-name "${ALERT_LAMBDA}" || true
  aws lambda update-function-configuration --function-name "${ALERT_LAMBDA}" \
    --runtime python3.12 --handler alert_worker.handler --timeout 15 --memory-size 256 \
    --environment "${LAMBDA_ENV}" >/dev/null
else
  sleep 5
  aws lambda create-function --function-name "${ALERT_LAMBDA}" \
    --package-type Zip --runtime python3.12 --role "${LAMBDA_ROLE_ARN}" \
    --handler alert_worker.handler --zip-file "fileb:///tmp/${PROJECT}-alert-worker.zip" \
    --timeout 15 --memory-size 256 --environment "${LAMBDA_ENV}" \
    --tags "Project=${PROJECT}" >/dev/null
fi
for _ in $(seq 1 20); do
  state="$(aws lambda get-function-configuration --function-name "${ALERT_LAMBDA}" --query State --output text 2>/dev/null || true)"
  [[ "${state}" == "Active" ]] && break
  sleep 2
done

existing_mapping="$(aws lambda list-event-source-mappings --function-name "${ALERT_LAMBDA}" \
  --event-source-arn "${ALERT_QUEUE_ARN}" --query 'EventSourceMappings[0].UUID' --output text 2>/dev/null || true)"
if [[ "${existing_mapping}" == "None" || -z "${existing_mapping}" ]]; then
  aws lambda create-event-source-mapping --function-name "${ALERT_LAMBDA}" \
    --event-source-arn "${ALERT_QUEUE_ARN}" --batch-size 10 --enabled >/dev/null
fi

echo "== Seeding DynamoDB demo customer profiles"
python3 "${REPO_DIR}/scripts/seed_data.py"

save_state VPC_ID "${VPC_ID}"
save_state AZ1 "${AZ1}"
save_state AZ2 "${AZ2}"
save_state PUB_A "${PUB_A}"
save_state PUB_B "${PUB_B}"
save_state PRIV_A "${PRIV_A}"
save_state PRIV_B "${PRIV_B}"
save_state IGW_ID "${IGW_ID}"
save_state NAT_ID "${NAT_ID}"
save_state EIP_ALLOC "${EIP_ALLOC:-}"
save_state PUB_RT "${PUB_RT}"
save_state PRIV_RT "${PRIV_RT}"
save_state ALB_SG "${ALB_SG}"
save_state APP_SG "${APP_SG}"
save_state JUMP_SG "${JUMP_SG}"
save_state ALERT_QUEUE_URL "${ALERT_QUEUE_URL}"
save_state ALERT_QUEUE_ARN "${ALERT_QUEUE_ARN}"
save_state ALERT_DLQ_URL "${ALERT_DLQ_URL}"
save_state ALERT_DLQ_ARN "${ALERT_DLQ_ARN}"
save_state SNS_TOPIC_ARN "${SNS_TOPIC_ARN}"
save_state SNS_TOPIC_NAME "${SNS_TOPIC}"
save_state LAMBDA_ROLE "${LAMBDA_ROLE}"
save_state LAMBDA_ROLE_ARN "${LAMBDA_ROLE_ARN}"

echo
echo "Step 2a complete: VPC=${VPC_ID} NAT=${NAT_ID} ALB_SG=${ALB_SG} queue=${ALERT_QUEUE_URL}"
