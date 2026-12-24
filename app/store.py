"""Data-access layer.

FRAUD_OFFLINE=1 uses a seeded in-memory store (unit tests, local demo, CI).
Otherwise the same interface talks to DynamoDB + SQS in AWS.
"""
from __future__ import annotations

import copy
import os
import threading
from datetime import datetime, timezone
from decimal import Decimal
from typing import Any

SEED_CUSTOMERS: list[dict[str, Any]] = [
    {
        "card_token": "tok_visa_4242",
        "customer_id": "CUST-1001",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": 45.0,
        "daily_limit": 500.0,
        "risk_segment": "low",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_mc_5555",
        "customer_id": "CUST-1002",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": 120.0,
        "daily_limit": 800.0,
        "risk_segment": "medium",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_amex_9001",
        "customer_id": "CUST-1003",
        "home_country": "GB",
        "home_currency": "GBP",
        "avg_amount": 200.0,
        "daily_limit": 1500.0,
        "risk_segment": "low",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_highrisk_7777",
        "customer_id": "CUST-1004",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": 30.0,
        "daily_limit": 300.0,
        "risk_segment": "high",
        "status": "active",
        "tx_count_1h": 0,
    },
]


def _to_decimal(value: Any) -> Any:
    if isinstance(value, float):
        return Decimal(str(round(value, 6)))
    if isinstance(value, dict):
        # DynamoDB rejects None; omit optional attributes that were not supplied.
        return {k: _to_decimal(v) for k, v in value.items() if v is not None}
    if isinstance(value, list):
        return [_to_decimal(v) for v in value]
    return value


def _from_decimal(value: Any) -> Any:
    if isinstance(value, Decimal):
        return float(value)
    if isinstance(value, dict):
        return {k: _from_decimal(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_from_decimal(v) for v in value]
    return value


class OfflineStore:
    """Thread-safe in-memory store used when FRAUD_OFFLINE=1."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.reset()

    def reset(self) -> None:
        with self._lock:
            self.customers = {c["card_token"]: copy.deepcopy(c) for c in SEED_CUSTOMERS}
            self.transactions: list[dict[str, Any]] = []
            self.alerts: list[dict[str, Any]] = []

    def touch_velocity(self, card_token: str) -> dict[str, Any] | None:
        with self._lock:
            profile = self.customers.get(card_token)
            if profile is None:
                return None
            profile["tx_count_1h"] = int(profile.get("tx_count_1h", 0)) + 1
            profile["last_txn_ts"] = datetime.now(timezone.utc).isoformat()
            return copy.deepcopy(profile)

    def save_transaction(self, record: dict[str, Any]) -> None:
        with self._lock:
            self.transactions.append(copy.deepcopy(record))

    def list_transactions(self, limit: int = 20) -> list[dict[str, Any]]:
        with self._lock:
            ordered = sorted(
                self.transactions,
                key=lambda r: r.get("timestamp", ""),
                reverse=True,
            )
            return copy.deepcopy(ordered[:limit])

    def enqueue_alert(self, payload: dict[str, Any]) -> None:
        with self._lock:
            self.alerts.append(copy.deepcopy(payload))


class DynamoDBStore:
    """DynamoDB + SQS backed store used in AWS."""

    def __init__(self) -> None:
        import boto3  # imported lazily so offline mode has no AWS dependency

        region = os.environ.get("AWS_REGION", "us-east-1")
        self._dynamodb = boto3.resource("dynamodb", region_name=region)
        self._sqs = boto3.client("sqs", region_name=region)
        self.customers = self._dynamodb.Table(
            os.environ.get("CUSTOMERS_TABLE", "fraud-customers")
        )
        self.transactions = self._dynamodb.Table(
            os.environ.get("TRANSACTIONS_TABLE", "fraud-transactions")
        )
        self.alerts_table = self._dynamodb.Table(
            os.environ.get("ALERTS_TABLE", "fraud-alerts")
        )
        self.alert_queue_url = os.environ.get("ALERT_QUEUE_URL", "")

    def touch_velocity(self, card_token: str) -> dict[str, Any] | None:
        from botocore.exceptions import ClientError

        now = datetime.now(timezone.utc).isoformat()
        try:
            response = self.customers.update_item(
                Key={"card_token": card_token},
                UpdateExpression=(
                    "SET last_txn_ts = :ts, updated_at = :ts ADD tx_count_1h :one"
                ),
                ExpressionAttributeValues={":one": 1, ":ts": now},
                ConditionExpression="attribute_exists(card_token)",
                ReturnValues="ALL_NEW",
            )
        except ClientError as exc:
            if exc.response.get("Error", {}).get("Code") == "ConditionalCheckFailedException":
                return None
            raise
        return _from_decimal(response.get("Attributes"))

    def save_transaction(self, record: dict[str, Any]) -> None:
        self.transactions.put_item(Item=_to_decimal(record))

    def list_transactions(self, limit: int = 20) -> list[dict[str, Any]]:
        response = self.transactions.scan(Limit=min(max(limit * 2, 20), 100))
        items = [_from_decimal(item) for item in response.get("Items", [])]
        items.sort(key=lambda r: r.get("timestamp", ""), reverse=True)
        return items[:limit]

    def enqueue_alert(self, payload: dict[str, Any]) -> None:
        if not self.alert_queue_url:
            return
        import json

        self._sqs.send_message(
            QueueUrl=self.alert_queue_url,
            MessageBody=json.dumps(payload, default=str),
        )


_store: Any = None
_store_lock = threading.Lock()


def get_store() -> Any:
    global _store
    with _store_lock:
        if _store is None:
            if os.environ.get("FRAUD_OFFLINE", "0").lower() in {"1", "true", "yes"}:
                _store = OfflineStore()
            else:
                _store = DynamoDBStore()
        return _store


def reset_offline_store() -> OfflineStore:
    global _store
    with _store_lock:
        _store = OfflineStore()
    return _store
