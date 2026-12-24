"""AWS Lambda alert worker.

Triggered by the SQS fraud-alerts queue (declines only).  It:
  1. records the alert idempotently in DynamoDB (fraud-alerts),
  2. freezes the card token in DynamoDB (fraud-customers.status = frozen),
  3. simulates the SMS/e-mail notification through SNS.

Environment variables:
  ALERTS_TABLE     (default: fraud-alerts)
  CUSTOMERS_TABLE  (default: fraud-customers)
  SNS_TOPIC_ARN    (optional)
"""
from __future__ import annotations

import json
import os
from datetime import datetime, timezone
from decimal import Decimal
from typing import Any

import boto3
from botocore.exceptions import ClientError


def _dec(value: Any) -> Any:
    if isinstance(value, float):
        return Decimal(str(round(value, 6)))
    if isinstance(value, dict):
        return {k: _dec(v) for k, v in value.items() if v is not None}
    if isinstance(value, list):
        return [_dec(v) for v in value]
    return value


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


def handler(event: dict[str, Any], context: Any = None) -> dict[str, int]:
    region = os.environ.get("AWS_REGION", "us-east-1")
    dynamodb = boto3.resource("dynamodb", region_name=region)
    alerts_table = dynamodb.Table(os.environ.get("ALERTS_TABLE", "fraud-alerts"))
    customers_table = dynamodb.Table(os.environ.get("CUSTOMERS_TABLE", "fraud-customers"))
    topic_arn = os.environ.get("SNS_TOPIC_ARN", "")
    sns = boto3.client("sns", region_name=region) if topic_arn else None

    processed = 0
    skipped = 0

    for record in event.get("Records", []):
        try:
            body = json.loads(record.get("body", "{}"))
        except json.JSONDecodeError:
            skipped += 1
            continue

        transaction_id = body.get("transaction_id", "unknown")
        alert_id = body.get("alert_id", f"alert_{transaction_id}")
        now = _now()

        alert_item = _dec(
            {
                "alert_id": alert_id,
                "transaction_id": transaction_id,
                "card_token": body.get("card_token", ""),
                "customer_id": body.get("customer_id", "UNKNOWN"),
                "amount": body.get("amount", 0),
                "currency": body.get("currency", ""),
                "country": body.get("country", ""),
                "risk_score": body.get("risk_score", 0),
                "reasons": body.get("reasons", []),
                "action": "SMS_ALERT_SENT_AND_CARD_FROZEN",
                "processed_at": now,
                "source_timestamp": body.get("timestamp", now),
            }
        )

        try:
            alerts_table.put_item(
                Item=alert_item,
                ConditionExpression="attribute_not_exists(alert_id)",
            )
        except ClientError as exc:
            if exc.response.get("Error", {}).get("Code") == "ConditionalCheckFailedException":
                skipped += 1  # idempotent: SQS at-least-once delivery
                continue
            raise

        card_token = body.get("card_token")
        if card_token:
            try:
                customers_table.update_item(
                    Key={"card_token": card_token},
                    UpdateExpression=(
                        "SET #s = :frozen, frozen_reason = :reason, frozen_at = :ts"
                    ),
                    ExpressionAttributeNames={"#s": "status"},
                    ExpressionAttributeValues={
                        ":frozen": "frozen",
                        ":reason": ",".join(body.get("reasons", [])) or "FRAUD_DECLINE",
                        ":ts": now,
                    },
                    ConditionExpression="attribute_exists(card_token)",
                )
            except ClientError as exc:
                if exc.response.get("Error", {}).get("Code") != "ConditionalCheckFailedException":
                    raise

        if sns is not None:
            sns.publish(
                TopicArn=topic_arn,
                Subject=f"[FraudShield] Card frozen - {transaction_id}",
                Message=json.dumps(
                    {
                        "alert": "Suspicious card transaction declined; card frozen.",
                        "transaction_id": transaction_id,
                        "amount": body.get("amount"),
                        "currency": body.get("currency"),
                        "country": body.get("country"),
                        "risk_score": body.get("risk_score"),
                        "reasons": body.get("reasons", []),
                    }
                ),
            )

        processed += 1

    result = {"processed": processed, "skipped": skipped}
    print(json.dumps(result))
    return result
