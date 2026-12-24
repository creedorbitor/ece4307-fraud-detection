"""Deterministic, explainable risk-scoring engine (mock ML service).

The production design replaces/augments these rules with a gradient-boosted
ONNX model served from the same stateless inference container.  The interface
(transaction + customer profile -> score, decision, reasons) stays identical,
so the API, tests and CI/CD pipeline do not change.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

HIGH_RISK_CATEGORIES = {
    "crypto",
    "gambling",
    "wire_transfer",
    "gift_cards",
    "money_order",
}

CHALLENGE_THRESHOLD = 0.45
DECLINE_THRESHOLD = 0.70


@dataclass
class Decision:
    risk_score: float
    decision: str
    reasons: list[str] = field(default_factory=list)

    def as_dict(self) -> dict[str, Any]:
        return {
            "risk_score": self.risk_score,
            "decision": self.decision,
            "reasons": self.reasons,
        }


def score_transaction(txn: dict[str, Any], profile: dict[str, Any]) -> Decision:
    """Return a risk score in [0, 1], a decision and human-readable reasons."""
    if str(profile.get("status", "active")).lower() == "frozen":
        return Decision(1.0, "decline", ["CARD_FROZEN"])

    score = 0.05
    reasons: list[str] = []

    amount = float(txn.get("amount") or 0.0)
    avg = max(float(profile.get("avg_amount") or 50.0), 1.0)
    daily_limit = float(profile.get("daily_limit") or avg * 10)

    if amount > daily_limit or amount > avg * 5:
        score += 0.30
        reasons.append("HIGH_AMOUNT")
    elif amount > avg * 3:
        score += 0.18
        reasons.append("AMOUNT_ABOVE_PROFILE")
    elif amount > avg * 2:
        score += 0.08
        reasons.append("ELEVATED_AMOUNT")

    home_country = str(profile.get("home_country") or "US").upper()
    country = str(txn.get("country") or home_country).upper()
    if country != home_country:
        score += 0.22
        reasons.append("FOREIGN_COUNTRY")

    ip_country = txn.get("ip_country")
    if ip_country and str(ip_country).upper() != home_country:
        score += 0.12
        reasons.append("IP_COUNTRY_MISMATCH")

    if str(txn.get("channel") or "").lower() == "online" and amount > avg * 3:
        score += 0.15
        reasons.append("CARD_NOT_PRESENT_HIGH_VALUE")

    tx_count = int(profile.get("tx_count_1h") or 0)
    if tx_count >= 5:
        score += 0.25
        reasons.append("HIGH_VELOCITY")
    elif tx_count >= 3:
        score += 0.12
        reasons.append("ELEVATED_VELOCITY")

    category = str(txn.get("merchant_category") or "").lower()
    if category in HIGH_RISK_CATEGORIES:
        score += 0.20
        reasons.append("HIGH_RISK_MCC")

    segment = str(profile.get("risk_segment") or "low").lower()
    if segment == "high":
        score += 0.15
        reasons.append("HIGH_RISK_SEGMENT")
    elif segment == "medium":
        score += 0.05

    home_currency = str(profile.get("home_currency") or "USD").upper()
    currency = str(txn.get("currency") or home_currency).upper()
    if currency != home_currency:
        score += 0.08
        reasons.append("CURRENCY_MISMATCH")

    score = round(min(max(score, 0.0), 1.0), 3)
    if score >= DECLINE_THRESHOLD:
        decision = "decline"
    elif score >= CHALLENGE_THRESHOLD:
        decision = "challenge"
    else:
        decision = "approve"

    if not reasons:
        reasons = ["NO_ELEVATED_SIGNALS"]

    return Decision(score, decision, reasons)
