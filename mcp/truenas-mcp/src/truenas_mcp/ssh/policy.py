"""Allowlist and classification for supervised TrueNAS SSH commands."""

from __future__ import annotations

import hashlib
import re
import shlex
from dataclasses import dataclass
from pathlib import PurePosixPath

MAX_COMMAND_LEN = 400
MAX_ARGC = 24

_METHOD_RE = re.compile(r"^[a-z][a-z0-9_.]*$")
_SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9_./:@%+=,-]+$")
_JSONISH_RE = re.compile(r"^[\s\[\]{}:,\"'\\A-Za-z0-9_.@%+=/-]+$")
_SHELL_META_RE = re.compile(r"[|;&<>`$]|\$\(|\n|\r|\x00")

READ_BINARIES = frozenset(
    {
        "id",
        "whoami",
        "hostname",
        "uname",
        "pwd",
        "date",
        "uptime",
        "df",
        "ls",
        "lsblk",
        "zpool",
        "zfs",
        "midclt",
    }
)
MUTATE_BINARIES = frozenset({"zpool", "zfs", "midclt"})
DESTRUCTIVE_BINARIES = frozenset(
    {
        "reboot",
        "shutdown",
        "poweroff",
        "halt",
        "dd",
        "mkfs",
        "wipefs",
        "rm",
        "userdel",
        "passwd",
        "cli",
        "bash",
        "sh",
        "python",
        "python3",
        "sudo",
        "su",
    }
)

ZPOOL_READ = frozenset({"list", "status", "get", "history", "iostat"})
ZPOOL_MUTATE = frozenset({"scrub", "checkpoint"})
ZPOOL_DESTRUCTIVE = frozenset({"destroy", "export", "offline", "remove", "detach", "replace", "labelclear", "reguid"})

ZFS_READ = frozenset({"list", "get", "mount"})
ZFS_MUTATE = frozenset({"snapshot", "create", "set", "mount", "unmount", "umount"})
ZFS_DESTRUCTIVE = frozenset({"destroy", "rollback", "rename", "receive", "send"})

MIDCLT_READ_PREFIXES = (
    "system.info",
    "system.state",
    "system.version",
    "core.get_jobs",
    "alert.list",
    "pool.query",
    "pool.dataset.query",
    "pool.scrub.query",
    "disk.query",
    "disk.temperature_alerts",
    "sharing.nfs.query",
    "nfs.get_nfs3_clients",
    "nfs.get_nfs4_clients",
    "service.query",
    "user.query",
    "interface.query",
)
MIDCLT_DESTRUCTIVE = frozenset(
    {
        "system.shutdown",
        "system.reboot",
        "pool.export",
        "pool.destroy",
        "zfs.pool.destroy",
        "user.delete",
        "boot.detach",
        "boot.replace",
    }
)
MIDCLT_MUTATE_PREFIXES = (
    "pool.dataset.create",
    "pool.dataset.update",
    "pool.scrub.scrub",
    "sharing.nfs.update",
    "alert.dismiss",
    "service.start",
    "service.stop",
    "service.update",
    "service.restart",
    "user.update",
    "user.create",
)


@dataclass(frozen=True)
class CommandPlan:
    """Classified SSH command ready for supervised execution."""

    command: str
    argv: tuple[str, ...]
    binary: str
    risk: str
    digest: str
    reasons: tuple[str, ...]


class SshPolicyError(ValueError):
    """Raised when a command is rejected by the SSH policy."""


def _basename(token: str) -> str:
    return PurePosixPath(token).name


def _digest(argv: tuple[str, ...], risk: str) -> str:
    payload = risk + "\0" + "\0".join(argv)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def parse_command(command: str) -> tuple[str, ...]:
    """Parse *command* into argv without invoking a shell."""
    cleaned = command.strip()
    if not cleaned:
        raise SshPolicyError("command must not be empty")
    if len(cleaned) > MAX_COMMAND_LEN:
        raise SshPolicyError(f"command exceeds {MAX_COMMAND_LEN} characters")
    if _SHELL_META_RE.search(cleaned):
        raise SshPolicyError("shell metacharacters are not allowed")
    try:
        argv = tuple(shlex.split(cleaned, posix=True))
    except ValueError as exc:
        raise SshPolicyError(f"command could not be parsed: {exc}") from exc
    if not argv:
        raise SshPolicyError("command must not be empty")
    if len(argv) > MAX_ARGC:
        raise SshPolicyError(f"command exceeds {MAX_ARGC} arguments")
    return argv


def _require_safe_tokens(argv: tuple[str, ...], *, allow_json: bool) -> None:
    for index, token in enumerate(argv):
        if _SHELL_META_RE.search(token):
            raise SshPolicyError("shell metacharacters are not allowed")
        if _SAFE_TOKEN_RE.match(token):
            continue
        if allow_json and index >= 3 and _JSONISH_RE.match(token):
            continue
        raise SshPolicyError(f"argument is not allowed: {token!r}")


def _classify_midclt(argv: tuple[str, ...]) -> tuple[str, tuple[str, ...]]:
    if len(argv) < 3 or argv[1] != "call":
        raise SshPolicyError("midclt is limited to 'midclt call <method> [args]'")
    method = argv[2]
    if not _METHOD_RE.match(method):
        raise SshPolicyError("midclt method name is invalid")
    _require_safe_tokens(argv, allow_json=True)
    if method in MIDCLT_DESTRUCTIVE or method.startswith(("system.shutdown", "system.reboot")):
        return "destructive", (f"midclt method {method} is destructive",)
    if method in MIDCLT_READ_PREFIXES:
        return "read", (f"midclt method {method} is read-only",)
    if method in MIDCLT_MUTATE_PREFIXES or method.startswith(MIDCLT_MUTATE_PREFIXES):
        return "write", (f"midclt method {method} mutates NAS state",)
    raise SshPolicyError(f"midclt method {method} is not on the allowlist")


def _classify_zpool(argv: tuple[str, ...]) -> tuple[str, tuple[str, ...]]:
    _require_safe_tokens(argv, allow_json=False)
    if len(argv) < 2:
        raise SshPolicyError("zpool requires a subcommand")
    sub = argv[1]
    if sub in ZPOOL_READ:
        return "read", (f"zpool {sub} is read-only",)
    if sub in ZPOOL_MUTATE:
        return "write", (f"zpool {sub} mutates pool state",)
    if sub in ZPOOL_DESTRUCTIVE:
        return "destructive", (f"zpool {sub} is destructive",)
    raise SshPolicyError(f"zpool subcommand {sub} is not on the allowlist")


def _classify_zfs(argv: tuple[str, ...]) -> tuple[str, tuple[str, ...]]:
    _require_safe_tokens(argv, allow_json=False)
    if len(argv) < 2:
        raise SshPolicyError("zfs requires a subcommand")
    sub = argv[1]
    if sub == "mount" and len(argv) == 2:
        return "read", ("zfs mount without arguments lists mounts",)
    if sub in ZFS_READ and sub != "mount":
        return "read", (f"zfs {sub} is read-only",)
    if sub in ZFS_MUTATE:
        return "write", (f"zfs {sub} mutates dataset state",)
    if sub in ZFS_DESTRUCTIVE:
        return "destructive", (f"zfs {sub} is destructive",)
    raise SshPolicyError(f"zfs subcommand {sub} is not on the allowlist")


def _mnt_path_allowed(token: str) -> bool:
    """Return True when *token* is a path that cannot escape ``/mnt``."""
    if token in {".", "/mnt"}:
        return True
    path = PurePosixPath(token)
    if not path.is_absolute() or ".." in path.parts:
        return False
    return path == PurePosixPath("/mnt") or PurePosixPath("/mnt") in path.parents


def _classify_simple(argv: tuple[str, ...]) -> tuple[str, tuple[str, ...]]:
    _require_safe_tokens(argv, allow_json=False)
    binary = _basename(argv[0])
    if binary in {"ls", "df"}:
        for token in argv[1:]:
            if token.startswith("-"):
                continue
            if not _mnt_path_allowed(token):
                raise SshPolicyError(f"{binary} paths must stay under /mnt")
    return "read", (f"{binary} is read-only",)


def evaluate_command(command: str) -> CommandPlan:
    """Classify *command* or raise ``SshPolicyError`` when it is not allowed."""
    argv = parse_command(command)
    if "/" in argv[0] or argv[0].startswith("."):
        raise SshPolicyError("command must use a bare binary name, not a path")
    binary = _basename(argv[0])
    if binary in DESTRUCTIVE_BINARIES:
        raise SshPolicyError(f"binary {binary} is blocked")
    if binary not in READ_BINARIES and binary not in MUTATE_BINARIES:
        raise SshPolicyError(f"binary {binary} is not on the allowlist")

    if binary == "midclt":
        risk, reasons = _classify_midclt(argv)
    elif binary == "zpool":
        risk, reasons = _classify_zpool(argv)
    elif binary == "zfs":
        risk, reasons = _classify_zfs(argv)
    else:
        risk, reasons = _classify_simple(argv)

    return CommandPlan(
        command=shlex.join(argv),
        argv=argv,
        binary=binary,
        risk=risk,
        digest=_digest(argv, risk),
        reasons=reasons,
    )
