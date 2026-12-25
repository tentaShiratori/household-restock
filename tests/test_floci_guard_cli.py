"""Floci 安全ガード CLI / bash が loopback 以外を拒否する。"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
GUARD_SH = ROOT / "scripts" / "floci-guard.sh"


def _run_guard(url: str | None) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    if url is None:
        env.pop("AWS_ENDPOINT_URL", None)
    else:
        env["AWS_ENDPOINT_URL"] = url
    return subprocess.run(
        ["bash", str(GUARD_SH)],
        check=False,
        capture_output=True,
        text=True,
        env=env,
        cwd=ROOT,
    )


@pytest.mark.parametrize(
    "url",
    [
        "http://localhost:4566",
        "http://127.0.0.1:4566",
        "http://localhost",
        "http://127.0.0.1",
    ],
)
def test_bash_guard_accepts_loopback(url: str) -> None:
    result = _run_guard(url)
    assert result.returncode == 0
    assert "loopback" in result.stdout


@pytest.mark.parametrize(
    "url",
    [
        None,
        "",
        "https://localhost:4566",
        "http://example.com:4566",
        "http://dynamodb.ap-northeast-1.amazonaws.com",
        "http://0.0.0.0:4566",
        "http://192.168.1.10:4566",
        "http://floci:4566",
    ],
)
def test_bash_guard_rejects_non_loopback(url: str | None) -> None:
    result = _run_guard(url)
    assert result.returncode != 0
    combined = f"{result.stdout}\n{result.stderr}"
    assert "本物の AWS" in combined or "loopback" in combined or "未設定" in combined
