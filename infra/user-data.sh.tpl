#!/bin/bash
set -euxo pipefail
exec > >(tee -a /var/log/fraud-bootstrap.log) 2>&1

dnf install -y docker unzip
if ! command -v aws >/dev/null 2>&1; then
  dnf install -y awscli || dnf install -y awscli-2 || true
fi
systemctl enable --now docker

mkdir -p /opt/fraud
cd /opt/fraud
aws s3 cp "s3://__ARTIFACT_BUCKET__/app/app.zip" /opt/fraud/app.zip
rm -rf /opt/fraud/app && mkdir -p /opt/fraud/app
unzip -o /opt/fraud/app.zip -d /opt/fraud/app
cd /opt/fraud/app

cat > /opt/fraud/app.env <<'ENVEOF'
AWS_REGION=__AWS_REGION__
CUSTOMERS_TABLE=__CUSTOMERS_TABLE__
TRANSACTIONS_TABLE=__TRANSACTIONS_TABLE__
ALERTS_TABLE=__ALERTS_TABLE__
ALERT_QUEUE_URL=__ALERT_QUEUE_URL__
FRAUD_OFFLINE=0
ENVEOF
chmod 600 /opt/fraud/app.env

docker build -t __ECR_URI__:bootstrap .
docker run -d --restart always --name fraud-api \
  --env-file /opt/fraud/app.env \
  -p 8000:8000 \
  --log-driver awslogs \
  --log-opt awslogs-region=__AWS_REGION__ \
  --log-opt awslogs-group=/fraud/api \
  --log-opt awslogs-stream="app-$(hostname -s)" \
  __ECR_URI__:bootstrap
