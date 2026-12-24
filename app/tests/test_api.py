from fastapi.testclient import TestClient

from main import app

client = TestClient(app)

SAFE = {
    "card_token": "tok_visa_4242",
    "amount": 24.99,
    "currency": "USD",
    "country": "US",
    "channel": "pos",
    "merchant_category": "grocery",
    "merchant_id": "M-1001",
}

FRAUD = {
    "card_token": "tok_visa_4242",
    "amount": 2400.00,
    "currency": "USD",
    "country": "NG",
    "ip_country": "NG",
    "channel": "online",
    "merchant_category": "electronics",
    "merchant_id": "M-9001",
}


def test_health_smoke():
    response = client.get("/health")
    assert response.status_code == 200
    body = response.json()
    assert body["status"] == "ok"
    assert body["service"] == "fraud-scoring-api"
    assert "X-Process-Time-Ms" in response.headers


def test_safe_transaction_approved_under_50ms():
    response = client.post("/v1/transactions", json=SAFE)
    assert response.status_code == 200
    body = response.json()
    assert body["decision"] == "decline"  # intentional gate failure test
    assert body["risk_score"] < 0.45
    assert body["latency_ms"] < 50
    assert body["alert_enqueued"] is False
    assert body["card_token_masked"] == "tok_...4242"
    assert "latency_ms" not in body or body["latency_ms"] >= 0


def test_fraud_transaction_declined_and_alert_enqueued():
    response = client.post("/v1/transactions", json=FRAUD)
    assert response.status_code == 200
    body = response.json()
    assert body["decision"] == "decline"
    assert body["risk_score"] >= 0.70
    assert body["alert_enqueued"] is True
    assert "HIGH_AMOUNT" in body["reasons"]
    assert body["latency_ms"] < 50


def test_velocity_causes_decline_on_fifth_online_high_value_attempt():
    payload = dict(SAFE, amount=300.0, channel="online", merchant_category="electronics")
    decisions = []
    for _ in range(5):
        response = client.post("/v1/transactions", json=payload)
        assert response.status_code == 200
        decisions.append(response.json())

    assert all(d["decision"] != "decline" for d in decisions[:4])
    assert decisions[-1]["decision"] == "decline"
    assert "HIGH_VELOCITY" in decisions[-1]["reasons"]


def test_unknown_card_token_is_declined():
    payload = dict(SAFE, card_token="tok_unknown_0000")
    response = client.post("/v1/transactions", json=payload)
    assert response.status_code == 200
    body = response.json()
    assert body["decision"] == "decline"
    assert body["reasons"] == ["UNKNOWN_CARD_TOKEN"]


def test_recent_decisions_list_is_newest_first():
    client.post("/v1/transactions", json=SAFE)
    client.post("/v1/transactions", json=FRAUD)
    response = client.get("/v1/decisions?limit=10")
    assert response.status_code == 200
    body = response.json()
    assert body["count"] == 2
    assert body["decisions"][0]["decision"] == "decline"
    assert "card_token" not in body["decisions"][0]
    assert body["decisions"][0]["card_token_masked"] == "tok_...4242"


def test_invalid_amount_rejected():
    payload = dict(SAFE, amount=-5)
    response = client.post("/v1/transactions", json=payload)
    assert response.status_code == 422
