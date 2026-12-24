"""SCALE 25.10 disk and SMART fallbacks."""

from __future__ import annotations

import json
from typing import Any
from unittest.mock import AsyncMock, patch

import pytest

from truenas_mcp.client.errors import TnasApiError
from truenas_mcp.tools.monitoring import truenas_list_smart_results_impl
from truenas_mcp.tools.storage import truenas_list_disks_impl


@pytest.mark.asyncio
async def test_list_disks_passes_names_to_temperature_apis() -> None:
    client = AsyncMock()

    async def fake_call(method: str, params: list[Any] | None = None) -> Any:
        if method == "disk.query":
            return [{"name": "sda"}, {"name": "sdb"}]
        if method == "disk.temperature_alerts":
            assert params == [["sda", "sdb"]]
            return []
        if method == "disk.temperatures":
            assert params == [["sda", "sdb"]]
            return {"sda": 32, "sdb": 34}
        raise AssertionError(method)

    client.call.side_effect = fake_call
    with patch("truenas_mcp.tools.storage.get_client", return_value=client):
        payload = json.loads(await truenas_list_disks_impl())
    assert payload["ok"] is True
    assert payload["data"]["count"] == 2
    assert payload["data"]["temperatures"]["sda"] == 32


@pytest.mark.asyncio
async def test_list_smart_results_falls_back_when_smart_service_missing() -> None:
    client = AsyncMock()

    async def fake_call(method: str, params: list[Any] | None = None) -> Any:
        if method == "smart.test.results":
            raise TnasApiError(
                "TrueNAS API error for smart.test.results",
                method=method,
                details={"errname": "ENOMETHOD", "reason": "[ENOMETHOD] Service 'smart.test' not found"},
            )
        if method == "disk.query":
            return [{"name": "sdc", "model": "disk"}]
        if method == "disk.temperatures":
            assert params == [["sdc"]]
            return {"sdc": 31}
        if method == "alert.list":
            return [{"klass": "HasUpdate", "formatted": "A system update is available."}]
        raise AssertionError(method)

    client.call.side_effect = fake_call
    with patch("truenas_mcp.tools.monitoring.get_client", return_value=client):
        payload = json.loads(await truenas_list_smart_results_impl())
    assert payload["ok"] is True
    assert payload["data"]["source"] == "scale-25.10-dhm"
    assert payload["data"]["results"][0]["temperature"] == 31
    assert payload["data"]["alerts"] == []
