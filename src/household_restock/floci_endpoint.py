"""Floci 向けエンドポイントの安全ガード。本物の AWS へは繋がない。"""

from __future__ import annotations

from urllib.parse import urlparse

LOOPBACK_HOSTS = frozenset({"localhost", "127.0.0.1"})


class UnsafeFlociEndpointError(ValueError):
    """AWS_ENDPOINT_URL が loopback 以外を指している。"""


def require_loopback_endpoint(url: str) -> str:
    """http://localhost または http://127.0.0.1 だけを許す。

    戻り値は末尾スラッシュを除いた URL。それ以外は即座に拒否する。
    """
    raw = url.strip()
    if not raw:
        raise UnsafeFlociEndpointError("AWS_ENDPOINT_URL が空です")

    parsed = urlparse(raw)
    if parsed.scheme != "http":
        raise UnsafeFlociEndpointError(
            "AWS_ENDPOINT_URL は http://localhost または "
            f"http://127.0.0.1 だけを許可します: {raw}"
        )
    if parsed.username is not None or parsed.password is not None:
        raise UnsafeFlociEndpointError(
            f"AWS_ENDPOINT_URL にユーザー情報を含められません: {raw}"
        )
    host = parsed.hostname
    if host not in LOOPBACK_HOSTS:
        raise UnsafeFlociEndpointError(
            f"AWS_ENDPOINT_URL は localhost / 127.0.0.1 以外を拒否します: {raw}"
        )
    if parsed.path not in {"", "/"}:
        raise UnsafeFlociEndpointError(
            f"AWS_ENDPOINT_URL にパスを含められません: {raw}"
        )
    if parsed.query or parsed.fragment:
        raise UnsafeFlociEndpointError(
            f"AWS_ENDPOINT_URL に query / fragment を含められません: {raw}"
        )
    try:
        port = parsed.port
    except ValueError as exc:
        raise UnsafeFlociEndpointError(
            f"AWS_ENDPOINT_URL のポートが不正です: {raw}"
        ) from exc
    if port is None:
        return f"http://{host}"
    if port < 1 or port > 65535:
        raise UnsafeFlociEndpointError(f"AWS_ENDPOINT_URL のポートが不正です: {raw}")
    return f"http://{host}:{port}"
