"""Floci 安全ガード: loopback 以外のエンドポイントを拒否する。"""

from __future__ import annotations

import pytest

from household_restock.floci_endpoint import (
    UnsafeFlociEndpointError,
    require_loopback_endpoint,
)


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("http://localhost:4566", "http://localhost:4566"),
        ("http://127.0.0.1:4566", "http://127.0.0.1:4566"),
        ("http://localhost:4566/", "http://localhost:4566"),
        ("  http://127.0.0.1:4566  ", "http://127.0.0.1:4566"),
        ("http://localhost", "http://localhost"),
        ("http://127.0.0.1", "http://127.0.0.1"),
    ],
)
def test_loopback_endpoints_are_accepted(raw: str, expected: str) -> None:
    assert require_loopback_endpoint(raw) == expected


@pytest.mark.parametrize(
    "raw",
    [
        "",
        "   ",
        "https://localhost:4566",
        "https://127.0.0.1:4566",
        "http://example.com:4566",
        "http://amazonaws.com:4566",
        "http://dynamodb.ap-northeast-1.amazonaws.com",
        "http://0.0.0.0:4566",
        "http://192.168.0.1:4566",
        "http://[::1]:4566",
        "http://localhost.localstack.cloud:4566",
        "http://localhost:4566/evil",
        "http://user:pass@localhost:4566",
        "http://localhost:4566?x=1",
        "http://localhost:99999",
        "ftp://localhost:4566",
        "localhost:4566",
    ],
)
def test_non_loopback_endpoints_are_rejected(raw: str) -> None:
    with pytest.raises(UnsafeFlociEndpointError):
        require_loopback_endpoint(raw)
