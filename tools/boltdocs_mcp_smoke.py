#!/usr/bin/env python3
"""Smoke test for the simulated boltdocs-plus MCP server.

Spawns tools/fake_boltdocs_mcp.py over stdio and drives the same JSON-RPC
the zode client sends: initialize, tools/list, search, read (paginated),
a dry-run write (fixture must not change), and a resource read.

Usage: python3 tools/boltdocs_mcp_smoke.py
"""
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).parent
SERVER = ROOT / "fake_boltdocs_mcp.py"
FIXTURE = ROOT / "fixtures" / "boltdocs"


def fixture_hashes():
    return {p.relative_to(FIXTURE).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(FIXTURE.rglob("*.md"))}


def main():
    before = fixture_hashes()
    proc = subprocess.Popen([sys.executable, str(SERVER)], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, text=True, bufsize=1)
    seq = [0]

    def call(method, params):
        seq[0] += 1
        rid = seq[0]
        proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}) + "\n")
        proc.stdin.flush()
        while True:
            line = proc.stdout.readline()
            if not line:
                raise SystemExit("server closed the pipe")
            msg = json.loads(line)
            if msg.get("id") == rid:
                return msg

    def notify(method, params):
        proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}) + "\n")
        proc.stdin.flush()

    def tool(name, args):
        r = call("tools/call", {"name": name, "arguments": args})
        assert "error" not in r, r
        result = r["result"]
        assert not result.get("isError"), result
        return result["structuredContent"]

    init = call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "zode-smoke", "version": "1.0"}})
    assert init["result"]["serverInfo"]["name"] == "boltdocs-sim", init
    notify("notifications/initialized", {})

    tools = call("tools/list", {})["result"]["tools"]
    names = {t["name"] for t in tools}
    assert {"list_pages", "search_docs", "read_page", "read_pages",
            "write_page", "publish_project", "get_project_info"} <= names, names

    hits = tool("search_docs", {"query": "analytics"})
    assert hits["total"] >= 2, hits  # the guide page AND the draft mention it

    first = tool("read_page", {"path": "intro", "maxBytes": 40})
    assert first["truncated"] and first["nextOffset"] == 40, first
    rest = tool("read_page", {"path": "intro", "maxBytes": 100000, "offset": first["nextOffset"]})
    assert not rest["truncated"] and "Boltdocs+" in rest["text"], rest

    batch = tool("read_pages", {"paths": ["intro", "missing-page"]})
    assert batch["pages"][0]["path"] == "intro" and "error" in batch["pages"][1], batch

    planned = tool("write_page", {"path": "intro", "content": "changed", "dryRun": True})
    assert planned["ok"] and planned["action"] == "update" and planned["dryRun"], planned

    res = call("resources/list", {})["result"]["resources"]
    assert any(r["uri"] == "boltdocs://page/intro" for r in res), res
    contents = call("resources/read", {"uri": "boltdocs://page/intro"})["result"]["contents"]
    assert "Boltdocs+" in contents[0]["text"], contents

    info = tool("get_project_info", {})
    assert info["pageCount"] >= 4, info

    proc.stdin.close()
    proc.wait(timeout=5)

    after = fixture_hashes()
    assert before == after, "dry-run simulation modified the fixture!"
    print(f"boltdocs-mcp-sim: OK ({len(names)} tools, search/read/dry-run/resources, fixture untouched)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
