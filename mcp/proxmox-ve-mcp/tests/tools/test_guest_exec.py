"""Tests for the guest-agent exec tool (pve_guest_exec)."""

import json

import httpx
import pytest
import respx

from proxmox_ve_mcp.config import PveSettings
from proxmox_ve_mcp.context import init_context
from proxmox_ve_mcp.tools import guest_exec
from proxmox_ve_mcp.tools.guest_exec import check_command_allowed, pve_guest_exec_impl

BASE = "https://pve.local:8006/api2/json/nodes/pve-001/qemu/242/agent"


@pytest.fixture
async def init_pve():
    settings = PveSettings(
        host="pve.local",
        api_token="mcp-agent@pam!test=secret",
        verify_ssl=False,
    )
    client = init_context(settings)
    yield
    await client.aclose()


@pytest.mark.asyncio
async def test_guest_exec_rejects_without_confirm(init_pve) -> None:
    result = await pve_guest_exec_impl(
        node="pve-001",
        vmid=242,
        command=["hostname"],
        confirm=False,
        reason="check host key",
    )
    assert '"ok": false' in result
    assert "confirm must be true" in result


@pytest.mark.asyncio
async def test_guest_exec_rejects_shell_before_any_http(init_pve) -> None:
    with respx.mock(assert_all_called=False) as router:
        route = router.post(f"{BASE}/exec")
        result = await pve_guest_exec_impl(
            node="pve-001",
            vmid=242,
            command=["sh", "-c", "id"],
            confirm=True,
            reason="should be refused",
        )
    assert '"ok": false' in result
    assert "not allowed" in result
    assert route.call_count == 0


@pytest.mark.parametrize(
    "argv",
    [
        ["/usr/sbin/reboot"],
        ["shutdown", "-h", "now"],
        ["rm", "-rf", "/var/lib/etcd"],
        ["mkfs.ext4", "/dev/sdb"],
        ["systemctl", "--no-pager", "reboot"],
        ["systemctl", "-H", "localhost", "reboot"],
        ["systemctl", "start", "ssh"],
        ["kubeadm", "reset", "-f"],
        ["python3", "-c", "print(1)"],
        ["python3.12", "-c", "print(1)"],
        ["env", "ls"],
        ["systemd-run", "--wait", "/bin/id"],
        ["tar", "-xf", "/tmp/x.tar"],
        ["sed", "-i", "s/a/b/", "/etc/passwd"],
        ["tee", "/etc/cron.d/pwn"],
        ["chmod", "777", "/etc/shadow"],
        ["docker", "run", "alpine"],
        ["nsenter", "-t", "1", "-m"],
        ["curl", "https://example.com"],
        ["ssh-keygen", "-t", "ed25519", "-f", "/root/.ssh/id_ed25519"],
        ["hostname", "evil-host"],
        ["hostname", "-F", "/etc/hostname"],
        ["date", "-s", "2020-01-01"],
        ["ip", "link", "set", "eth0", "down"],
        ["ip", "route", "del", "default"],
        ["systemctl", "-H", "root@other", "status", "ssh"],
        ["journalctl", "--relinquish-var"],
    ],
)
def test_denied_commands(argv: list[str]) -> None:
    with pytest.raises(ValueError):
        check_command_allowed(argv)


@pytest.mark.parametrize(
    "argv",
    [
        ["hostname"],
        ["ssh-keygen", "-lf", "/etc/ssh/ssh_host_ed25519_key.pub"],
        ["systemctl", "is-active", "kubelet"],
        ["kubeadm", "version"],
    ],
)
def test_allowed_commands(argv: list[str]) -> None:
    check_command_allowed(argv)


@respx.mock
@pytest.mark.asyncio
async def test_guest_exec_sends_argv_and_returns_output(init_pve) -> None:
    exec_route = respx.post(f"{BASE}/exec").mock(return_value=httpx.Response(200, json={"data": {"pid": 42}}))
    respx.get(f"{BASE}/exec-status").mock(
        return_value=httpx.Response(
            200,
            json={
                "data": {
                    "exited": 1,
                    "exitcode": 0,
                    "out-data": "256 SHA256:abc root@k8s-cp-01 (ED25519)\n",
                    "err-data": "",
                    "out-truncated": False,
                }
            },
        )
    )
    result = await pve_guest_exec_impl(
        node="pve-001",
        vmid=242,
        command=["ssh-keygen", "-lf", "/etc/ssh/ssh_host_ed25519_key.pub"],
        confirm=True,
        reason="verify cp-01 host key",
    )
    payload = json.loads(result)
    assert payload["ok"] is True
    assert payload["data"]["exited"] is True
    assert payload["data"]["exitcode"] == 0
    assert payload["data"]["stdout"].startswith("256 SHA256:abc")
    # Each argv element must be a separate form field (not a JSON array).
    body = exec_route.calls.last.request.content.decode()
    assert "command=ssh-keygen" in body
    assert "command=-lf" in body
    assert "command=%2Fetc%2Fssh%2Fssh_host_ed25519_key.pub" in body


@respx.mock
@pytest.mark.asyncio
async def test_guest_exec_timeout_returns_pending(init_pve, monkeypatch) -> None:
    monkeypatch.setattr(guest_exec, "POLL_INTERVAL_SEC", 0.05)
    respx.post(f"{BASE}/exec").mock(return_value=httpx.Response(200, json={"data": {"pid": 7}}))
    respx.get(f"{BASE}/exec-status").mock(return_value=httpx.Response(200, json={"data": {"exited": 0}}))
    result = await pve_guest_exec_impl(
        node="pve-001",
        vmid=242,
        command=["hostname"],
        confirm=True,
        reason="slow command",
        timeout_s=1.0,
    )
    payload = json.loads(result)
    assert payload["ok"] is True
    assert payload["data"]["exited"] is False
    assert payload["data"]["pid"] == 7
    assert any("still running" in warning for warning in payload["warnings"])


@pytest.mark.asyncio
async def test_guest_exec_rejects_empty_argv(init_pve) -> None:
    result = await pve_guest_exec_impl(
        node="pve-001",
        vmid=242,
        command=[],
        confirm=True,
        reason="empty",
    )
    assert '"ok": false' in result
