"""Guest-agent command execution inside a QEMU VM (gated write tool).

Runs an argv list through the QEMU guest agent (``POST .../agent/exec``) and polls
``.../agent/exec-status`` until the command exits or the bounded wait expires. No shell is
involved. Commands run as root inside the guest, so the tool is classified ``write`` and
requires ``confirm=true`` plus a ``reason``.

Guardrails (strict allowlist):

- Only explicitly allowlisted read-only/diagnostic executables and subcommands are permitted.
- Shells, interpreters, wrappers, file writers, and unlisted binaries (``sh``, ``python3``,
  ``systemd-run``, ``tar``, ``sed``, ``tee``, ``cp``, ``chmod``, ``docker``, ``nsenter``,
  ``curl``, ``wget``, ``git``, ``rm``, ``reboot``, ...) are refused by default.

The primary host control remains the API token ACL: grant ``VM.GuestAgent.Unrestricted``
only on specific VMs that require it (never cluster-wide on ``/`` or ``/nodes``).
"""

import asyncio
import time
from pathlib import PurePosixPath
from typing import Any

from proxmox_ve_mcp.context import get_client
from proxmox_ve_mcp.tools.helpers import parse_model, require_confirm
from proxmox_ve_mcp.tools.response import ok_response, write_tool_handler
from proxmox_ve_mcp.tools.schemas import GuestExecInput

POLL_INTERVAL_SEC = 1.0

# Strict allowlist of read-only diagnostic executables permitted via pve_guest_exec.
ALLOWED_SIMPLE_EXECUTABLES = frozenset(
    {
        "uname",
        "uptime",
        "id",
        "whoami",
        "df",
        "free",
        "lsblk",
        "ss",
    }
)
ALLOWED_HOSTNAME_FLAGS = frozenset({"-a", "-A", "-d", "-f", "-i", "-I", "-s", "--fqdn", "--short", "--all-ip-addresses"})
ALLOWED_DATE_FLAGS = frozenset({"-u", "--utc", "--universal", "-I", "--iso-8601", "-R", "--rfc-email"})
ALLOWED_SYSTEMCTL_SUBCOMMANDS = frozenset(
    {"is-active", "is-enabled", "is-failed", "status", "list-units", "list-timers", "show"}
)
DENIED_SYSTEMCTL_FLAGS = ("-H", "--host", "-M", "--machine", "--root")
ALLOWED_IP_OBJECTS = frozenset({"addr", "address", "link", "route"})
ALLOWED_IP_ACTIONS = frozenset({"show", "list", "get"})
ALLOWED_JOURNALCTL_FLAGS = frozenset(
    {
        "--no-pager",
        "-u",
        "--unit",
        "-n",
        "--lines",
        "--since",
        "--until",
        "-p",
        "--priority",
        "-b",
        "--boot",
        "-o",
        "--output",
        "-k",
        "--dmesg",
        "--utc",
        "-q",
        "--quiet",
    }
)
ALLOWED_SSH_KEYGEN_FLAGS = frozenset({"-l", "-lf", "-f", "-E"})


def check_command_allowed(argv: list[str]) -> None:
    """Enforce a strict read-only diagnostic allowlist for guest-agent argv execution.

    Args:
        argv: Command and arguments; ``argv[0]`` is the executable.

    Raises:
        ValueError: When the executable, flag, or subcommand is not on the allowlist.
    """
    if not argv or not argv[0]:
        raise ValueError("command must not be empty.")
    executable = PurePosixPath(argv[0]).name
    args = argv[1:]

    if executable in ALLOWED_SIMPLE_EXECUTABLES:
        return

    if executable == "hostname":
        for arg in args:
            if arg not in ALLOWED_HOSTNAME_FLAGS:
                raise ValueError(f"'hostname' argument '{arg}' is not allowed (read-only flags only).")
        return

    if executable == "date":
        for arg in args:
            if arg.startswith("+") or arg in ALLOWED_DATE_FLAGS:
                continue
            raise ValueError(f"'date' argument '{arg}' is not allowed (read-only display only).")
        return

    if executable == "ssh-keygen":
        if not args or not any(a in {"-l", "-lf"} for a in args):
            raise ValueError("'ssh-keygen' is restricted to read-only fingerprint inspection (-l / -lf).")
        for arg in args:
            if arg.startswith("-") and arg not in ALLOWED_SSH_KEYGEN_FLAGS:
                raise ValueError(f"'ssh-keygen' flag '{arg}' is not allowed.")
        return

    if executable == "systemctl":
        for arg in args:
            if any(arg == f or arg.startswith(f"{f}=") for f in DENIED_SYSTEMCTL_FLAGS):
                raise ValueError(f"'systemctl' flag '{arg}' is not allowed.")
        positional = [a for a in args if not a.startswith("-")]
        if not positional or positional[0] not in ALLOWED_SYSTEMCTL_SUBCOMMANDS:
            raise ValueError(
                "'systemctl' subcommand is not on the pve_guest_exec allowlist "
                f"(allowed: {', '.join(sorted(ALLOWED_SYSTEMCTL_SUBCOMMANDS))})."
            )
        return

    if executable == "kubeadm":
        positional = [a for a in args if not a.startswith("-")]
        if positional != ["version"]:
            raise ValueError("'kubeadm' is restricted to 'kubeadm version'.")
        return

    if executable == "ip":
        positional = [a for a in args if not a.startswith("-")]
        if not positional or positional[0] not in ALLOWED_IP_OBJECTS:
            raise ValueError("'ip' object is not on the pve_guest_exec allowlist.")
        if len(positional) >= 2 and positional[1] not in ALLOWED_IP_ACTIONS:
            raise ValueError(f"'ip {positional[0]} {positional[1]}' is not allowed (read-only show/list/get only).")
        return

    if executable == "journalctl":
        for arg in args:
            if arg.startswith("-"):
                flag = arg.split("=", 1)[0]
                if flag not in ALLOWED_JOURNALCTL_FLAGS:
                    raise ValueError(f"'journalctl' flag '{arg}' is not allowed.")
        return

    raise ValueError(
        f"'{executable}' is not allowed: pve_guest_exec only permits allowlisted read-only "
        "diagnostic commands. Use an explicit runbook for other workflows."
    )


async def _poll_exec(client: Any, node: str, vmid: int, pid: int, timeout_s: float) -> dict[str, Any]:
    """Poll exec-status until the command exits or *timeout_s* elapses."""
    path = f"/nodes/{node}/qemu/{vmid}/agent/exec-status"
    deadline = time.monotonic() + timeout_s
    status: dict[str, Any] = {}
    while True:
        status = await client.get(path, params={"pid": pid})
        if status.get("exited"):
            return status
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return status
        await asyncio.sleep(min(POLL_INTERVAL_SEC, remaining))


@write_tool_handler(
    "pve_guest_exec",
    mutating=True,
    audit_fields=("node", "vmid", "reason"),
)
async def pve_guest_exec_impl(  # pylint: disable=too-many-arguments
    node: str,
    vmid: int,
    command: list[str],
    confirm: bool,
    reason: str,
    timeout_s: float = 30.0,
) -> str:
    """Run an argv command in a VM through the QEMU guest agent (runs as root)."""
    require_confirm(confirm)
    request = parse_model(GuestExecInput, node=node, vmid=vmid, command=command, reason=reason, timeout_s=timeout_s)
    assert isinstance(request, GuestExecInput)
    check_command_allowed(request.command)

    started = time.perf_counter()
    client = get_client()
    warnings: list[str] = []
    exec_path = f"/nodes/{request.node}/qemu/{request.vmid}/agent/exec"
    started_exec = await client.post(exec_path, data={"command": request.command})
    pid = int(started_exec["pid"])

    status = await _poll_exec(client, request.node, request.vmid, pid, request.timeout_s)
    exited = bool(status.get("exited"))
    if not exited:
        warnings.append(
            f"Command still running after {request.timeout_s:g}s (pid {pid}); it was not killed. "
            "Poll exec-status later or check the guest."
        )
    if status.get("out-truncated") or status.get("err-truncated"):
        warnings.append("Output was truncated by the guest agent (16 KB limit per stream).")

    result: dict[str, Any] = {
        "node": request.node,
        "vmid": request.vmid,
        "pid": pid,
        "command": request.command[0],
        "exited": exited,
        "exitcode": status.get("exitcode"),
        "stdout": status.get("out-data", ""),
        "stderr": status.get("err-data", ""),
    }
    duration_ms = int((time.perf_counter() - started) * 1000)
    return ok_response("pve_guest_exec", result, duration_ms=duration_ms, warnings=warnings)
