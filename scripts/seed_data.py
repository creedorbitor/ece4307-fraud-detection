#!/usr/bin/env python3
"""Seed the DynamoDB fraud-customers table with demo card profiles."""
from __future__ import annotations

import os
from decimal import Decimal
from typing import Any

import boto3

CUSTOMERS: list[dict[str, Any]] = [
    {
        "card_token": "tok_visa_4242",
        "customer_id": "CUST-1001",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": Decimal("45.0"),
        "daily_limit": Decimal("500.0"),
        "risk_segment": "low",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_mc_5555",
        "customer_id": "CUST-1002",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": Decimal("120.0"),
        "daily_limit": Decimal("800.0"),
        "risk_segment": "medium",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_amex_9001",
        "customer_id": "CUST-1003",
        "home_country": "GB",
        "home_currency": "GBP",
        "avg_amount": Decimal("200.0"),
        "daily_limit": Decimal("1500.0"),
        "risk_segment": "low",
        "status": "active",
        "tx_count_1h": 0,
    },
    {
        "card_token": "tok_highrisk_7777",
        "customer_id": "CUST-1004",
        "home_country": "US",
        "home_currency": "USD",
        "avg_amount": Decimal("30.0"),
        "daily_limit": Decimal("300.0"),
        "risk_segment": "high",
        "status": "active",
        "tx_count_1h": 0,
    },
]


def main() -> None:
    region = os.environ.get("AWS_REGION", "us-east-1")
    table_name = os.environ.get("CUSTOMERS_TABLE", "fraud-customers")
    table = boto3.resource("dynamodb", region_name=region).Table(table_name)
    with table.batch_writer() as batch:
        for customer in CUSTOMERS:
            batch.put_item(Item=customer)
    print(f"Seeded {len(CUSTOMERS)} customers into {table_name} ({region}):")
    for customer in CUSTOMERS:
        print(
            f"  {customer['card_token']:<22} {customer['customer_id']}  "
            f"{customer['home_country']}  avg={customer['avg_amount']}  limit={customer['daily_limit']}  "
            f"segment={customer['risk_segment']}"
        )


if __name__ == "__main__":
    main()
