"""Gated dataset delete."""

from __future__ import annotations

import json
from typing import Any
from unittest.mock import AsyncMock, patch

import pytest

from truenas_mcp.tools.writes import truenas_delete_dataset_impl


@pytest.mark.asyncio
async def test_delete_dataset_requires_confirm() -> None:
    payload = json.loads(await truenas_delete_dataset_impl("main_data_storage/scratch", confirm=False))
    assert payload["ok"] is False
    assert "confirm must be true" in payload["error"]["message"]


@pytest.mark.asyncio
async def test_delete_dataset_refuses_pool_root() -> None:
    payload = json.loads(await truenas_delete_dataset_impl("main_data_storage", confirm=True))
    assert payload["ok"] is False
    assert "pool root" in payload["error"]["message"]


@pytest.mark.asyncio
async def test_delete_dataset_refuses_nfs_export() -> None:
    client = AsyncMock()

    async def fake_call(method: str, params: list[Any] | None = None) -> Any:
        if method == "pool.dataset.query":
            return [
                {
                    "id": "main_data_storage/pve",
                    "mountpoint": "/mnt/main_data_storage/pve",
                    "children": [],
                }
            ]
        if method == "sharing.nfs.query":
            return [{"id": 12, "path": "/mnt/main_data_storage/pve"}]
        raise AssertionError(method)

    client.call.side_effect = fake_call
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(await truenas_delete_dataset_impl("main_data_storage/pve", confirm=True))
    assert payload["ok"] is False


@pytest.mark.asyncio
async def test_delete_dataset_calls_middleware() -> None:
    client = AsyncMock()

    async def fake_call(method: str, params: list[Any] | None = None) -> Any:
        if method == "pool.dataset.query":
            return [
                {
                    "id": "main_data_storage/config-restore-drill",
                    "mountpoint": "/mnt/main_data_storage/config-restore-drill",
                    "children": [],
                }
            ]
        if method == "sharing.nfs.query":
            return [{"id": 5, "path": "/mnt/main_data_storage"}]
        if method == "pool.dataset.delete":
            assert params == ["main_data_storage/config-restore-drill", {"recursive": False}]
            return True
        raise AssertionError(method)

    client.call.side_effect = fake_call
    with patch("truenas_mcp.tools.writes.get_client", return_value=client):
        payload = json.loads(
            await truenas_delete_dataset_impl("main_data_storage/config-restore-drill", confirm=True)
        )
    assert payload["ok"] is True
    assert payload["data"]["dataset"] == "main_data_storage/config-restore-drill"
