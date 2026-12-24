#!/usr/bin/env bash
# Step 5 - CloudWatch metric filters, alarms and dashboard for the fraud platform.
set -euo pipefail
source "$(dirname "$0")/common.sh"
mkdir -p "${SCRIPT_DIR}/tmp"

[[ -n "${ALB_ARN:-}" && -n "${ALERT_DLQ:-}" && -n "${SNS_TOPIC_ARN:-}" ]] \
  || { echo "ERROR: run 02-network-data.sh and 03-compute.sh first." >&2; exit 1; }

echo "== Log metric filters on ${LOG_GROUP}"
aws logs put-metric-filter --log-group-name "${LOG_GROUP}" \
  --filter-name "FraudDecisionLatency" \
  --filter-pattern '{ $.event = "decision" }' \
  --metric-transformations 'metricName=FraudEngineLatencyMs,metricNamespace=FraudShield,metricValue=$.latency_ms,defaultValue=0,unit=Milliseconds' >/dev/null
aws logs put-metric-filter --log-group-name "${LOG_GROUP}" \
  --filter-name "FraudDeclines" \
  --filter-pattern '{ $.event = "decision" && $.decision = "decline" }' \
  --metric-transformations 'metricName=FraudDeclines,metricNamespace=FraudShield,metricValue=1,defaultValue=0,unit=Count' >/dev/null
aws logs put-metric-filter --log-group-name "${LOG_GROUP}" \
  --filter-name "FraudDecisionsAll" \
  --filter-pattern '{ $.event = "decision" }' \
  --metric-transformations 'metricName=FraudDecisions,metricNamespace=FraudShield,metricValue=1,defaultValue=0,unit=Count' >/dev/null

ALB_DIM="${ALB_ARN#*:loadbalancer/}"

echo "== CloudWatch alarms (notifications -> ${SNS_TOPIC_ARN})"
aws cloudwatch put-metric-alarm \
  --alarm-name "fraud-engine-latency-high" \
  --alarm-description "Fraud engine p95 scoring latency above 50 ms" \
  --namespace "FraudShield" --metric-name "FraudEngineLatencyMs" \
  --extended-statistic p95 --period 60 --evaluation-periods 3 --datapoints-to-alarm 2 \
  --threshold 50 --comparison-operator GreaterThanThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "${SNS_TOPIC_ARN}" --ok-actions "${SNS_TOPIC_ARN}" \
  --tags "Key=Project,Value=${PROJECT}" >/dev/null

aws cloudwatch put-metric-alarm \
  --alarm-name "fraud-alb-5xx-high" \
  --alarm-description "ALB target 5xx errors above threshold" \
  --namespace "AWS/ApplicationELB" --metric-name "HTTPCode_Target_5XX_Count" \
  --dimensions "Name=LoadBalancer,Value=${ALB_DIM}" \
  --statistic Sum --period 60 --evaluation-periods 2 \
  --threshold 5 --comparison-operator GreaterThanThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "${SNS_TOPIC_ARN}" \
  --tags "Key=Project,Value=${PROJECT}" >/dev/null

aws cloudwatch put-metric-alarm \
  --alarm-name "fraud-dlq-messages" \
  --alarm-description "Alert dead-letter queue has messages" \
  --namespace "AWS/SQS" --metric-name "ApproximateNumberOfMessagesVisible" \
  --dimensions "Name=QueueName,Value=${ALERT_DLQ}" \
  --statistic Maximum --period 60 --evaluation-periods 1 \
  --threshold 0 --comparison-operator GreaterThanThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "${SNS_TOPIC_ARN}" \
  --tags "Key=Project,Value=${PROJECT}" >/dev/null

aws cloudwatch put-metric-alarm \
  --alarm-name "fraud-lambda-errors" \
  --alarm-description "Alert Lambda reported errors" \
  --namespace "AWS/Lambda" --metric-name "Errors" \
  --dimensions "Name=FunctionName,Value=${ALERT_LAMBDA}" \
  --statistic Sum --period 300 --evaluation-periods 1 \
  --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "${SNS_TOPIC_ARN}" \
  --tags "Key=Project,Value=${PROJECT}" >/dev/null

echo "== Dashboard fraud-shield"
python3 - "${SCRIPT_DIR}/tmp/dashboard.json" "${AWS_REGION}" "${ALB_DIM}" "${ALERT_DLQ}" "${ALERT_LAMBDA}" <<'PY'
import json, sys
out, region, alb, dlq, fn = sys.argv[1:6]
widgets = [
    {"type": "text", "x": 0, "y": 0, "width": 24, "height": 2,
     "properties": {"markdown": "# FraudShield — Real-Time Fraud Detection Operations\nRegion: **%s** · Decisions, latency, alerts and failure signals" % region}},
    {"type": "metric", "x": 0, "y": 2, "width": 12, "height": 6,
     "properties": {"title": "Fraud decisions & declines", "region": region, "stat": "Sum", "period": 60, "view": "timeSeries",
                    "metrics": [["FraudShield", "FraudDecisions", {"label": "All decisions"}],
                                ["FraudShield", "FraudDeclines", {"label": "Declines", "color": "#d13212"}]]}},
    {"type": "metric", "x": 12, "y": 2, "width": 12, "height": 6,
     "properties": {"title": "Scoring latency (ms) vs 50 ms SLO", "region": region, "stat": "p95", "period": 60, "view": "timeSeries",
                    "annotations": {"horizontal": [{"label": "50 ms SLO", "value": 50, "color": "#d13212"}]},
                    "metrics": [["FraudShield", "FraudEngineLatencyMs", {"label": "p95 latency", "stat": "p95"}]]}},
    {"type": "metric", "x": 0, "y": 8, "width": 8, "height": 5,
     "properties": {"title": "ALB requests & target 5xx", "region": region, "stat": "Sum", "period": 60, "view": "timeSeries",
                    "metrics": [["AWS/ApplicationELB", "RequestCount", "LoadBalancer", alb, {"label": "Requests"}],
                                ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", alb, {"label": "5xx", "color": "#d13212"}]]}},
    {"type": "metric", "x": 8, "y": 8, "width": 8, "height": 5,
     "properties": {"title": "Alert DLQ depth & Lambda errors", "region": region, "stat": "Sum", "period": 60, "view": "timeSeries",
                    "metrics": [["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", dlq, {"label": "DLQ visible"}],
                                ["AWS/Lambda", "Errors", "FunctionName", fn, {"label": "Lambda errors", "color": "#d13212"}]]}},
    {"type": "metric", "x": 16, "y": 8, "width": 8, "height": 5,
     "properties": {"title": "DynamoDB consumed capacity", "region": region, "stat": "Sum", "period": 60, "view": "timeSeries",
                    "metrics": [["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", "fraud-transactions", {"label": "Transactions WCU"}],
                                ["AWS/DynamoDB", "ConsumedReadCapacityUnits", "TableName", "fraud-customers", {"label": "Customers RCU"}],
                                ["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", "fraud-alerts", {"label": "Alerts WCU"}]]}},
]
open(out, "w").write(json.dumps({"widgets": widgets}))
PY
aws cloudwatch put-dashboard --dashboard-name "fraud-shield" \
  --dashboard-body "$(cat "${SCRIPT_DIR}/tmp/dashboard.json")" >/dev/null

cat <<EOF

Step 5 monitoring setup complete.
Dashboard: https://${AWS_REGION}.console.aws.amazon.com/cloudwatch/home?region=${AWS_REGION}#dashboards:name=fraud-shield
Alarms: fraud-engine-latency-high · fraud-alb-5xx-high · fraud-dlq-messages · fraud-lambda-errors
Logs Insights example:
  fields @timestamp, transaction_id, decision, risk_score, latency_ms, reasons
  | filter event = "decision"
  | stats count() as decisions, avg(latency_ms) as avg_ms, pct(latency_ms, 95) as p95_ms by decision
EOF
