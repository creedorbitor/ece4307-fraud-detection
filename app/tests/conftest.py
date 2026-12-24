import os
import sys
from pathlib import Path

APP_DIR = Path(__file__).resolve().parents[1]
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

os.environ["FRAUD_OFFLINE"] = "1"

import pytest  # noqa: E402
from store import reset_offline_store  # noqa: E402


@pytest.fixture(autouse=True)
def _fresh_store():
    reset_offline_store()
    yield
