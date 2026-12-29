"""Tests for supervised TrueNAS SSH policy and tool gates."""

from __future__ import annotations

import json
import os
import stat
from pathlib import Path

import pytest

from truenas_mcp.config import TnasSettings
from truenas_mcp.context import init_context
from truenas_mcp.ssh.policy import SshPolicyError, evaluate_command
from truenas_mcp.ssh.transport import build_ssh_argv, resolve_identity_file
from truenas_mcp.tools.ssh import truenas_ssh_exec_impl, truenas_ssh_plan_impl, truenas_ssh_status_impl


@pytest.fixture(autouse=True)
def _isolate_truenas_env(monkeypatch: pytest.MonkeyPatch) -> None:
    from truenas_mcp.tools import ssh as ssh_tools

    ssh_tools._ISSUED_DIGESTS.clear()
    for key in list(os.environ):
        if key.startswith("TRUENAS_"):
            monkeypatch.delenv(key, raising=False)


def _settings(tmp_path: Path, **extra: object) -> TnasSettings:
    key = tmp_path / "id_test"
    key.write_text("not-a-real-key\n", encoding="utf-8")
    key.chmod(stat.S_IRUSR | stat.S_IWUSR)
    values: dict[str, object] = {
        "host": "truenas.example.internal",
        "api_key": "-".join(["test", "key"]),
        "ssh_user": "mcp_svcuser",
        "ssh_identity_file": str(key),
    }
    values.update(extra)
    return TnasSettings(**values)  # type: ignore[arg-type]


def test_read_command_is_classified() -> None:
    plan = evaluate_command("id")
    assert plan.risk == "read"
    assert plan.digest


def test_shell_metacharacters_are_rejected() -> None:
    with pytest.raises(SshPolicyError, match="metacharacters"):
        evaluate_command("id; reboot")


def test_unknown_binary_is_rejected() -> None:
    with pytest.raises(SshPolicyError, match="allowlist"):
        evaluate_command("curl https://example.com")


def test_destructive_midclt_is_classified() -> None:
    plan = evaluate_command("midclt call system.reboot")
    assert plan.risk == "destructive"


def test_listed_midclt_query_is_read() -> None:
    assert evaluate_command("midclt call pool.query").risk == "read"


def test_ls_outside_mnt_is_rejected() -> None:
    with pytest.raises(SshPolicyError, match="/mnt"):
        evaluate_command("ls /etc")


def test_ls_dotdot_escape_is_rejected() -> None:
    with pytest.raises(SshPolicyError, match="/mnt"):
        evaluate_command("ls /mnt/../etc")


def test_unlisted_midclt_query_is_rejected() -> None:
    with pytest.raises(SshPolicyError, match="allowlist"):
        evaluate_command("midclt call cloudsync.query")


def test_path_binary_is_rejected() -> None:
    with pytest.raises(SshPolicyError, match="bare binary"):
        evaluate_command("/usr/bin/id")


def test_identity_must_be_private(tmp_path: Path) -> None:
    settings = _settings(tmp_path)
    path = Path(settings.ssh_identity_file or "")
    path.chmod(stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP)
    with pytest.raises(Exception, match="group- or world-accessible"):
        resolve_identity_file(settings)


def test_ssh_argv_is_batch_mode(tmp_path: Path) -> None:
    settings = _settings(tmp_path)
    argv = build_ssh_argv(settings, evaluate_command("hostname"))
    assert argv[0] == "ssh"
    assert "BatchMode=yes" in argv
    assert "IdentitiesOnly=yes" in argv
    assert "PasswordAuthentication=no" in argv
    assert "ServerAliveInterval=5" in argv
    assert "ForwardAgent=no" in argv
    assert "ClearAllForwardings=yes" in argv
    assert "-F" in argv and "/dev/null" in argv
    assert argv[-3] == "mcp_svcuser@truenas.example.internal"


@pytest.mark.asyncio
async def test_run_ssh_kills_process_on_timeout(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from truenas_mcp.ssh import transport

    settings = _settings(tmp_path, ssh_timeout_sec=5.0)
    killed = {"value": False}

    class FakeProc:
        returncode = None

        async def communicate(self) -> tuple[bytes, bytes]:
            return b"", b""

        def kill(self) -> None:
            killed["value"] = True
            self.returncode = -9

        async def wait(self) -> int:
            return -9

    async def fake_exec(*_args: object, **_kwargs: object) -> FakeProc:
        return FakeProc()

    async def boom(awaitable: object, **_kwargs: object) -> tuple[bytes, bytes]:
        close = getattr(awaitable, "close", None)
        if callable(close):
            close()
        raise TimeoutError

    monkeypatch.setattr(transport.asyncio, "create_subprocess_exec", fake_exec)
    monkeypatch.setattr(transport.asyncio, "wait_for", boom)
    with pytest.raises(transport.SshTransportError, match="timed out"):
        await transport.run_ssh(settings, evaluate_command("hostname"))
    assert killed["value"] is True


@pytest.mark.asyncio
async def test_plan_does_not_execute(tmp_path: Path) -> None:
    init_context(_settings(tmp_path))
    payload = json.loads(await truenas_ssh_plan_impl("zpool status"))
    assert payload["ok"] is True
    assert payload["data"]["risk"] == "read"
    assert payload["data"]["plan_digest"]


@pytest.mark.asyncio
async def test_exec_requires_confirm_and_digest(tmp_path: Path) -> None:
    init_context(_settings(tmp_path))
    plan = json.loads(await truenas_ssh_plan_impl("id"))
    denied = json.loads(await truenas_ssh_exec_impl("id", confirm=False, reason="check user", plan_digest="x"))
    assert denied["ok"] is False
    mismatch = json.loads(await truenas_ssh_exec_impl("id", confirm=True, reason="check user", plan_digest="deadbeef"))
    assert mismatch["ok"] is False
    assert "plan_digest" in mismatch["error"]["message"]
    skipped = json.loads(
        await truenas_ssh_exec_impl(
            "hostname",
            confirm=True,
            reason="check host",
            plan_digest=evaluate_command("hostname").digest,
        )
    )
    assert skipped["ok"] is False
    assert "not issued" in skipped["error"]["message"]
    assert plan["data"]["plan_digest"]


@pytest.mark.asyncio
async def test_exec_consumes_plan_digest(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from truenas_mcp.ssh.transport import SshResult
    from truenas_mcp.tools import ssh as ssh_tools

    init_context(_settings(tmp_path))
    plan = json.loads(await truenas_ssh_plan_impl("id"))
    digest = plan["data"]["plan_digest"]

    async def fake_run(_settings: object, _plan: object) -> SshResult:
        return SshResult(exit_code=0, stdout="uid=3001", stderr="", truncated=False)

    monkeypatch.setattr(ssh_tools, "run_ssh", fake_run)
    first = json.loads(await truenas_ssh_exec_impl("id", confirm=True, reason="check uid", plan_digest=digest))
    assert first["ok"] is True
    replay = json.loads(await truenas_ssh_exec_impl("id", confirm=True, reason="check uid", plan_digest=digest))
    assert replay["ok"] is False
    assert "not issued" in replay["error"]["message"]


@pytest.mark.asyncio
async def test_expired_plan_digest_is_rejected(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from truenas_mcp.tools import ssh as ssh_tools

    init_context(_settings(tmp_path))
    plan = json.loads(await truenas_ssh_plan_impl("id"))
    digest = plan["data"]["plan_digest"]
    ssh_tools._ISSUED_DIGESTS[digest] = 0.0
    expired = json.loads(await truenas_ssh_exec_impl("id", confirm=True, reason="check uid", plan_digest=digest))
    assert expired["ok"] is False
    assert "not issued" in expired["error"]["message"]


@pytest.mark.asyncio
async def test_status_hides_identity_path(tmp_path: Path) -> None:
    settings = _settings(tmp_path)
    init_context(settings)
    payload = json.loads(await truenas_ssh_status_impl())
    dumped = json.dumps(payload)
    assert payload["data"]["identity_set"] is True
    assert settings.ssh_identity_file not in dumped


@pytest.mark.asyncio
async def test_ssh_pair_required() -> None:
    with pytest.raises(ValueError, match="must be set together"):
        TnasSettings(host="truenas.example.internal", api_key="-".join(["test", "key"]), ssh_user="mcp_svcuser")


def test_midclt_user_mutation_is_rejected() -> None:
    for cmd in (
        'midclt call user.create \'{"username":"pwn"}\'',
        'midclt call user.update 1 \'{"sshpubkey":"..."}\'',
        "midclt call service.start_extra",
    ):
        with pytest.raises(SshPolicyError, match="allowlist"):
            evaluate_command(cmd)


@pytest.mark.asyncio
async def test_exec_blocks_destructive_commands_even_with_confirm_and_digest(tmp_path: Path) -> None:
    init_context(_settings(tmp_path))
    plan = json.loads(await truenas_ssh_plan_impl("midclt call system.reboot"))
    assert plan["ok"] is True
    assert plan["data"]["risk"] == "destructive"
    digest = plan["data"]["plan_digest"]
    blocked = json.loads(
        await truenas_ssh_exec_impl(
            "midclt call system.reboot",
            confirm=True,
            reason="reboot nas",
            plan_digest=digest,
        )
    )
    assert blocked["ok"] is False
    assert "destructive commands are blocked" in blocked["error"]["message"]
