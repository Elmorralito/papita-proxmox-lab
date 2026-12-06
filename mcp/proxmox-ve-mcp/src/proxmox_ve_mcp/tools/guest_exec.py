"""Guest-agent command execution inside a QEMU VM (gated write tool).

Runs an argv list through the QEMU guest agent (``POST .../agent/exec``) and polls
``.../agent/exec-status`` until the command exits or the bounded wait expires. No shell is
involved. Commands run as root inside the guest, so the tool is classified ``write`` and
requires ``confirm=true`` plus a ``reason``.

Guardrails (a denylist, not a sandbox):

- Shells, interpreters, and wrappers (``sh``, ``python3``, ``env``, ``sudo``, ``find``, ...)
  are refused, because they can run arbitrary code and bypass the denylist.
- Host-destructive binaries (``reboot``, ``shutdown``, ``dd``, ``rm``, ``mkfs.*``, ...) and
  dangerous subcommands (``systemctl reboot``, ``kubeadm reset``) are refused.

The real control is the API token ACL: grant the guest-agent privilege only on the VMs that
need it (for example ``/vms/242``).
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

DENIED_EXECUTABLES = frozenset(
    {
        "reboot",
        "shutdown",
        "poweroff",
        "halt",
        "init",
        "telinit",
        "kexec",
        "dd",
        "wipefs",
        "fdisk",
        "sfdisk",
        "parted",
        "rm",
        "shred",
        "truncate",
    }
)
DENIED_PREFIXES = ("mkfs",)
WRAPPER_PREFIXES = ("python", "perl", "ruby", "php", "lua")
WRAPPER_EXECUTABLES = frozenset(
    {
        "sh",
        "bash",
        "dash",
        "zsh",
        "ksh",
        "fish",
        "busybox",
        "env",
        "xargs",
        "nohup",
        "nice",
        "timeout",
        "stdbuf",
        "sudo",
        "su",
        "python",
        "python3",
        "perl",
        "ruby",
        "node",
        "php",
        "lua",
        "awk",
        "gawk",
        "mawk",
        "find",
    }
)
DENIED_SUBCOMMANDS: dict[str, frozenset[str]] = {
    "systemctl": frozenset({"reboot", "poweroff", "halt", "kexec", "rescue", "emergency", "isolate"}),
    "kubeadm": frozenset({"reset"}),
}


def check_command_allowed(argv: list[str]) -> None:
    """Reject argv lists that run shells, interpreters, or host-destructive commands.

    Args:
        argv: Command and arguments; ``argv[0]`` is the executable.

    Raises:
        ValueError: When the executable or subcommand is denied.
    """
    executable = PurePosixPath(argv[0]).name
    if executable in WRAPPER_EXECUTABLES or executable.startswith(WRAPPER_PREFIXES):
        raise ValueError(
            f"'{executable}' is not allowed: shells, interpreters and wrappers bypass the argv "
            "policy. Use a Bash runbook for that workflow."
        )
    if executable in DENIED_EXECUTABLES or executable.startswith(DENIED_PREFIXES):
        raise ValueError(f"'{executable}' is denied by pve_guest_exec (host-destructive command).")
    denied_subs = DENIED_SUBCOMMANDS.get(executable)
    if denied_subs:
        matched_sub = next((arg for arg in argv[1:] if arg in denied_subs), None)
        if matched_sub is not None:
            raise ValueError(f"'{executable} {matched_sub}' is denied by pve_guest_exec.")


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
