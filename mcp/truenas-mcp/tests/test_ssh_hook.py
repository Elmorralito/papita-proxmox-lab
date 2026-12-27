"""Hook decisions for supervised TrueNAS SSH."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest

HOOK = Path(__file__).resolve().parents[3] / ".cursor" / "hooks" / "truenas-ssh-guard.py"


def _decide(payload: dict[str, object]) -> str:
    proc = subprocess.run(
        ["python3", str(HOOK)],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    return str(json.loads(proc.stdout)["permission"])


def test_hook_allows_unrelated_tools() -> None:
    assert _decide({"tool_name": "Read", "tool_input": {"path": "README.md"}}) == "allow"


def test_hook_reads_string_tool_input_for_plan() -> None:
    payload = {
        "tool_name": "truenas_ssh_plan",
        "tool_input": json.dumps({"command": "zpool get autotrim"}),
    }
    assert _decide(payload) == "allow"


def test_hook_denies_raw_nas_remote_shell() -> None:
    assert _decide({"command": "ssh mcp_svcuser@truenas-ha id"}) == "deny"


def test_hook_allows_unrelated_remote_shell() -> None:
    assert _decide({"command": "ssh root@pve-001 hostname"}) == "allow"


def test_hook_allows_pve_ssh_to_truenas_nfs_mount() -> None:
    command = "ssh root@pve-002 ls /mnt/pve/truenas-nfs-main/k8s-csi"
    assert _decide({"command": command}) == "allow"


def test_hook_denies_nested_nas_remote_shell() -> None:
    assert _decide({"command": "bash -c 'ssh mcp_svcuser@truenas-ha id'"}) == "deny"


def test_hook_denies_shell_pretool_nas_ssh() -> None:
    assert _decide({"tool_name": "Shell", "tool_input": {"command": "ssh mcp_svcuser@truenas-ha id"}}) == "deny"


def _exec_payload() -> dict[str, object]:
    from truenas_mcp.ssh.policy import evaluate_command

    plan = evaluate_command("id")
    return {
        "tool_name": "truenas_ssh_exec",
        "tool_input": {
            "command": "id",
            "confirm": True,
            "reason": "check uid",
            "plan_digest": plan.digest,
        },
    }


def test_hook_asks_for_exec_after_gates() -> None:
    assert _decide(_exec_payload()) == "ask"


def test_hook_allows_exec_when_hitl_disabled(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("TRUENAS_SSH_HITL", "false")
    assert _decide(_exec_payload()) == "allow"


def test_hook_denies_raw_ssh_to_configured_host(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("TRUENAS_HOST", "192.0.2.10")
    assert _decide({"command": "ssh mcp_svcuser@192.0.2.10 id"}) == "deny"


def test_hook_loads_host_from_local_mcp_json(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    mcp_json = tmp_path / "mcp.json"
    mcp_json.write_text(
        '{"mcpServers":{"truenas":{"env":{"TRUENAS_HOST":"192.0.2.10"}}}}\n',
        encoding="utf-8",
    )
    monkeypatch.delenv("TRUENAS_HOST", raising=False)
    monkeypatch.setenv("TRUENAS_HOOK_MCP_JSON", str(mcp_json))
    assert _decide({"command": "ssh mcp_svcuser@192.0.2.10 id"}) == "deny"
