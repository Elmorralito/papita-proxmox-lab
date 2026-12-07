#!/usr/bin/env python3
"""Call TrueNAS SCALE system.shutdown (or --check-only system.info) over DDP WebSocket."""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import ssl
import sys


async def _call(ws, msg_id: str, method: str, params: list) -> dict:
    await ws.send(json.dumps({"id": msg_id, "msg": "method", "method": method, "params": params}))
    while True:
        resp = json.loads(await ws.recv())
        if resp.get("id") == msg_id and resp.get("msg") == "result":
            if resp.get("error"):
                raise RuntimeError(f"TrueNAS {method} error: {resp['error']}")
            return resp


async def _run(host: str, api_key: str, verify_ssl: bool, reason: str, delay_s: int, check_only: bool) -> None:
    import websockets

    uri = f"wss://{host}:443/websocket"
    ssl_ctx = ssl.create_default_context()
    if not verify_ssl:
        ssl_ctx.check_hostname = False
        ssl_ctx.verify_mode = ssl.CERT_NONE

    async with websockets.connect(uri, ssl=ssl_ctx, open_timeout=15) as ws:
        await ws.send(json.dumps({"msg": "connect", "version": "1", "support": ["1"]}))
        connected = json.loads(await ws.recv())
        if connected.get("msg") != "connected":
            raise RuntimeError(f"TrueNAS connect handshake failed: {connected}")

        auth_resp = await _call(ws, "1", "auth.login_with_api_key", [api_key])
        if auth_resp.get("result") is not True:
            raise RuntimeError(f"TrueNAS auth failed: {auth_resp}")

        if check_only:
            info_resp = await _call(ws, "2", "system.info", [])
            info = info_resp.get("result") or {}
            print(f"TrueNAS DDP auth OK (hostname={info.get('hostname')}, version={info.get('version')})")
            return

        resp = await _call(ws, "2", "system.shutdown", [reason, {"delay": delay_s}])
        print(f"TrueNAS shutdown scheduled (delay={delay_s}s, job_id={resp.get('result')})")


def main() -> int:
    parser = argparse.ArgumentParser(description="Shut down TrueNAS SCALE via DDP WebSocket")
    parser.add_argument("--reason", default="Scheduled lab power-off")
    parser.add_argument("--delay", type=int, default=60)
    parser.add_argument("--check-only", action="store_true", help="Authenticate and query system.info only")
    args = parser.parse_args()

    host = os.environ.get("TRUENAS_HOST", "172.16.0.236").strip()
    api_key = os.environ.get("TRUENAS_API_KEY", "").strip()
    verify_ssl = os.environ.get("TRUENAS_VERIFY_SSL", "false").lower() in {"1", "true", "yes"}
    if not api_key:
        print("ERROR: TRUENAS_API_KEY is not set", file=sys.stderr)
        return 1

    asyncio.run(_run(host, api_key, verify_ssl, args.reason, args.delay, args.check_only))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
