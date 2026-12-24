"""Fraud scoring API (mock server for Case Study #2).

Endpoints
---------
GET  /health              -> liveness probe used by ALB / CI smoke tests
POST /v1/transactions     -> score a card authorization in < 50 ms
GET  /v1/decisions        -> recent decisions for the client dashboard
"""
from __future__ import annotations

import json
import os
import time
import uuid
from datetime import datetime, timezone
from typing import Any, Literal

from fastapi import FastAPI, Query, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from scoring import score_transaction
from store import get_store

SERVICE_NAME = "fraud-scoring-api"
SERVICE_VERSION = "1.0.0"


class TransactionIn(BaseModel):
    card_token: str = Field(min_length=3, max_length=64)
    amount: float = Field(gt=0, le=100000)
    currency: str = Field(default="USD", min_length=3, max_length=3)
    country: str = Field(default="US", min_length=2, max_length=2)
    ip_country: str | None = Field(default=None, min_length=2, max_length=2)
    channel: Literal["pos", "online", "atm", "contactless"] = "online"
    merchant_category: str = Field(default="retail", max_length=32)
    merchant_id: str = Field(default="M-001", max_length=32)
    transaction_id: str | None = Field(default=None, max_length=64)


class HealthOut(BaseModel):
    status: str
    service: str
    version: str


def _mask_token(token: str) -> str:
    if len(token) <= 4:
        return "****"
    return token[:4] + "..." + token[-4:]


def _log(event: dict[str, Any]) -> None:
    """Structured JSON log line -> picked up by CloudWatch Logs."""
    print(json.dumps({"ts": datetime.now(timezone.utc).isoformat(), **event}))


def create_app() -> FastAPI:
    app = FastAPI(
        title="FraudShield Scoring API",
        version=SERVICE_VERSION,
        description="Real-time credit-card fraud scoring engine (ECE4307 Case Study #2).",
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],  # prototype; production restricts to the frontend origin
        allow_methods=["*"],
        allow_headers=["*"],
    )

    @app.middleware("http")
    async def add_timing_header(request: Request, call_next):
        started = time.perf_counter()
        response = await call_next(request)
        elapsed_ms = round((time.perf_counter() - started) * 1000, 2)
        response.headers["X-Process-Time-Ms"] = str(elapsed_ms)
        response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    @app.get("/", include_in_schema=False)
    def root() -> dict[str, Any]:
        return {
            "service": SERVICE_NAME,
            "version": SERVICE_VERSION,
            "docs": "/docs",
            "health": "/health",
        }

    @app.get("/health", response_model=HealthOut)
    def health() -> HealthOut:
        return HealthOut(status="ok", service=SERVICE_NAME, version=SERVICE_VERSION)

    @app.post("/v1/transactions")
    def create_transaction(txn: TransactionIn) -> JSONResponse:
        started = time.perf_counter()
        store = get_store()
        transaction_id = txn.transaction_id or f"txn_{uuid.uuid4().hex[:12]}"
        timestamp = datetime.now(timezone.utc).isoformat()

        profile = store.touch_velocity(txn.card_token)

        if profile is None:
            risk_score = 0.9
            decision = "decline"
            reasons = ["UNKNOWN_CARD_TOKEN"]
            customer_id = "UNKNOWN"
        else:
            result = score_transaction(txn.model_dump(), profile)
            risk_score = result.risk_score
            decision = result.decision
            reasons = result.reasons
            customer_id = str(profile.get("customer_id", "UNKNOWN"))

        record: dict[str, Any] = {
            "transaction_id": transaction_id,
            "timestamp": timestamp,
            "card_token": txn.card_token,
            "customer_id": customer_id,
            "amount": txn.amount,
            "currency": txn.currency.upper(),
            "country": txn.country.upper(),
            "ip_country": (txn.ip_country or "").upper() or None,
            "channel": txn.channel,
            "merchant_id": txn.merchant_id,
            "merchant_category": txn.merchant_category.lower(),
            "risk_score": risk_score,
            "decision": decision,
            "reasons": reasons,
        }

        alert_enqueued = False
        if decision == "decline":
            try:
                store.enqueue_alert(
                    {
                        "alert_id": f"alert_{transaction_id}",
                        "transaction_id": transaction_id,
                        "timestamp": timestamp,
                        "card_token": txn.card_token,
                        "customer_id": customer_id,
                        "amount": txn.amount,
                        "currency": txn.currency.upper(),
                        "country": txn.country.upper(),
                        "risk_score": risk_score,
                        "reasons": reasons,
                        "action": "SMS_ALERT_AND_FREEZE_CARD",
                    }
                )
                alert_enqueued = True
            except Exception as exc:  # alerting must never break the decision path
                _log({"event": "alert_enqueue_failed", "error": str(exc)})

        latency_ms = round((time.perf_counter() - started) * 1000, 2)
        record["latency_ms"] = latency_ms
        record["alert_enqueued"] = alert_enqueued

        try:
            store.save_transaction(record)
        except Exception as exc:
            # Fail-open for the ledger write is NOT acceptable in production;
            # here we surface a 503 so the caller can retry (idempotent by txn id).
            _log({"event": "persist_failed", "transaction_id": transaction_id, "error": str(exc)})
            return JSONResponse(status_code=503, content={"detail": "ledger_unavailable"})

        _log(
            {
                "event": "decision",
                "transaction_id": transaction_id,
                "decision": decision,
                "risk_score": risk_score,
                "reasons": reasons,
                "latency_ms": latency_ms,
                "amount": txn.amount,
                "currency": txn.currency.upper(),
                "country": txn.country.upper(),
                "merchant_category": txn.merchant_category.lower(),
                "alert_enqueued": alert_enqueued,
                "metric_name": "FraudEngineLatencyMs",
                "metric_value": latency_ms,
            }
        )

        payload = {
            "transaction_id": transaction_id,
            "timestamp": timestamp,
            "decision": decision,
            "risk_score": risk_score,
            "reasons": reasons,
            "latency_ms": latency_ms,
            "card_token_masked": _mask_token(txn.card_token),
            "alert_enqueued": alert_enqueued,
            "thresholds": {"challenge": 0.45, "decline": 0.70},
        }
        return JSONResponse(status_code=200, content=payload)

    @app.get("/v1/decisions")
    def list_decisions(limit: int = Query(default=20, ge=1, le=100)) -> dict[str, Any]:
        store = get_store()
        items = store.list_transactions(limit=limit)
        decisions = [
            {
                "transaction_id": item.get("transaction_id"),
                "timestamp": item.get("timestamp"),
                "decision": item.get("decision"),
                "risk_score": item.get("risk_score"),
                "reasons": item.get("reasons", []),
                "amount": item.get("amount"),
                "currency": item.get("currency"),
                "country": item.get("country"),
                "channel": item.get("channel"),
                "merchant_category": item.get("merchant_category"),
                "latency_ms": item.get("latency_ms"),
                "card_token_masked": _mask_token(str(item.get("card_token", ""))),
            }
            for item in items
        ]
        return {"count": len(decisions), "decisions": decisions}

    return app


app = create_app()

if __name__ == "__main__":  # pragma: no cover
    import uvicorn

    uvicorn.run(
        app,
        host="0.0.0.0",
        port=int(os.environ.get("PORT", "8000")),
    )
