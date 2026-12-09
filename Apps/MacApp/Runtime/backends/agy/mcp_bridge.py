"""Host-side authenticated loopback HTTP MCP bridge for AGY ACP sessions.

Empirically verified against `agy 1.5.27`: `session/new` supports `mcpServers` with
`type: "http"` and custom auth headers (`X-MoMo-Bridge`), and MCP calls execute directly
from the ACP server process against the MoMo host (immune to macOS Seatbelt shell restrictions
under `~/Library/Application Support/MoMoAgent/Agent`), while STILL triggering client-side
`session/request_permission` gates (`call_mcp_tool`) so ReadOnlyPolicy vs ScopedWorktreePolicy
control read/write access deterministically.
"""
from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace
from typing import Any

from apple_pim import PIM_OPS, PIM_WRITE_OPS

MCP_PROTOCOL_VERSION = "2024-11-05"

_PIM_READ_OPS = sorted(PIM_OPS - set(PIM_WRITE_OPS))
_PIM_WRITE_OPS = sorted(PIM_WRITE_OPS)

MOMO_MCP_TOOL_SPECS: list[dict[str, Any]] = [
    {
        "name": "momo_situation",
        "description": "Read a live overview of the user's current local time, recent recordings, memory summary, connectors, and today todos.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "hours": {"type": "number", "description": "Lookback hours for recent recordings (default 24)."},
            },
        },
    },
    {
        "name": "momo_list_recordings",
        "description": "List synchronized phone/watch audio transcript recordings newest-first.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "since": {"type": "string"},
                "until": {"type": "string"},
                "limit": {"type": "integer", "default": 20},
            },
        },
    },
    {
        "name": "momo_read_recording",
        "description": "Read full transcript spans of a recording by source_id (character-based offset & limit pagination, default 12000 chars, max 24000).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "source_id": {"type": "string"},
                "source_revision": {"type": "string"},
                "offset": {"type": "integer", "default": 0, "description": "Character offset into the recording transcript."},
                "limit": {"type": "integer", "default": 12000, "description": "Max characters to return (1..24000, default 12000)."},
                "location_offset": {"type": "integer", "default": 0},
            },
            "required": ["source_id"],
        },
    },
    {
        "name": "momo_search_recordings",
        "description": "Full-text search across synchronized recording transcripts.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "alternative_queries": {"type": "array", "items": {"type": "string"}},
                "limit": {"type": "integer", "default": 15},
            },
            "required": ["query"],
        },
    },
    {
        "name": "momo_search_memory",
        "description": "Search across personal memories, recordings, notebooks, and connector history.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "alternative_queries": {"type": "array", "items": {"type": "string"}},
                "kind": {"type": "string"},
                "limit": {"type": "integer", "default": 15},
            },
            "required": ["query"],
        },
    },
    {
        "name": "momo_read_memory_evidence",
        "description": "Read full evidence text by evidence id and revision returned from momo_search_memory or momo_list_connector_activity (character-based pagination, default 12000 chars).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "string"},
                "revision": {"type": "string", "description": "Required evidence revision returned by momo_search_memory."},
                "offset": {"type": "integer", "default": 0, "description": "Character offset into the evidence text."},
                "limit": {"type": "integer", "default": 12000, "description": "Max characters to return (1..24000, default 12000)."},
            },
            "required": ["id", "revision"],
        },
    },
    {
        "name": "momo_list_notebooks",
        "description": "List structured personal memory Markdown notebooks under memories/.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "category": {"type": "string"},
                "path": {"type": "string"},
            },
        },
    },
    {
        "name": "momo_read_notebook",
        "description": "Read a personal memory Markdown notebook by relative path or category/slug.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "category": {"type": "string"},
                "slug": {"type": "string"},
            },
        },
    },
    {
        "name": "momo_list_connector_activity",
        "description": "Browse synchronized Feishu messages/docs and Emails grouped by thread.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "since": {"type": "string"},
                "until": {"type": "string"},
                "connector": {"type": "string", "enum": ["all", "feishu", "email"]},
                "sender": {"type": "string"},
                "limit": {"type": "integer", "default": 25},
            },
        },
    },
    {
        "name": "momo_list_people_roster",
        "description": "Inspect confirmed voiceprints, recent collaborators, and people dossiers.",
        "inputSchema": {
            "type": "object",
            "properties": {"days": {"type": "integer", "default": 14}},
        },
    },
    {
        "name": "momo_phone_context",
        "description": "Read synced iPhone context. Pass kind='all' for visits/calendar/reminders, or explicitly kind='health' or kind='motion' for HealthKit/motion data.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "kind": {
                    "type": "string",
                    "enum": ["all", "visits", "calendar", "reminders", "motion", "health"],
                    "default": "all",
                },
                "after": {"type": "string", "description": "Optional pagination cursor for a single specific kind."},
            },
        },
    },
    {
        "name": "momo_recording_reference",
        "description": "Read transcript spans attached via a user-selected recording reference operation_id.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "operation_id": {"type": "string"},
                "offset": {"type": "integer", "default": 0},
                "limit": {"type": "integer", "default": 80},
            },
            "required": ["operation_id"],
        },
    },
    {
        "name": "momo_list_today_todos",
        "description": "List Today todos (work & life).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "day": {"type": "string"},
                "category": {"type": "string", "enum": ["all", "work", "life"]},
                "include_completed": {"type": "boolean", "default": True},
                "include_dismissed": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "momo_pim_read",
        "description": f"Read local Apple Calendar, Reminders, or Notes. Allowed ops: {', '.join(_PIM_READ_OPS)}.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": _PIM_READ_OPS},
                "args": {"type": "object", "default": {}},
            },
            "required": ["op"],
        },
    },
    {
        "name": "momo_web_search",
        "description": "Search the public web via MoMo host search engine.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "limit": {"type": "integer", "default": 6},
            },
            "required": ["query"],
        },
    },
    {
        "name": "momo_web_extract",
        "description": "Extract clean text from one or more public web URLs via MoMo host.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "urls": {"type": "array", "items": {"type": "string"}},
                "char_limit": {"type": "integer", "default": 6000},
            },
            "required": ["urls"],
        },
    },
    {
        "name": "momo_update_core_memory",
        "description": "Add, replace, or remove entries in USER.md or MEMORY.md via atomic host commit.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["add", "replace", "remove"]},
                "target": {"type": "string", "enum": ["memory", "user"]},
                "content": {"type": "string"},
                "old_text": {"type": "string"},
                "new_text": {"type": "string"},
            },
            "required": ["action", "target"],
        },
    },
    {
        "name": "momo_write_notebook",
        "description": "Write or append pure Markdown to a personal notebook under memories/.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "category": {"type": "string"},
                "slug": {"type": "string"},
                "title": {"type": "string"},
                "content": {"type": "string"},
                "mode": {"type": "string", "enum": ["replace", "append"], "default": "replace"},
            },
            "required": ["content"],
        },
    },
    {
        "name": "momo_move_notebook",
        "description": "Move or rename a personal memory notebook under memories/.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "to_path": {"type": "string"},
                "overwrite": {"type": "boolean", "default": False},
            },
            "required": ["path", "to_path"],
        },
    },
    {
        "name": "momo_remove_notebook",
        "description": "Remove a personal memory notebook under memories/.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "category": {"type": "string"},
                "slug": {"type": "string"},
            },
        },
    },
    {
        "name": "momo_relabel_speakers",
        "description": "Propose speaker relabeling on a recording (creates user consent proposal). Use scope='cluster' with from_speaker, or scope='selection' with explicit span_ids.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "source_id": {"type": "string"},
                "target_speaker": {"type": "string"},
                "from_speaker": {"type": "string"},
                "span_ids": {"type": "array", "items": {"type": "string"}},
                "scope": {"type": "string", "enum": ["cluster", "selection"], "default": "cluster"},
                "is_owner": {"type": "boolean", "default": False},
                "reason": {"type": "string"},
                "importance": {"type": "string", "enum": ["incidental", "recurring", "task"], "default": "incidental"},
                "benefit": {"type": "string"},
                "supporting_source_ids": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["source_id", "target_speaker", "reason"],
        },
    },
    {
        "name": "momo_manage_today_todo",
        "description": "Create, update, complete, dismiss, renew, or refresh Today todos.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "op": {
                    "type": "string",
                    "enum": [
                        "create_today_todo",
                        "update_today_todo",
                        "complete_today_todo",
                        "dismiss_today_todo",
                        "renew_today_todo",
                        "refresh_today_todos",
                    ],
                },
                "args": {"type": "object", "default": {}},
            },
            "required": ["op"],
        },
    },
    {
        "name": "momo_pim_write",
        "description": f"Modify local Apple Calendar, Reminders, or Notes. Allowed ops: {', '.join(_PIM_WRITE_OPS)}.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": _PIM_WRITE_OPS},
                "args": {"type": "object", "default": {}},
            },
            "required": ["op"],
        },
    },
]

_MEMORY_OP_MAP: dict[str, str] = {
    "momo_list_recordings": "list_recordings",
    "momo_read_recording": "read_recording",
    "momo_search_recordings": "search_recordings",
    "momo_search_memory": "search_memory",
    "momo_read_memory_evidence": "read_memory_evidence",
    "momo_list_notebooks": "list_memory_notebooks",
    "momo_read_notebook": "read_memory_notebook",
    "momo_list_connector_activity": "list_connector_activity",
    "momo_list_people_roster": "list_people_roster",
    "momo_phone_context": "phone_context",
    "momo_update_core_memory": "update_core_memory",
    "momo_write_notebook": "write_memory_notebook",
    "momo_move_notebook": "move_memory_notebook",
    "momo_remove_notebook": "remove_memory_notebook",
    "momo_relabel_speakers": "relabel_recording_speakers",
}


async def _execute_mcp_tool(gateway: Any, name: str, arguments: dict[str, Any]) -> Any:
    args = dict(arguments) if isinstance(arguments, dict) else {}
    if name == "momo_relabel_speakers":
        if args.get("from_speaker") and not args.get("scope") and not args.get("span_ids"):
            args["scope"] = "cluster"
    elif name == "momo_phone_context":
        # Support singular `kind` natively and gracefully normalize legacy `kinds` arrays if supplied.
        raw_kinds = args.pop("kinds", None)
        if not args.get("kind") and isinstance(raw_kinds, list):
            clean = [str(k).strip().lower() for k in raw_kinds if str(k).strip()]
            if len(clean) == 1:
                args["kind"] = clean[0]
            elif len(clean) > 1:
                merged: dict[str, Any] = {}
                for k in clean:
                    sub = await asyncio.to_thread(gateway._run_memory_tool_op, "phone_context", {"kind": k})
                    if isinstance(sub, dict):
                        merged.update(sub)
                return merged
    if name in _MEMORY_OP_MAP:
        return await asyncio.to_thread(gateway._run_memory_tool_op, _MEMORY_OP_MAP[name], args)

    if name == "momo_situation":
        import momo_cli

        ns = SimpleNamespace(hours=float(args.get("hours") or 24.0))
        return await asyncio.to_thread(momo_cli._cmd_situation, gateway.data, ns)

    if name == "momo_recording_reference":
        import momo_cli

        ns = SimpleNamespace(
            operation_id=str(args.get("operation_id") or "").strip(),
            offset=int(args.get("offset") or 0),
            limit=int(args.get("limit") or 80),
        )
        return await asyncio.to_thread(momo_cli._cmd_recording_reference, gateway.data, ns)

    if name == "momo_list_today_todos":
        return await gateway._run_today_todo_tool_op("list_today_todos", args)

    if name == "momo_manage_today_todo":
        op = str(args.get("op") or "").strip()
        if op not in {
            "create_today_todo",
            "update_today_todo",
            "complete_today_todo",
            "dismiss_today_todo",
            "renew_today_todo",
            "refresh_today_todos",
        }:
            raise ValueError(f"Unsupported today-todo op: {op!r}")
        sub_args = args.get("args") if isinstance(args.get("args"), dict) else {}
        return await gateway._run_today_todo_tool_op(op, sub_args)

    if name == "momo_pim_read":
        op = str(args.get("op") or "").strip()
        if op not in PIM_OPS or op in PIM_WRITE_OPS:
            raise PermissionError(f"PIM op '{op}' is not read-only")
        sub_args = args.get("args") if isinstance(args.get("args"), dict) else {}
        return await gateway.pim.call(op, sub_args)

    if name == "momo_pim_write":
        op = str(args.get("op") or "").strip()
        if op not in PIM_WRITE_OPS:
            raise PermissionError(f"Unsupported PIM write op '{op}'")
        sub_args = args.get("args") if isinstance(args.get("args"), dict) else {}
        return await gateway.pim.call(op, sub_args)

    if name == "momo_web_search":
        import momo_cli

        ns = SimpleNamespace(
            query=str(args.get("query") or "").strip(),
            limit=max(1, min(int(args.get("limit") or 6), 10)),
        )
        return await asyncio.to_thread(momo_cli._cmd_web_search, gateway.data, ns)

    if name == "momo_web_extract":
        import momo_cli

        raw_urls = args.get("urls")
        if isinstance(raw_urls, str):
            raw_urls = [raw_urls]
        urls = [str(u).strip() for u in (raw_urls or []) if str(u).strip()]
        ns = SimpleNamespace(
            urls=urls,
            char_limit=max(500, min(int(args.get("char_limit") or 6000), 24000)),
        )
        return await asyncio.to_thread(momo_cli._cmd_web_extract, gateway.data, ns)

    raise ValueError(f"Unknown MoMo MCP tool: {name}")


async def handle_mcp_jsonrpc(
    gateway: Any,
    body: dict[str, Any],
    *,
    read_only: bool = False,
) -> dict[str, Any] | None:
    """Process one JSON-RPC 2.0 MCP HTTP request with server-side capability scoping.

    When `read_only=True` (enforced via scoped capability token for triage/Dream sessions),
    `tools/list` exposes ONLY `MOMO_MCP_READONLY_TOOLS` and `tools/call` rejects any write or
    network tool server-side with JSON-RPC error `-32003` (defense in depth alongside ReadOnlyPolicy).
    """
    from .acp_client import MOMO_MCP_READONLY_TOOLS

    req_id = body.get("id")
    method = str(body.get("method") or "").strip()
    params = body.get("params") if isinstance(body.get("params"), dict) else {}

    if method.startswith("notifications/"):
        return None

    if method == "server/discover":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "momo-host-mcp", "version": "1.0.0"},
            },
        }

    if method == "tools/list":
        specs = (
            [s for s in MOMO_MCP_TOOL_SPECS if s["name"] in MOMO_MCP_READONLY_TOOLS]
            if read_only
            else MOMO_MCP_TOOL_SPECS
        )
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": specs}}

    if method == "tools/call":
        tool_name = str(params.get("name") or "").strip()
        tool_args = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
        if read_only and tool_name not in MOMO_MCP_READONLY_TOOLS:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {
                    "code": -32003,
                    "message": f"Tool '{tool_name}' is forbidden on read-only MCP capability token",
                },
            }
        try:
            res = await _execute_mcp_tool(gateway, tool_name, tool_args)
            text = json.dumps(res, ensure_ascii=False)
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": text[:32000]}],
                    "isError": False,
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps({"error": str(exc)}, ensure_ascii=False)}],
                    "isError": True,
                },
            }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }
