"""Gated write tools for TrueNAS MCP (v2)."""

from __future__ import annotations

import time
from datetime import UTC, datetime
from typing import Any

from truenas_mcp.client.errors import TnasApiError
from truenas_mcp.client.jobs import wait_for_job as poll_middleware_job
from truenas_mcp.context import get_client
from truenas_mcp.tools.helpers import normalize_list, parse_model, redact_sensitive, require_confirm
from truenas_mcp.tools.response import ok_response, write_tool_handler
from truenas_mcp.tools.schemas import (
    CreateDatasetInput,
    DeleteDatasetInput,
    DismissAlertInput,
    StartScrubInput,
    UpdateNfsShareInput,
)


@write_tool_handler("truenas_create_dataset", audit_fields=("pool", "name"))
async def truenas_create_dataset_impl(
    pool: str,
    name: str,
    *,
    confirm: bool,
    dataset_type: str = "FILESYSTEM",
    wait_for_job: bool = True,
    job_timeout_sec: float = 120.0,
) -> str:
    """Create a ZFS dataset under a pool (requires confirm=true)."""
    started = time.perf_counter()
    parsed = parse_model(CreateDatasetInput, pool=pool, name=name, confirm=confirm, dataset_type=dataset_type)
    require_confirm(parsed.confirm)
    dataset_name = f"{parsed.pool}/{parsed.name}" if "/" not in parsed.name else parsed.name
    client = get_client()
    result = await client.call(
        "pool.dataset.create",
        [{"name": dataset_name, "type": parsed.dataset_type}],
    )
    job_id = result if isinstance(result, int) else None
    job: dict[str, Any] | None = None
    if wait_for_job and job_id is not None:
        job = await poll_middleware_job(client, job_id, timeout_sec=job_timeout_sec)
    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response(
        "truenas_create_dataset",
        {"dataset": dataset_name, "job_id": job_id, "job": redact_sensitive(job)},
        duration_ms=duration_ms,
    )


def _dataset_mountpoint(dataset: dict[str, Any]) -> str:
    """Return a dataset mountpoint string when present."""
    mount = dataset.get("mountpoint")
    return mount if isinstance(mount, str) else ""


@write_tool_handler("truenas_delete_dataset", audit_fields=("dataset_id", "recursive"))
async def truenas_delete_dataset_impl(
    dataset_id: str,
    *,
    confirm: bool,
    recursive: bool = False,
    wait_for_job: bool = True,
    job_timeout_sec: float = 120.0,
) -> str:
    """Delete a ZFS dataset (requires confirm=true). Refuses pool roots and exported datasets."""
    started = time.perf_counter()
    parsed = parse_model(DeleteDatasetInput, dataset_id=dataset_id, confirm=confirm, recursive=recursive)
    require_confirm(parsed.confirm)
    target = parsed.dataset_id.strip().strip("/")
    if "/" not in target:
        raise ValueError("refusing to delete a pool root; pass pool/dataset")
    client = get_client()
    matches = [
        row
        for row in normalize_list(await client.call("pool.dataset.query"))
        if row.get("id") == target or row.get("name") == target
    ]
    if not matches:
        raise ValueError(f"dataset not found: {target}")
    dataset = matches[0]
    children = dataset.get("children") if isinstance(dataset.get("children"), list) else []
    if children and not parsed.recursive:
        raise ValueError("dataset has children; pass recursive=true to delete them")
    mountpoint = _dataset_mountpoint(dataset)
    shares = normalize_list(await client.call("sharing.nfs.query"))
    exported = [
        share.get("id")
        for share in shares
        if isinstance(share.get("path"), str) and share.get("path") == mountpoint
    ]
    if exported:
        raise ValueError("dataset is exported over NFS; disable or retarget the share first")
    result = await client.call("pool.dataset.delete", [target, {"recursive": parsed.recursive}])
    job_id = result if isinstance(result, int) and not isinstance(result, bool) else None
    job: dict[str, Any] | None = None
    if wait_for_job and job_id is not None:
        job = await poll_middleware_job(client, job_id, timeout_sec=job_timeout_sec)
    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response(
        "truenas_delete_dataset",
        {"dataset": target, "recursive": parsed.recursive, "job_id": job_id, "job": redact_sensitive(job)},
        duration_ms=duration_ms,
    )


@write_tool_handler("truenas_update_nfs_share", audit_fields=("share_id",))
async def truenas_update_nfs_share_impl(
    share_id: int,
    *,
    confirm: bool,
    enabled: bool | None = None,
    comment: str | None = None,
    wait_for_job: bool = True,
    job_timeout_sec: float = 120.0,
) -> str:
    """Update an NFS share by id (requires confirm=true)."""
    started = time.perf_counter()
    parsed = parse_model(
        UpdateNfsShareInput,
        share_id=share_id,
        confirm=confirm,
        enabled=enabled,
        comment=comment,
    )
    require_confirm(parsed.confirm)
    update_data: dict[str, Any] = {"id": parsed.share_id}
    if parsed.enabled is not None:
        update_data["enabled"] = parsed.enabled
    if parsed.comment is not None:
        update_data["comment"] = parsed.comment
    client = get_client()
    result = await client.call("sharing.nfs.update", [update_data])
    job_id = result if isinstance(result, int) else None
    job: dict[str, Any] | None = None
    if wait_for_job and job_id is not None:
        job = await poll_middleware_job(client, job_id, timeout_sec=job_timeout_sec)
    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response(
        "truenas_update_nfs_share",
        {"share_id": parsed.share_id, "job_id": job_id, "job": redact_sensitive(job)},
        duration_ms=duration_ms,
    )


@write_tool_handler("truenas_dismiss_alert", audit_fields=("alert_id",))
async def truenas_dismiss_alert_impl(alert_id: str, *, confirm: bool) -> str:
    """Dismiss an active alert (requires confirm=true)."""
    started = time.perf_counter()
    parsed = parse_model(DismissAlertInput, alert_id=alert_id, confirm=confirm)
    require_confirm(parsed.confirm)
    await get_client().call("alert.dismiss", [parsed.alert_id])
    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response(
        "truenas_dismiss_alert",
        {"alert_id": parsed.alert_id, "dismissed": True},
        duration_ms=duration_ms,
    )


def _pool_by_name(pools: list[dict[str, Any]], name: str) -> dict[str, Any] | None:
    """Return the pool.query row whose name matches *name*."""
    for pool in pools:
        if pool.get("name") == name:
            return pool
    return None


def _scan_state(pool: dict[str, Any]) -> tuple[str, str]:
    """Return uppercase (function, state) from a pool scan object."""
    scan = pool.get("scan")
    if not isinstance(scan, dict):
        return "", ""
    return str(scan.get("function") or "").upper(), str(scan.get("state") or "").upper()


def _scan_started_recently(pool: dict[str, Any], *, max_age_sec: float = 600.0) -> bool:
    """True when the pool scan start timestamp is within *max_age_sec* of now."""
    scan = pool.get("scan")
    if not isinstance(scan, dict):
        return False
    start = scan.get("start_time")
    raw = start.get("$date") if isinstance(start, dict) else start
    if not isinstance(raw, (int, float)):
        return False
    start_sec = float(raw) / 1000.0 if raw > 10_000_000_000 else float(raw)
    age = datetime.now(UTC).timestamp() - start_sec
    return 0.0 <= age <= max_age_sec


@write_tool_handler("truenas_start_scrub", audit_fields=("pool",))
async def truenas_start_scrub_impl(pool: str, *, confirm: bool) -> str:
    """Start a scrub on an ONLINE pool (requires confirm=true). Does not wait for completion."""
    started = time.perf_counter()
    parsed = parse_model(StartScrubInput, pool=pool, confirm=confirm)
    require_confirm(parsed.confirm)
    client = get_client()
    current = _pool_by_name(normalize_list(await client.call("pool.query")), parsed.pool)
    if current is None:
        raise ValueError(f"Pool not found: {parsed.pool}")
    status = str(current.get("status") or "")
    if status != "ONLINE":
        raise ValueError(f"Pool {parsed.pool} is {status}; scrub requires ONLINE")
    function, state = _scan_state(current)
    if state == "SCANNING":
        raise ValueError(f"Pool {parsed.pool} already has a {function or 'scan'} in progress")

    warnings: list[str] = []
    job_id: int | None = None
    submitted = False
    try:
        result = await client.call("pool.scrub.scrub", [parsed.pool, "START"])
        submitted = True
        job_id = result if isinstance(result, int) else None
    except TnasApiError as exc:
        # A blocking job wait can hit the WebSocket timeout, which the client maps to CONNECTION_ERROR.
        if exc.code not in {"TIMEOUT", "CONNECTION_ERROR"}:
            raise
        warnings.append("pool.scrub.scrub timed out waiting for the job result; confirming the pool scan started")

    after = _pool_by_name(normalize_list(await client.call("pool.query")), parsed.pool)
    if after is None:
        raise ValueError(f"Pool {parsed.pool} disappeared after scrub start")
    after_function, after_state = _scan_state(after)
    started_now = after_state == "SCANNING" or (
        after_state == "FINISHED" and after_function == "SCRUB" and _scan_started_recently(after)
    )
    if not started_now and not submitted and job_id is None:
        raise ValueError(f"Scrub start for {parsed.pool} was not confirmed; scan state is {after_state or 'unknown'}")
    if not started_now:
        warnings.append("Scrub job submitted; scan is not SCANNING yet. Re-check with truenas_list_pools")
    elif after_state == "FINISHED":
        warnings.append("Pool scan reports FINISHED immediately; verify with truenas_list_pools")

    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response(
        "truenas_start_scrub",
        {
            "pool": parsed.pool,
            "action": "START",
            "job_id": job_id,
            "scan": redact_sensitive(after.get("scan")),
        },
        duration_ms=duration_ms,
        warnings=warnings,
    )
