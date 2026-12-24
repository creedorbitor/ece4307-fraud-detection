#!/usr/bin/env python3
"""Send safe + suspicious test transactions and verify the <50 ms target.

Usage:
  python3 simulate_transactions.py --url http://localhost:8000 --count 12
  python3 simulate_transactions.py --url https://api.example.com --count 100
"""
from __future__ import annotations

import argparse
import json
import statistics
import sys
import time
import urllib.error
import urllib.request

SAFE = {
    "card_token": "tok_visa_4242",
    "amount": 24.99,
    "currency": "USD",
    "country": "US",
    "channel": "pos",
    "merchant_category": "grocery",
    "merchant_id": "M-1001",
}
CHALLENGE = {
    "card_token": "tok_mc_5555",
    "amount": 500.00,
    "currency": "USD",
    "country": "US",
    "channel": "online",
    "merchant_category": "crypto",
    "merchant_id": "M-7001",
}
FRAUD = {
    "card_token": "tok_highrisk_7777",
    "amount": 1800.00,
    "currency": "USD",
    "country": "NG",
    "ip_country": "NG",
    "channel": "online",
    "merchant_category": "gift_cards",
    "merchant_id": "M-9001",
}

SCENARIOS = {"approve": SAFE, "challenge": CHALLENGE, "decline": FRAUD}


def post(url: str, payload: dict) -> tuple[dict, float]:
    data = json.dumps(payload).encode()
    request = urllib.request.Request(
        url.rstrip("/") + "/v1/transactions",
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    started = time.perf_counter()
    with urllib.request.urlopen(request, timeout=10) as response:
        body = json.loads(response.read().decode())
    return body, (time.perf_counter() - started) * 1000


def get_health(base: str) -> dict:
    with urllib.request.urlopen(base.rstrip("/") + "/health", timeout=10) as response:
        return json.loads(response.read().decode())


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:8000")
    parser.add_argument("--count", type=int, default=12)
    parser.add_argument("--p95-limit-ms", type=float, default=50.0)
    args = parser.parse_args()

    try:
        health = get_health(args.url)
    except (urllib.error.URLError, TimeoutError) as exc:
        print(f"FAIL health check: {exc}")
        return 1
    print(f"health: {health}")

    order = ["approve", "approve", "challenge", "decline"]
    latencies: list[float] = []
    counts = {"approve": 0, "challenge": 0, "decline": 0}
    failures = 0

    for index in range(args.count):
        name = order[index % len(order)]
        payload = dict(SCENARIOS[name])
        payload["transaction_id"] = f"sim_{int(time.time() * 1000)}_{index}"
        try:
            body, client_ms = post(args.url, payload)
        except (urllib.error.URLError, TimeoutError) as exc:
            print(f"[{index:02d}] {name:<9} ERROR {exc}")
            failures += 1
            continue
        decision = body.get("decision", "?")
        latency = float(body.get("latency_ms", 0))
        latencies.append(latency)
        if decision in counts:
            counts[decision] += 1
        print(
            f"[{index:02d}] scenario={name:<9} decision={decision:<9} "
            f"score={body.get('risk_score'):<5} server_ms={latency:<6} "
            f"client_ms={client_ms:<6.1f} reasons={','.join(body.get('reasons', []))}"
        )

    if not latencies:
        print("FAIL: no successful responses")
        return 1

    latencies.sort()
    p95_index = min(len(latencies) - 1, int(round(0.95 * (len(latencies) - 1))))
    p95 = latencies[p95_index]
    avg = statistics.mean(latencies)
    print("-" * 72)
    print(
        f"summary: count={len(latencies)} failures={failures} decisions={counts} "
        f"avg_server_ms={avg:.2f} p95_server_ms={p95:.2f}"
    )

    ok = failures == 0 and p95 <= args.p95_limit_ms
    print("RESULT:", "PASS" if ok else "FAIL", f"(p95 limit {args.p95_limit_ms} ms)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
