from scoring import CHALLENGE_THRESHOLD, DECLINE_THRESHOLD, score_transaction

BASE_PROFILE = {
    "card_token": "tok_test",
    "customer_id": "CUST-T",
    "home_country": "US",
    "home_currency": "USD",
    "avg_amount": 45.0,
    "daily_limit": 500.0,
    "risk_segment": "low",
    "status": "active",
    "tx_count_1h": 0,
}

SAFE_TXN = {
    "amount": 24.99,
    "currency": "USD",
    "country": "US",
    "channel": "pos",
    "merchant_category": "grocery",
}


def test_safe_local_purchase_is_approved():
    result = score_transaction(SAFE_TXN, BASE_PROFILE)
    assert result.decision == "approve"
    assert result.risk_score < CHALLENGE_THRESHOLD
    assert "NO_ELEVATED_SIGNALS" in result.reasons


def test_high_value_foreign_online_purchase_is_declined():
    txn = {
        "amount": 2400.00,
        "currency": "USD",
        "country": "NG",
        "ip_country": "NG",
        "channel": "online",
        "merchant_category": "electronics",
    }
    result = score_transaction(txn, BASE_PROFILE)
    assert result.decision == "decline"
    assert result.risk_score >= DECLINE_THRESHOLD
    assert "HIGH_AMOUNT" in result.reasons
    assert "FOREIGN_COUNTRY" in result.reasons
    assert "CARD_NOT_PRESENT_HIGH_VALUE" in result.reasons


def test_medium_risk_profile_high_risk_mcc_is_challenged():
    profile = dict(BASE_PROFILE, avg_amount=120.0, daily_limit=800.0, risk_segment="medium")
    txn = {
        "amount": 500.0,
        "currency": "USD",
        "country": "US",
        "channel": "online",
        "merchant_category": "crypto",
    }
    result = score_transaction(txn, profile)
    assert result.decision == "challenge"
    assert CHALLENGE_THRESHOLD <= result.risk_score < DECLINE_THRESHOLD
    assert "HIGH_RISK_MCC" in result.reasons


def test_frozen_card_is_declined_immediately():
    profile = dict(BASE_PROFILE, status="frozen")
    result = score_transaction(SAFE_TXN, profile)
    assert result.decision == "decline"
    assert result.risk_score == 1.0
    assert result.reasons == ["CARD_FROZEN"]


def test_velocity_rule_adds_risk():
    profile = dict(BASE_PROFILE, tx_count_1h=5, avg_amount=100.0)
    txn = {
        "amount": 650.0,
        "currency": "USD",
        "country": "US",
        "channel": "online",
        "merchant_category": "electronics",
    }
    result = score_transaction(txn, profile)
    assert "HIGH_VELOCITY" in result.reasons
    assert result.decision == "decline"
