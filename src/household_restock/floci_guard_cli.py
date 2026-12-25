"""AWS_ENDPOINT_URL が loopback かを検査する CLI。"""

from __future__ import annotations

import os
import sys

from household_restock.floci_endpoint import (
    UnsafeFlociEndpointError,
    require_loopback_endpoint,
)


def main() -> int:
    raw = os.environ.get("AWS_ENDPOINT_URL", "")
    try:
        endpoint = require_loopback_endpoint(raw)
    except UnsafeFlociEndpointError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"OK: AWS_ENDPOINT_URL は loopback です ({endpoint})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
