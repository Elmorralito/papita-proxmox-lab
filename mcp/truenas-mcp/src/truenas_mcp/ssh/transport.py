"""Restricted OpenSSH transport for TrueNAS."""

from __future__ import annotations

import asyncio
import os
import stat
from dataclasses import dataclass
from pathlib import Path

from truenas_mcp.config import TnasSettings
from truenas_mcp.ssh.policy import CommandPlan

MAX_OUTPUT_BYTES = 65536


class SshTransportError(RuntimeError):
    """Raised when the SSH session cannot be started or completed."""


@dataclass(frozen=True)
class SshResult:
    """Captured SSH command result."""

    exit_code: int
    stdout: str
    stderr: str
    truncated: bool


def ssh_configured(settings: TnasSettings) -> bool:
    """Return True when SSH user and identity file are both set."""
    return bool(settings.ssh_user and settings.ssh_identity_file)


def resolve_identity_file(settings: TnasSettings) -> Path:
    """Return a validated private-key path without reading key material."""
    if not settings.ssh_identity_file:
        raise SshTransportError("TRUENAS_SSH_IDENTITY_FILE is not set")
    path = Path(settings.ssh_identity_file).expanduser()
    if not path.is_file():
        raise SshTransportError("SSH identity file is missing or not a file")
    mode = path.stat().st_mode
    if mode & (stat.S_IRWXG | stat.S_IRWXO):
        raise SshTransportError("SSH identity file must not be group- or world-accessible")
    if path.suffix == ".pub":
        raise SshTransportError("SSH identity file must be the private key, not the .pub file")
    return path


def build_ssh_argv(settings: TnasSettings, plan: CommandPlan) -> list[str]:
    """Build a BatchMode OpenSSH argv that never starts a remote interactive shell."""
    if not settings.ssh_user:
        raise SshTransportError("TRUENAS_SSH_USER is not set")
    identity = resolve_identity_file(settings)
    strict = "yes" if settings.ssh_strict_host_key else "accept-new"
    remote = " ".join(_quote(token) for token in plan.argv)
    return [
        "ssh",
        "-F",
        "/dev/null",
        "-p",
        str(settings.ssh_port),
        "-i",
        str(identity),
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        "BatchMode=yes",
        "-o",
        "PasswordAuthentication=no",
        "-o",
        "KbdInteractiveAuthentication=no",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ClearAllForwardings=yes",
        "-o",
        "PermitLocalCommand=no",
        "-o",
        f"StrictHostKeyChecking={strict}",
        "-o",
        "ConnectTimeout=8",
        "-o",
        "ServerAliveInterval=5",
        "-o",
        "ServerAliveCountMax=2",
        "-o",
        "RequestTTY=no",
        "-o",
        "LogLevel=ERROR",
        f"{settings.ssh_user}@{settings.host}",
        "--",
        remote,
    ]


def _quote(token: str) -> str:
    if token and all(ch.isalnum() or ch in "_./:@%+=,-" for ch in token):
        return token
    return "'" + token.replace("'", "'\"'\"'") + "'"


def _clip(raw: bytes) -> tuple[str, bool]:
    truncated = len(raw) > MAX_OUTPUT_BYTES
    clipped = raw[:MAX_OUTPUT_BYTES]
    return clipped.decode("utf-8", errors="replace"), truncated


async def run_ssh(settings: TnasSettings, plan: CommandPlan) -> SshResult:
    """Execute an already-classified command over SSH."""
    if not ssh_configured(settings):
        raise SshTransportError("SSH is not configured; set TRUENAS_SSH_USER and TRUENAS_SSH_IDENTITY_FILE")
    argv = build_ssh_argv(settings, plan)
    env = os.environ.copy()
    env.pop("SSH_AUTH_SOCK", None)
    proc: asyncio.subprocess.Process | None = None
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=env,
        )
        stdout_b, stderr_b = await asyncio.wait_for(proc.communicate(), timeout=settings.ssh_timeout_sec)
    except TimeoutError as exc:
        if proc is not None and proc.returncode is None:
            proc.kill()
            await proc.wait()
        raise SshTransportError(f"SSH command timed out after {settings.ssh_timeout_sec}s") from exc
    except FileNotFoundError as exc:
        raise SshTransportError("ssh client is not installed") from exc
    stdout, out_trunc = _clip(stdout_b or b"")
    stderr, err_trunc = _clip(stderr_b or b"")
    return SshResult(
        exit_code=0 if proc.returncode is None else int(proc.returncode),
        stdout=stdout,
        stderr=stderr,
        truncated=out_trunc or err_trunc,
    )
