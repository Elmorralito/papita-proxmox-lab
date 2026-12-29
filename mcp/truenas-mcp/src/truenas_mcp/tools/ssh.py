"""Supervised TrueNAS SSH tools."""

from __future__ import annotations

import time
from typing import Any

from truenas_mcp.context import get_settings
from truenas_mcp.ssh.policy import SshPolicyError, evaluate_command
from truenas_mcp.ssh.transport import SshTransportError, run_ssh, ssh_configured
from truenas_mcp.tools.helpers import parse_model, require_confirm
from truenas_mcp.tools.response import ok_response, tool_handler, write_tool_handler
from truenas_mcp.tools.schemas import SshCommandInput, SshExecInput

DIGEST_TTL_SEC = 300.0
_ISSUED_DIGESTS: dict[str, float] = {}


def _prune_digests(now: float | None = None) -> None:
    cutoff = time.monotonic() if now is None else now
    expired = [digest for digest, expires_at in _ISSUED_DIGESTS.items() if expires_at <= cutoff]
    for digest in expired:
        _ISSUED_DIGESTS.pop(digest, None)


def _issue_digest(digest: str) -> None:
    _prune_digests()
    _ISSUED_DIGESTS[digest] = time.monotonic() + DIGEST_TTL_SEC


def _consume_digest(digest: str) -> None:
    _prune_digests()
    if digest not in _ISSUED_DIGESTS:
        raise ValueError("plan_digest was not issued by truenas_ssh_plan in this process")
    _ISSUED_DIGESTS.pop(digest, None)


def _plan_payload(command: str) -> dict[str, Any]:
    plan = evaluate_command(command)
    settings = get_settings()
    if plan.risk == "destructive":
        next_steps = [
            "Destructive commands are blocked in truenas_ssh_exec.",
            "Use a dedicated guarded MCP tool (e.g. truenas_shutdown) or run manually over SSH.",
        ]
    else:
        _issue_digest(plan.digest)
        next_steps = [
            "Review risk and command.",
            "Call truenas_ssh_exec with the same command, plan_digest, reason, and confirm=true.",
            "plan_digest is single-use and expires after 5 minutes.",
            "Cursor hooks ask the human before exec unless TRUENAS_SSH_HITL=false.",
        ]
    return {
        "command": plan.command,
        "argv": list(plan.argv),
        "binary": plan.binary,
        "risk": plan.risk,
        "plan_digest": plan.digest,
        "reasons": list(plan.reasons),
        "ssh_ready": ssh_configured(settings),
        "hitl": settings.ssh_hitl,
        "ssh_user": settings.ssh_user,
        "next_steps": next_steps,
    }


@tool_handler("truenas_ssh_status")
async def truenas_ssh_status_impl() -> str:
    """Report whether supervised SSH is configured. Does not open a session."""
    started = time.perf_counter()
    settings = get_settings()
    duration_ms = int((time.perf_counter() - started) * 1000)
    warnings: list[str] = []
    if not settings.ssh_ready:
        warnings.append("Set TRUENAS_SSH_USER and TRUENAS_SSH_IDENTITY_FILE to enable SSH tools.")
    return ok_response(
        "truenas_ssh_status",
        {
            "ssh_ready": settings.ssh_ready,
            "ssh_user": settings.ssh_user,
            "ssh_port": settings.ssh_port,
            "hitl": settings.ssh_hitl,
            "strict_host_key": settings.ssh_strict_host_key,
            "identity_set": bool(settings.ssh_identity_file),
        },
        duration_ms=duration_ms,
        warnings=warnings,
    )


@tool_handler("truenas_ssh_plan")
async def truenas_ssh_plan_impl(command: str) -> str:
    """Classify an SSH command and return a digest. Does not execute."""
    started = time.perf_counter()
    parsed = parse_model(SshCommandInput, command=command)
    try:
        payload = _plan_payload(parsed.command)
    except SshPolicyError as exc:
        raise ValueError(str(exc)) from exc
    duration_ms = int((time.perf_counter() - started) * 1000)
    warnings = [] if payload["ssh_ready"] else ["SSH is not configured; exec will fail until it is."]
    return ok_response("truenas_ssh_plan", payload, duration_ms=duration_ms, warnings=warnings)


@write_tool_handler("truenas_ssh_exec", audit_fields=("command", "reason", "plan_digest", "plan_only"))
async def truenas_ssh_exec_impl(
    command: str,
    *,
    confirm: bool = False,
    reason: str = "",
    plan_digest: str = "",
    plan_only: bool = False,
) -> str:
    """Execute an allowlisted SSH command after plan, confirm, and digest checks."""
    started = time.perf_counter()
    parsed = parse_model(
        SshExecInput,
        command=command,
        confirm=confirm,
        reason=reason,
        plan_digest=plan_digest,
        plan_only=plan_only,
    )
    try:
        plan = evaluate_command(parsed.command)
    except SshPolicyError as exc:
        raise ValueError(str(exc)) from exc

    if parsed.plan_only:
        duration_ms = int((time.perf_counter() - started) * 1000)
        return ok_response(
            "truenas_ssh_exec",
            {**_plan_payload(parsed.command), "executed": False, "plan_only": True},
            duration_ms=duration_ms,
        )

    if plan.risk == "destructive":
        raise ValueError(
            "destructive commands are blocked in truenas_ssh_exec; use a dedicated guarded tool "
            "(e.g. truenas_shutdown) or run manually over SSH."
        )

    require_confirm(parsed.confirm)
    if len(parsed.reason.strip()) < 3:
        raise ValueError("reason must be at least 3 characters")
    if parsed.plan_digest != plan.digest:
        raise ValueError("plan_digest does not match this command; re-run truenas_ssh_plan")
    _consume_digest(parsed.plan_digest)

    settings = get_settings()

    try:
        result = await run_ssh(settings, plan)
    except SshTransportError as exc:
        raise ValueError(str(exc)) from exc

    duration_ms = int((time.perf_counter() - started) * 1000)
    warnings: list[str] = []
    if result.truncated:
        warnings.append("SSH output was truncated.")
    if result.exit_code != 0:
        warnings.append(f"Remote command exited {result.exit_code}.")
    return ok_response(
        "truenas_ssh_exec",
        {
            "executed": True,
            "command": plan.command,
            "risk": plan.risk,
            "plan_digest": plan.digest,
            "reason": parsed.reason.strip(),
            "ssh_user": settings.ssh_user,
            "exit_code": result.exit_code,
            "stdout": result.stdout,
            "stderr": result.stderr,
        },
        duration_ms=duration_ms,
        warnings=warnings,
    )
