#!/usr/bin/env python3
# pylint: disable=invalid-name
"""Gate TrueNAS SSH: MCP exec stays supervised; raw shell SSH to the NAS is denied."""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "mcp" / "truenas-mcp" / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

from truenas_mcp.ssh.policy import (  # noqa: E402  # pylint: disable=wrong-import-position
    SshPolicyError,
    evaluate_command,
)

SSH_EXEC = "truenas_ssh_exec"
SSH_PLAN = "truenas_ssh_plan"
SSH_STATUS = "truenas_ssh_status"
HITL_FALSE = {"0", "false", "no", "off"}
SHELL_REMOTE_BINS = frozenset({"ssh", "scp", "sftp"})
NAS_HINTS = ("truenas", "truenas-ha")
PVE_NFS_MARK = "truenas-nfs-"


def _emit(permission: str, user_message: str = "", agent_message: str = "") -> None:
    payload: dict[str, str] = {"permission": permission}
    if user_message:
        payload["user_message"] = user_message
    if agent_message:
        payload["agent_message"] = agent_message
    sys.stdout.write(json.dumps(payload))
    sys.stdout.write("\n")


def _hitl_enabled() -> bool:
    env = os.environ.get("TRUENAS_SSH_HITL", "").strip().lower()
    if env in HITL_FALSE:
        return False
    flag = Path.home() / ".config" / "truenas-mcp" / "hitl"
    if flag.is_file():
        return flag.read_text(encoding="utf-8").strip().lower() not in HITL_FALSE | {"disabled"}
    return True


def _tool_name(data: dict[str, Any]) -> str:
    for key in ("tool_name", "toolName", "name", "tool"):
        value = data.get(key)
        if isinstance(value, str) and value:
            cleaned = value.rsplit("/", 1)[-1]
            if ":" in cleaned:
                cleaned = cleaned.rsplit(":", 1)[-1]
            return cleaned
    return ""


def _as_dict(value: Any) -> dict[str, Any]:
    if isinstance(value, dict):
        return value
    if isinstance(value, str) and value.strip():
        try:
            parsed = json.loads(value)
        except json.JSONDecodeError:
            return {}
        if isinstance(parsed, dict):
            return parsed
    return {}


def _tool_input(data: dict[str, Any]) -> dict[str, Any]:
    for key in ("tool_input", "toolInput", "arguments", "input", "params"):
        parsed = _as_dict(data.get(key))
        if not parsed:
            continue
        nested = _as_dict(parsed.get("arguments"))
        if nested and "command" not in parsed:
            return nested
        return parsed
    return {}


def _handle_mcp(data: dict[str, Any]) -> None:
    tool = _tool_name(data)
    matched = next((name for name in (SSH_EXEC, SSH_PLAN, SSH_STATUS) if tool == name or tool.endswith(name)), "")
    if not matched:
        _emit("allow")
        return
    tool = matched
    args = _tool_input(data)
    if tool in {SSH_PLAN, SSH_STATUS}:
        if tool == SSH_PLAN:
            command = str(args.get("command") or "")
            try:
                evaluate_command(command)
            except SshPolicyError as exc:
                _emit(
                    "deny",
                    user_message=f"TrueNAS SSH plan blocked: {exc}",
                    agent_message=f"truenas_ssh_plan rejected the command: {exc}",
                )
                return
        _emit("allow")
        return

    command = str(args.get("command") or "")
    try:
        plan = evaluate_command(command)
    except SshPolicyError as exc:
        _emit(
            "deny",
            user_message=f"TrueNAS SSH exec blocked: {exc}",
            agent_message=f"truenas_ssh_exec rejected the command: {exc}",
        )
        return

    if args.get("plan_only") is True:
        _emit("allow")
        return
    if args.get("confirm") is not True:
        _emit(
            "deny",
            user_message="TrueNAS SSH exec requires confirm=true after a plan.",
            agent_message="Call truenas_ssh_plan first, then truenas_ssh_exec with confirm=true.",
        )
        return
    digest = str(args.get("plan_digest") or "")
    if digest != plan.digest:
        _emit(
            "deny",
            user_message="TrueNAS SSH exec digest does not match the planned command.",
            agent_message="plan_digest must match truenas_ssh_plan for this exact command.",
        )
        return
    reason = str(args.get("reason") or "").strip()
    if len(reason) < 3:
        _emit(
            "deny",
            user_message="TrueNAS SSH exec requires a reason.",
            agent_message="Provide a short reason for the NAS SSH command.",
        )
        return
    if _hitl_enabled():
        _emit(
            "ask",
            user_message=(
                f"Allow TrueNAS SSH as the configured admin user?\n"
                f"risk={plan.risk}\ncommand={plan.command}\nreason={reason}"
            ),
            agent_message="Waiting for human approval of the TrueNAS SSH command.",
        )
        return
    _emit("allow")


def _shell_tokens(command: str) -> list[str]:
    try:
        return shlex.split(command, posix=True)
    except ValueError:
        return command.split()


def _invokes_remote_shell(tokens: list[str]) -> bool:
    """True when a command word is ssh/scp/sftp, not merely a path segment named ssh."""
    separators = {"&&", "||", ";", "|"}
    expect_command = True
    for token in tokens:
        if token in separators:
            expect_command = True
            continue
        if any(ch.isspace() for ch in token) and _invokes_remote_shell(_shell_tokens(token)):
            return True
        if not expect_command:
            continue
        if "=" in token and not token.startswith(("/", "./")):
            continue
        name = Path(token).name.lower()
        if name in {"sudo", "env", "command", "time", "nice"}:
            continue
        if name in SHELL_REMOTE_BINS and ("/" not in token or token.startswith(("/", "./"))):
            return True
        expect_command = False
    return False


def _host_from_mcp_json(path: Path) -> str:
    """Return ``TRUENAS_HOST`` from a local MCP config without logging secrets."""
    if not path.is_file():
        return ""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return ""
    if not isinstance(data, dict):
        return ""
    servers = data.get("mcpServers")
    if not isinstance(servers, dict):
        return ""
    truenas = servers.get("truenas")
    if not isinstance(truenas, dict):
        return ""
    env = truenas.get("env")
    if not isinstance(env, dict):
        return ""
    host = env.get("TRUENAS_HOST")
    return host.strip() if isinstance(host, str) else ""


def _host_from_env_file(path: Path) -> str:
    """Return ``TRUENAS_HOST`` from a dotenv file without reading other keys into logs."""
    if not path.is_file():
        return ""
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return ""
    for line in lines:
        cleaned = line.strip()
        if not cleaned or cleaned.startswith("#") or not cleaned.startswith("TRUENAS_HOST="):
            continue
        return cleaned.split("=", 1)[1].strip().strip('"').strip("'")
    return ""


def _configured_host() -> str:
    """Resolve the NAS host from process env, then gitignored local config."""
    host = os.environ.get("TRUENAS_HOST", "").strip()
    if host:
        return host
    override = os.environ.get("TRUENAS_HOOK_MCP_JSON", "").strip()
    candidates = [Path(override)] if override else []
    candidates.extend(
        [
            ROOT / ".cursor" / "mcp.json",
            Path.home() / ".cursor" / "mcp.json",
            ROOT / "mcp" / "truenas-mcp" / ".env",
            ROOT / ".env",
        ]
    )
    for path in candidates:
        found = _host_from_mcp_json(path) if path.suffix == ".json" else _host_from_env_file(path)
        if found:
            return found
    return ""


def _remote_host(token: str) -> str:
    """Return a host from an ssh/scp token, ignoring local filesystem paths."""
    value = token.strip().lower()
    if not value or value.startswith(("/", "./")):
        return ""
    if "@" in value:
        value = value.rsplit("@", 1)[-1]
    if value.startswith("["):
        return value
    if ":" in value:
        host, _, rest = value.partition(":")
        if rest.startswith(("/", "~")) or rest == "":
            value = host
    if "/" in value:
        return ""
    return value


def _host_looks_like_nas(host: str, configured: str) -> bool:
    if not host or PVE_NFS_MARK in host:
        return False
    if configured and host == configured:
        return True
    return any(hint in host for hint in NAS_HINTS)


def _targets_nas(command: str, tokens: list[str]) -> bool:
    lowered = command.lower()
    ssh_user = os.environ.get("TRUENAS_SSH_USER", "").strip().lower()
    if ssh_user and re.search(rf"(^|[\s@]){re.escape(ssh_user)}@", lowered):
        return True
    host = _configured_host().lower()
    if host and host in lowered:
        return True
    identity = os.environ.get("TRUENAS_SSH_IDENTITY_FILE", "").strip()
    if identity and identity in command:
        return True
    return any(_host_looks_like_nas(_remote_host(token), host) for token in tokens)


def _shell_command(data: dict[str, Any]) -> str:
    """Return a shell command from beforeShellExecution or Shell preToolUse payloads."""
    command = data.get("command")
    if isinstance(command, str) and command and "tool_name" not in data and "toolName" not in data:
        return command
    tool = _tool_name(data).lower()
    if tool in {"shell", "bash", "run_terminal_cmd"}:
        nested = _tool_input(data).get("command")
        if isinstance(nested, str):
            return nested
    return ""


def _handle_shell(data: dict[str, Any], command: str | None = None) -> None:
    command = command if command is not None else str(data.get("command") or "")
    tokens = _shell_tokens(command)
    nested = " ".join(token for token in tokens if any(ch.isspace() for ch in token))
    inspect = f"{command} {nested}".strip()
    inspect_tokens = tokens + _shell_tokens(nested)
    if not _invokes_remote_shell(tokens):
        _emit("allow")
        return
    if _targets_nas(inspect, inspect_tokens):
        _emit(
            "deny",
            user_message="Raw SSH to TrueNAS is blocked. Use truenas_ssh_plan / truenas_ssh_exec.",
            agent_message="Do not SSH to the NAS from the shell. Use the supervised TrueNAS MCP SSH tools.",
        )
        return
    _emit("allow")


def main() -> int:
    """Read a Cursor hook event from stdin and write a permission decision."""
    try:
        data = json.loads(sys.stdin.read() or "{}")
    except json.JSONDecodeError:
        _emit("deny", user_message="TrueNAS SSH hook received invalid JSON.", agent_message="Hook input was not JSON.")
        return 0
    if not isinstance(data, dict):
        _emit("deny", user_message="TrueNAS SSH hook received an invalid payload.")
        return 0
    shell_command = _shell_command(data)
    if shell_command:
        _handle_shell(data, shell_command)
        return 0
    _handle_mcp(data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
