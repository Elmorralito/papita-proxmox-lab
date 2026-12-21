"""Unit tests for gated pool scrub start."""

from __future__ import annotations

import json
from typing import Any
from unittest.mock import AsyncMock, patch

import pytest
from pydantic import ValidationError

from truenas_mcp.client.errors import TnasApiError
from truenas_mcp.tools.writes import truenas_start_scrub_impl

POOL = "main_data_storage"


def _pool(*, status: str = "ONLINE", scan_state: str = "FINISHED", scan_start_ms: int = 1) -> dict[str, Any]:
    return {
        "name": POOL,
        "status": status,
        "scan": {
            "function": "SCRUB",
            "state": scan_state,
            "start_time": {"$date": scan_start_ms},
            "errors": 0,
        },
    }


def _fake_client(
    *,
    before: dict[str, Any] | None = None,
    after: dict[str, Any] | None = None,
    start_result: Any = 42,
) -> AsyncMock:
    calls: list[tuple[str, Any]] = []
    queries = 0

    async def fake_call(method: str, params: list[Any] | None = None) -> Any:
        nonlocal queries
        calls.append((method, params))
        if method == "pool.query":
            queries += 1
            row = before if queries == 1 else (after if after is not None else before)
            return [row or _pool()]
        if method == "pool.scrub.scrub":
            if isinstance(start_result, Exception):
                raise start_result
            return start_result
        raise AssertionError(method)

    client = AsyncMock()
    client.call.side_effect = fake_call
    client.calls = calls
    return client


@pytest.mark.asyncio
async def test_start_scrub_requires_confirm() -> None:
    client = _fake_client()
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=False))
    assert payload["ok"] is False
    assert client.calls == []


@pytest.mark.asyncio
async def test_start_scrub_rejects_unknown_pool() -> None:
    client = _fake_client(before={"name": "core-components", "status": "ONLINE", "scan": {}})
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is False
    assert "not found" in payload["error"]["message"]
    assert all(method != "pool.scrub.scrub" for method, _ in client.calls)


@pytest.mark.asyncio
async def test_start_scrub_rejects_offline_pool() -> None:
    client = _fake_client(before=_pool(status="DEGRADED"))
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is False
    assert "DEGRADED" in payload["error"]["message"]


@pytest.mark.asyncio
async def test_start_scrub_rejects_in_progress_scan() -> None:
    client = _fake_client(before=_pool(scan_state="SCANNING"))
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is False
    assert "in progress" in payload["error"]["message"]


@pytest.mark.asyncio
async def test_start_scrub_submits_start_only() -> None:
    client = _fake_client(after=_pool(scan_state="SCANNING"))
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is True
    assert payload["data"]["job_id"] == 42
    assert payload["data"]["action"] == "START"
    assert ("pool.scrub.scrub", [POOL, "START"]) in client.calls
    assert all(params != [POOL, "STOP"] for method, params in client.calls if method == "pool.scrub.scrub")


@pytest.mark.asyncio
async def test_start_scrub_timeout_confirms_scanning() -> None:
    timeout = TnasApiError("Timed out", code="TIMEOUT", method="pool.scrub.scrub")
    client = _fake_client(after=_pool(scan_state="SCANNING"), start_result=timeout)
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is True
    assert any("timed out" in warning for warning in payload["warnings"])


@pytest.mark.asyncio
async def test_start_scrub_connection_error_confirms_scanning() -> None:
    dropped = TnasApiError("WebSocket call failed", code="CONNECTION_ERROR", method="pool.scrub.scrub")
    client = _fake_client(after=_pool(scan_state="SCANNING"), start_result=dropped)
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is True
    assert any("timed out" in warning for warning in payload["warnings"])


@pytest.mark.asyncio
async def test_start_scrub_timeout_without_scan_fails() -> None:
    timeout = TnasApiError("Timed out", code="TIMEOUT", method="pool.scrub.scrub")
    stale = _pool(scan_state="FINISHED", scan_start_ms=1)
    client = _fake_client(before=stale, after=stale, start_result=timeout)
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is False


@pytest.mark.asyncio
async def test_start_scrub_success_without_job_id_warns_if_scan_lags() -> None:
    client = _fake_client(start_result=None)
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_start_scrub_impl(POOL, confirm=True))
    assert payload["ok"] is True
    assert payload["data"]["job_id"] is None
    assert any("not SCANNING yet" in warning for warning in payload["warnings"])


def test_start_scrub_rejects_path_like_pool_name() -> None:
    from truenas_mcp.tools.schemas import StartScrubInput

    with pytest.raises(ValidationError):
        StartScrubInput(pool="../tank", confirm=True)
