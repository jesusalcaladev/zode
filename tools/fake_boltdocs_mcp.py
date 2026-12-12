#!/usr/bin/env python3
"""A simulated boltdocs-plus MCP server, so zode's MCP path can be exercised
end to end without the SaaS, a database, or a network.

It speaks the same stdio JSON-RPC shape as the real server in
boltdocs-plus (`packages/integrations/src/mcp/`): tools/list exposes
list_pages, search_docs, read_page, read_pages, write_page,
publish_project and get_project_info; resources are `boltdocs://page/...`.

Writes are DRY-RUN by contract: write_page reports the planned action and
persists nothing, publish_project returns a canned deployment, unless
BOLTDOCS_SIM_ALLOW_WRITE=1 is set explicitly. The fixture directory is
`tools/fixtures/boltdocs/` unless argv[1] or BOLTDOCS_SIM_DIR say otherwise.
"""
import json
import os
import sys
import time
from pathlib import Path
from urllib.parse import quote, unquote

ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(
    os.environ.get("BOLTDOCS_SIM_DIR") or Path(__file__).parent / "fixtures" / "boltdocs"
)
ALLOW_WRITE = os.environ.get("BOLTDOCS_SIM_ALLOW_WRITE") == "1"


def page_path(p: Path) -> str:
    return p.relative_to(ROOT).with_suffix("").as_posix()


def parse_frontmatter(text: str) -> dict:
    fm = {}
    if text.startswith("---\n"):
        end = text.find("\n---", 4)
        if end > 0:
            for line in text[4:end].splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    fm[k.strip()] = v.strip().strip('"')
    return fm


def title_of(text: str, fm: dict, fallback: str) -> str:
    if fm.get("title"):
        return fm["title"]
    for line in text.splitlines():
        if line.startswith("# "):
            return line[2:].strip()
    return fallback


def load_pages():
    pages = []
    for p in sorted(ROOT.rglob("*.md")):
        raw = p.read_bytes()
        text = raw.decode("utf-8", "replace")
        fm = parse_frontmatter(text)
        pages.append({
            "path": page_path(p),
            "title": title_of(text, fm, page_path(p)),
            "group": fm.get("group", ""),
            "draft": fm.get("draft", "").lower() == "true",
            "order": len(pages),
            "text": text,
            "raw": raw,
            "mtime": p.stat().st_mtime,
            "_fm": fm,
        })
    return pages


def public_row(pg):
    return {"path": pg["path"], "title": pg["title"], "group": pg["group"],
            "draft": pg["draft"], "order": pg["order"]}


def read_result(pg, max_bytes, offset):
    raw = pg["raw"]
    chunk = raw[offset:offset + max_bytes]
    nxt = offset + len(chunk)
    return {
        "path": pg["path"], "title": pg["title"], "draft": pg["draft"],
        "truncated": nxt < len(raw), "offset": offset, "nextOffset": nxt,
        "text": chunk.decode("utf-8", "replace"),
        "metadata": {"group": pg["group"], "frontmatter": pg["_fm"],
                     "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(pg["mtime"]))},
    }


def num(args, key, default):
    v = args.get(key, default)
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def call_tool(name, args):
    pages = load_pages()
    by_path = {p["path"]: p for p in pages}
    if name == "list_pages":
        limit = max(1, min(200, num(args, "limit", 50)))
        offset = max(0, num(args, "offset", 0))
        return {"total": len(pages), "offset": offset, "limit": limit,
                "pages": [public_row(p) for p in pages[offset:offset + limit]]}
    if name == "search_docs":
        query = str(args.get("query", ""))
        words = [w.lower() for w in query.split() if w]
        mode = args.get("mode", "all")
        limit = max(1, min(50, num(args, "limit", 10)))
        offset = max(0, num(args, "offset", 0))
        hits = []
        for pg in pages:
            hay = (pg["title"] + "\n" + pg["text"]).lower()
            matched = [w for w in words if w in hay]
            if words and ((mode == "any" and not matched) or (mode != "any" and len(matched) < len(words))):
                continue
            first = min((hay.find(w) for w in matched), default=0)
            start = max(0, first - 60)
            snippet = pg["text"][start:start + 180].replace("\n", " ")
            hits.append({**public_row(pg), "score": float(len(matched)), "snippet": snippet})
        return {"total": len(hits), "offset": offset, "limit": limit,
                "hasMore": offset + limit < len(hits), "hits": hits[offset:offset + limit]}
    if name == "read_page":
        path = str(args.get("path", "")).lstrip("/")
        pg = by_path.get(path)
        if pg is None:
            return {"error": "page not found: " + path}
        max_bytes = max(1, min(100000, num(args, "maxBytes", 20000)))
        return read_result(pg, max_bytes, max(0, num(args, "offset", 0)))
    if name == "read_pages":
        paths = args.get("paths") or []
        max_bytes = max(1, min(100000, num(args, "maxBytes", 20000)))
        offset = max(0, num(args, "offset", 0))
        out = []
        for path in list(paths)[:50]:
            pg = by_path.get(str(path).lstrip("/"))
            if pg is None:
                out.append({"path": str(path), "error": "page not found"})
            else:
                out.append(read_result(pg, max_bytes, offset))
        return {"pages": out, "total": len(out)}
    if name == "write_page":
        path = str(args.get("path", "")).lstrip("/")
        content = str(args.get("content", ""))
        dry = bool(args.get("dryRun", True)) or not ALLOW_WRITE
        action = "update" if path in by_path else "create"
        if not dry:
            dest = ROOT / (path + ".md")
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(content, encoding="utf-8")
        return {"ok": True, "action": action, "path": path, "draft": True, "dryRun": dry}
    if name == "publish_project":
        return {"ok": True, "url": "https://fixture.invalid/", "deploymentId": "sim-1",
                "cached": True, "uploadedFiles": 0, "removedFiles": 0,
                "totalFiles": len(pages), "deployMs": 1, "gitSync": {}}
    if name == "get_project_info":
        return {"name": "Boltdocs Fixture", "slug": "fixture", "description": "Simulated project",
                "published": False, "pageCount": len(pages), "updatedAt": ""}
    return {"error": "unknown tool: " + name}


TOOLS = [
    {"name": "list_pages", "description": "List pages: path, title, group, draft, order. Paginated.",
     "inputSchema": {"type": "object", "properties": {"limit": {"type": "number"}, "offset": {"type": "number"}}}},
    {"name": "search_docs", "description": "Full-text search over pages, drafts included. All words by default; mode any ranks partial matches.",
     "inputSchema": {"type": "object", "properties": {"query": {"type": "string"}, "limit": {"type": "number"}, "offset": {"type": "number"}, "mode": {"type": "string", "enum": ["all", "any"]}}, "required": ["query"]}},
    {"name": "read_page", "description": "Read one page raw markdown by path, truncated with nextOffset continuation.",
     "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}, "maxBytes": {"type": "number"}, "offset": {"type": "number"}}, "required": ["path"]}},
    {"name": "read_pages", "description": "Read several pages in one call, per-page truncation and errors.",
     "inputSchema": {"type": "object", "properties": {"paths": {"type": "array", "items": {"type": "string"}}, "maxBytes": {"type": "number"}, "offset": {"type": "number"}}, "required": ["paths"]}},
    {"name": "write_page", "description": "Create/update one page as draft. dryRun=true (default in simulation) writes nothing.",
     "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}, "content": {"type": "string"}, "title": {"type": "string"}, "action": {"type": "string"}, "sandbox": {"type": "boolean"}, "dryRun": {"type": "boolean"}}, "required": ["path", "content"]}},
    {"name": "publish_project", "description": "Publish the project (simulated: canned deployment).",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "get_project_info", "description": "Project identity and page count, no content.",
     "inputSchema": {"type": "object", "properties": {}}},
]


def send(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def ok(rid, result):
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        method = msg.get("method", "")
        rid = msg.get("id")
        params = msg.get("params") or {}
        if rid is None:
            continue  # notification (initialized): no answer, by protocol
        if method == "initialize":
            ok(rid, {"protocolVersion": "2025-06-18",
                     "capabilities": {"tools": {}, "resources": {}},
                     "serverInfo": {"name": "boltdocs-sim", "version": "1.0"}})
        elif method == "ping":
            ok(rid, {})
        elif method == "tools/list":
            ok(rid, {"tools": TOOLS})
        elif method == "tools/call":
            name = params.get("name", "")
            args = params.get("arguments") or {}
            result = call_tool(name, args)
            is_error = "error" in result and name not in ("read_pages",)
            ok(rid, {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}],
                     "structuredContent": result, "isError": bool(is_error)})
        elif method == "resources/list":
            pages = load_pages()
            ok(rid, {"resources": [
                {"uri": "boltdocs://page/" + quote(p["path"], safe=""), "name": p["title"],
                 "mimeType": "text/markdown"} for p in pages[:100]]})
        elif method == "resources/read":
            uri = str(params.get("uri", ""))
            prefix = "boltdocs://page/"
            if not uri.startswith(prefix):
                send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "unknown_resource_scheme"}})
                continue
            path = unquote(uri[len(prefix):])
            pages = {p["path"]: p for p in load_pages()}
            pg = pages.get(path)
            if pg is None:
                send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "page not found"}})
                continue
            ok(rid, {"contents": [{"uri": uri, "mimeType": "text/markdown", "text": pg["text"][:100000]}]})
        elif method == "prompts/list":
            ok(rid, {"prompts": []})
        else:
            send({"jsonrpc": "2.0", "id": rid,
                  "error": {"code": -32601, "message": "method not found: " + method}})


if __name__ == "__main__":
    main()
