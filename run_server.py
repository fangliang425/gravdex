"""Zero-dependency Python stdio MCP server bridging Antigravity to local Codex."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import sys
import threading
import time
from typing import Any

from codex_mcp import CodexAppServerClient, LiveCommandServer, __version__
from codex_mcp.job_store import run_wait_cli
from codex_mcp.live_server import live_disabled, open_in_browser, resolve_live_port


SERVER_INFO = {"name": "codex-mcp", "version": __version__}

CARD_URI = "ui://codex/card.html"
SIDEBAR_URI = "ui://codex/sidebar.html"
DASHBOARD_URI = "ui://codex/dashboard.html"
MIME_MCP_APP = "text/html;profile=mcp-app"
UI_DIST_DIR = Path(__file__).resolve().parent / "ui" / "dist"
MAX_STRUCTURED_BYTES = 512 * 1024

RESOURCES: list[dict[str, Any]] = [
    {
        "uri": CARD_URI,
        "name": "Codex Live Task Card",
        "description": "Self-updating inline task card with live progress, step stream, cancel button, and final diff/summary.",
        "mimeType": MIME_MCP_APP,
        "_meta": {"ui": {"prefersBorder": False}},
    },
    {
        "uri": SIDEBAR_URI,
        "name": "Codex Execution Status",
        "description": "Minimalist right-pane execution monitor showing live 7-state morphing particle orb, progress, and step checklist.",
        "mimeType": MIME_MCP_APP,
        "_meta": {"ui": {"prefersBorder": False}},
    },
    {
        "uri": DASHBOARD_URI,
        "name": "Codex Monitor",
        "description": "Full global dashboard for local official Codex quota (5h/weekly), token telemetry, 7-day trends, history, and threads.",
        "mimeType": MIME_MCP_APP,
        "_meta": {"ui": {"prefersBorder": False}},
    },
]

_CARD_META = {"ui": {"resourceUri": CARD_URI}}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "codex_list_models",
        "description": (
            "List locally available OpenAI Codex models, supported reasoning efforts, "
            "configured default model/effort, and detected codex binary path."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
    },
    {
        "name": "codex_ask",
        "description": (
            "Ask local Codex a read-only question, architectural second opinion, "
            "root-cause diagnosis, or code review. Always returns the exact Codex model "
            "and reasoning effort used, plus thread_id for follow-up turns."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string", "minLength": 1},
                "model": {"type": "string", "description": "Optional Codex model id (e.g. gpt-6.2-sol, gpt-6.2-astra)."},
                "reasoning_effort": {
                    "type": "string",
                    "enum": ["low", "medium", "high", "xhigh", "max", "ultra"],
                    "description": "Optional reasoning effort level.",
                },
                "thread_id": {"type": "string", "description": "Optional existing thread_id for multi-turn follow-up."},
                "cwd": {"type": "string", "description": "Optional working directory for read-only inspection."},
                "timeout_sec": {"type": "number", "minimum": 10, "maximum": 3600, "default": 600, "description": "Idle timeout in seconds (auto-extends while Codex emits progress events)."},
            },
            "required": ["prompt"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": True,
        },
        "_meta": _CARD_META,
    },
    {
        "name": "codex_run_task",
        "description": (
            "Delegate a coding task to local Codex sequentially in the given workspace cwd "
            "(defaults to sandbox='workspace-write'). Returns the exact Codex model and "
            "reasoning effort used, thread_id, summary text, changed_files, and diff_stat."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string", "minLength": 1},
                "cwd": {"type": "string", "minLength": 1, "description": "Target workspace directory path."},
                "model": {"type": "string", "description": "Optional Codex model id."},
                "reasoning_effort": {
                    "type": "string",
                    "enum": ["low", "medium", "high", "xhigh", "max", "ultra"],
                    "description": "Optional reasoning effort level.",
                },
                "sandbox": {
                    "type": "string",
                    "enum": ["workspace-write", "read-only"],
                    "default": "workspace-write",
                },
                "thread_id": {"type": "string", "description": "Optional existing thread_id for rework/follow-up."},
                "timeout_sec": {"type": "number", "minimum": 10, "maximum": 3600, "default": 900, "description": "Idle timeout in seconds (auto-extends while Codex emits progress events)."},
            },
            "required": ["prompt", "cwd"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": False,
            "openWorldHint": True,
        },
        "_meta": _CARD_META,
    },
    {
        "name": "codex_start_task",
        "description": (
            "Start a long-running local Codex coding task asynchronously in the background. "
            "Returns job_id, a zero-polling wait_command (`run_server.py --wait <job_id>`), "
            "and a self-updating live inline card."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string", "minLength": 1},
                "cwd": {"type": "string", "minLength": 1},
                "model": {"type": "string"},
                "reasoning_effort": {
                    "type": "string",
                    "enum": ["low", "medium", "high", "xhigh", "max", "ultra"],
                },
                "sandbox": {
                    "type": "string",
                    "enum": ["workspace-write", "read-only"],
                    "default": "workspace-write",
                },
                "thread_id": {"type": "string"},
                "timeout_sec": {"type": "number", "minimum": 10, "maximum": 7200, "default": 1800, "description": "Idle timeout in seconds (auto-extends while Codex emits progress events)."},
            },
            "required": ["prompt", "cwd"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": False,
            "openWorldHint": True,
        },
        "_meta": _CARD_META,
    },
    {
        "name": "codex_task_status",
        "description": "Check the status, active Codex model/effort, fine-grained progress steps, or final result of an async job.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "job_id": {"type": "string", "minLength": 1},
            },
            "required": ["job_id"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": _CARD_META,
    },
    {
        "name": "codex_wait_task",
        "description": (
            "Zero-polling event wait for an async Codex job (up to max_wait_sec, default 120s). "
            "Wakes immediately when the job finishes; for longer jobs run wait_command in background shell."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "job_id": {"type": "string", "minLength": 1},
                "max_wait_sec": {"type": "number", "minimum": 1, "maximum": 300, "default": 120},
            },
            "required": ["job_id"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": _CARD_META,
    },
    {
        "name": "codex_list_jobs",
        "description": "List running and recent persisted async Codex jobs with model, phase, elapsed time, and summary.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "default": 20},
            },
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
    },
    {
        "name": "codex_cancel_task",
        "description": "Cancel a running async Codex background job.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "job_id": {"type": "string", "minLength": 1},
            },
            "required": ["job_id"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": True,
            "openWorldHint": False,
        },
    },
    {
        "name": "codex_manage_threads",
        "description": "List active Codex threads, close a tracked thread, or reset the persistent app-server process.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["list", "close", "reset"]},
                "thread_id": {"type": "string"},
            },
            "required": ["action"],
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": False,
            "openWorldHint": False,
        },
    },
    {
        "name": "codex_open_live_app",
        "description": (
            "Ensure the standalone localhost Codex Live Command Center (HTTP + SSE real-time console) is running "
            "and return its URL (optionally opening it in the default browser)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "open_browser": {"type": "boolean", "default": False},
            },
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
    },
    {
        "name": "codex_open_monitor",
        "description": "Open the full global Codex Monitor dashboard showing 5h/weekly quota, model usage, tokens, 7-day trends, and call history.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 60},
            },
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": {
            "ui": {"resourceUri": DASHBOARD_URI},
            "com.google.antigravity/ui": {
                "entrypoints": [
                    {"type": "global", "title": "Codex Monitor"},
                ]
            },
        },
    },
    {
        "name": "codex_open_status",
        "description": "Open the minimalist right-pane Codex execution status monitor showing only live task progress and steps.",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": {
            "ui": {"resourceUri": SIDEBAR_URI},
            "com.google.antigravity/ui": {
                "entrypoints": [
                    {"type": "aux_pane", "title": "Codex Status"},
                ]
            },
        },
    },
    {
        "name": "codex_get_telemetry",
        "description": "App-only tool: fetch current Codex active calls, summary stats, and call history.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 60},
            },
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": {"ui": {"visibility": ["app"]}},
    },
    {
        "name": "codex_clear_telemetry",
        "description": "App-only tool: clear persisted Codex call telemetry history.",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": False,
            "destructiveHint": True,
            "openWorldHint": False,
        },
        "_meta": {"ui": {"visibility": ["app"]}},
    },
    {
        "name": "codex_app_health",
        "description": "App-only tool: inspect official local Codex protocol health, auth mode, binary path, and UI bundle status.",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": {"ui": {"visibility": ["app"]}},
    },
    {
        "name": "codex_app_quota",
        "description": "App-only tool: fetch official 5-hour and weekly Codex subscription rate limits via account/rateLimits/read.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "force": {"type": "boolean", "default": False},
            },
            "additionalProperties": False,
        },
        "annotations": {
            "readOnlyHint": True,
            "destructiveHint": False,
            "openWorldHint": False,
        },
        "_meta": {"ui": {"visibility": ["app"]}},
    },
]

for public_name, app_name in (
    ("codex_list_models", "codex_app_models"),
    ("codex_manage_threads", "codex_app_threads"),
):
    public_tool = next(tool for tool in TOOLS if tool["name"] == public_name)
    TOOLS.append({**public_tool, "name": app_name, "_meta": {"ui": {"visibility": ["app"]}}})


_STDOUT_LOCK = threading.Lock()


def _write_stdout(message: dict[str, Any]) -> None:
    payload = (json.dumps(message, ensure_ascii=False) + "\n").encode("utf-8")
    with _STDOUT_LOCK:
        sys.stdout.buffer.write(payload)
        sys.stdout.buffer.flush()


def _bound_structured_content(data: dict[str, Any]) -> dict[str, Any]:
    encoded = json.dumps(data, ensure_ascii=False).encode("utf-8")
    if len(encoded) <= MAX_STRUCTURED_BYTES:
        return data
    bounded = dict(data)
    if isinstance(bounded.get("text"), str) and len(bounded["text"]) > 8000:
        bounded["text"] = bounded["text"][:8000] + "\n...[truncated for UI]"
    if isinstance(bounded.get("diff_stat"), str) and len(bounded["diff_stat"]) > 4000:
        bounded["diff_stat"] = bounded["diff_stat"][:4000] + "\n...[truncated]"
    return bounded


def _format_tool_output(tool_name: str, data: dict[str, Any]) -> str:
    if tool_name in {"codex_list_models", "codex_app_models"}:
        header = (
            f"[Codex Default Model: {data.get('configured_default_model') or 'unknown'} | "
            f"Default Reasoning: {data.get('configured_default_reasoning_effort') or 'unknown'} | "
            f"Binary: {data.get('codex_exe')}]"
        )
    elif tool_name in {"codex_manage_threads", "codex_app_threads"}:
        header = f"[Codex Threads Action: {data.get('action')}]"
    elif tool_name == "codex_list_jobs":
        header = f"[Codex Jobs | Total: {data.get('count', 0)} | Running: {data.get('running_count', 0)}]"
    elif tool_name == "codex_open_live_app":
        header = f"[Codex Live Command Center | URL: {data.get('live_url')}]"
    elif tool_name in {"codex_open_monitor", "codex_open_status", "codex_get_telemetry"}:
        stats = data.get("stats") or {}
        active = data.get("active_calls") or []
        header = (
            f"[Codex Monitor | Active: {len(active)} | "
            f"Today: {stats.get('today_calls', 0)} | Total: {stats.get('total_calls', 0)} | "
            f"Tokens: {stats.get('total_tokens', 0)}]"
        )
    elif tool_name == "codex_clear_telemetry":
        header = "[Codex Telemetry Cleared]"
    elif tool_name == "codex_app_health":
        status = "OK" if data.get("ok") else "DEGRADED"
        header = f"[Codex Health: {status} | Protocol: {data.get('protocol') or 'official'} | Auth: {data.get('auth_mode') or 'unknown'}]"
    elif tool_name == "codex_app_quota":
        p = (data.get("primary") or {}).get("remaining_percent")
        s = (data.get("secondary") or {}).get("remaining_percent")
        header = f"[Codex Quota | 5h Remaining: {p}% | Weekly Remaining: {s}%]"
    else:
        model = data.get("model") or "unknown"
        effort = data.get("reasoning_effort") or "unknown"
        tier = data.get("service_tier")
        sandbox = data.get("sandbox") or "unknown"
        thread_id = data.get("thread_id") or "pending"
        tier_part = f" | Tier: {tier}" if tier else ""
        header = f"[Codex Model: {model} | Reasoning: {effort}{tier_part} | Sandbox: {sandbox} | Thread: {thread_id}]"

    compact = {k: v for k, v in data.items() if k != "steps"}
    return f"{header}\n{json.dumps(compact, ensure_ascii=False, separators=(',', ':'))}"


def _read_ui_resource(uri: str) -> str:
    uri_map = {
        CARD_URI: UI_DIST_DIR / "card.html",
        SIDEBAR_URI: UI_DIST_DIR / "sidebar.html",
        DASHBOARD_URI: UI_DIST_DIR / "dashboard.html",
    }
    target = uri_map.get(uri)
    if target is None:
        raise LookupError(f"Unknown UI resource: {uri}")
    if not target.is_file():
        raise FileNotFoundError(
            f"UI bundle not found at {target}. Run `npm run build` in {UI_DIST_DIR.parent}."
        )
    return target.read_text(encoding="utf-8")


def _require_str(args: dict[str, Any], key: str) -> str:
    val = args.get(key)
    if not isinstance(val, str) or not val.strip():
        raise ValueError(f"Parameter '{key}' must be a non-empty string.")
    return val


def _optional_timeout(args: dict[str, Any], maximum: float) -> float | None:
    raw = args.get("timeout_sec")
    if raw is None:
        return None
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        raise ValueError("Parameter 'timeout_sec' must be a number.")
    if raw < 10 or raw > maximum:
        raise ValueError(f"Parameter 'timeout_sec' must be between 10 and {int(maximum)}.")
    return float(raw)


def _ensure_live_server(client: CodexAppServerClient) -> str | None:
    if live_disabled():
        return None
    if client._live_server is not None and client._live_server.is_running():
        client.live_url = client._live_server.url
        return client.live_url
    try:
        live = LiveCommandServer(client, port=resolve_live_port())
        url = live.start(allow_fallback_port=True)
        client._live_server = live
        client.live_url = url
        return url
    except OSError:
        return None


def _call_tool(client: CodexAppServerClient, name: str, args: dict[str, Any]) -> dict[str, Any]:
    if name in {"codex_list_models", "codex_app_models"}:
        return client.list_models()
    if name == "codex_ask":
        return client.ask(
            prompt=_require_str(args, "prompt"),
            model=args.get("model"),
            reasoning_effort=args.get("reasoning_effort"),
            thread_id=args.get("thread_id"),
            cwd=args.get("cwd"),
            timeout_sec=_optional_timeout(args, 3600),
        )
    if name == "codex_run_task":
        return client.run_task(
            prompt=_require_str(args, "prompt"),
            cwd=_require_str(args, "cwd"),
            model=args.get("model"),
            reasoning_effort=args.get("reasoning_effort"),
            sandbox=args.get("sandbox", "workspace-write"),
            thread_id=args.get("thread_id"),
            timeout_sec=_optional_timeout(args, 3600),
        )
    if name == "codex_start_task":
        return client.start_task(
            prompt=_require_str(args, "prompt"),
            cwd=_require_str(args, "cwd"),
            model=args.get("model"),
            reasoning_effort=args.get("reasoning_effort"),
            sandbox=args.get("sandbox", "workspace-write"),
            thread_id=args.get("thread_id"),
            timeout_sec=_optional_timeout(args, 7200),
        )
    if name == "codex_task_status":
        return client.task_status(job_id=_require_str(args, "job_id"))
    if name == "codex_wait_task":
        raw_wait = args.get("max_wait_sec", 120)
        if isinstance(raw_wait, bool) or not isinstance(raw_wait, (int, float)) or raw_wait < 1 or raw_wait > 300:
            raise ValueError("Parameter 'max_wait_sec' must be a number between 1 and 300.")
        return client.wait_task(job_id=_require_str(args, "job_id"), max_wait_sec=float(raw_wait))
    if name == "codex_list_jobs":
        raw_limit = args.get("limit", 20)
        if isinstance(raw_limit, bool) or not isinstance(raw_limit, int) or raw_limit < 1 or raw_limit > 100:
            raise ValueError("Parameter 'limit' must be an integer between 1 and 100.")
        jobs = client.list_jobs(limit=raw_limit)
        running = sum(1 for j in jobs if j.get("status") == "running")
        return {
            "count": len(jobs),
            "running_count": running,
            "live_url": client.live_url,
            "jobs": jobs,
        }
    if name == "codex_cancel_task":
        return client.cancel_task(job_id=_require_str(args, "job_id"))
    if name in {"codex_manage_threads", "codex_app_threads"}:
        return client.manage_threads(
            action=_require_str(args, "action"),
            thread_id=args.get("thread_id"),
        )
    if name == "codex_open_live_app":
        url = _ensure_live_server(client)
        opened = bool(url and args.get("open_browser") and open_in_browser(url))
        jobs = client.list_jobs(limit=20)
        return {
            "live_url": url,
            "opened_browser": opened,
            "running_count": sum(1 for j in jobs if j.get("status") == "running"),
            "total_jobs": len(jobs),
        }
    if name in {"codex_open_monitor", "codex_open_status", "codex_get_telemetry"}:
        raw_limit = args.get("limit")
        if raw_limit is None:
            limit = 60
        elif isinstance(raw_limit, bool) or not isinstance(raw_limit, int) or raw_limit < 1 or raw_limit > 200:
            raise ValueError("Parameter 'limit' must be an integer between 1 and 200.")
        else:
            limit = raw_limit
        return client.get_telemetry(limit=limit)
    if name == "codex_clear_telemetry":
        return client.clear_telemetry()
    if name == "codex_app_health":
        return client.run_doctor()
    if name == "codex_app_quota":
        return client.get_rate_limits(force=bool(args.get("force", False)))
    raise LookupError(f"Unknown tool: {name}")


def handle_message(client: CodexAppServerClient, message: dict[str, Any]) -> dict[str, Any]:
    method = message.get("method")
    params = message.get("params") or {}

    if method == "initialize":
        return {
            "protocolVersion": params.get("protocolVersion", "2025-03-26"),
            "capabilities": {"tools": {}, "resources": {}},
            "serverInfo": SERVER_INFO,
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "resources/list":
        return {"resources": RESOURCES}
    if method == "resources/read":
        uri = params.get("uri")
        if not isinstance(uri, str) or not uri:
            raise ValueError("Invalid resources/read uri.")
        html = _read_ui_resource(uri)
        return {
            "contents": [
                {
                    "uri": uri,
                    "mimeType": MIME_MCP_APP,
                    "text": html,
                    "_meta": {"ui": {"prefersBorder": False}},
                }
            ]
        }
    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if not isinstance(name, str) or not isinstance(args, dict):
            raise ValueError("Invalid tools/call parameters.")
        try:
            data = _call_tool(client, name, args)
            return {
                "content": [{"type": "text", "text": _format_tool_output(name, data)}],
                "structuredContent": _bound_structured_content(data),
            }
        except (RuntimeError, ValueError, FileNotFoundError) as exc:
            return {"isError": True, "content": [{"type": "text", "text": str(exc)}]}

    raise LookupError(f"Unknown MCP method: {method}")


def _dispatch_request(client: CodexAppServerClient, message: dict[str, Any]) -> None:
    reply: dict[str, Any] = {"jsonrpc": "2.0", "id": message["id"]}
    try:
        reply["result"] = handle_message(client, message)
    except LookupError as exc:
        reply["error"] = {"code": -32601, "message": str(exc)}
    except ValueError as exc:
        reply["error"] = {"code": -32602, "message": str(exc)}
    except Exception as exc:
        reply["error"] = {"code": -32603, "message": f"CodexMCP internal error: {exc}"}
    _write_stdout(reply)


def main(argv: list[str] | None = None) -> int:
    args_list = sys.argv[1:] if argv is None else argv

    if "--wait" in args_list:
        parser = argparse.ArgumentParser(prog="run_server.py")
        parser.add_argument("--wait", required=True, metavar="JOB_ID")
        parser.add_argument("--timeout", type=float, default=3600.0)
        parser.add_argument("--interval", type=float, default=0.3)
        parsed = parser.parse_args(args_list)
        return run_wait_cli(parsed.wait, timeout_sec=parsed.timeout, poll_interval_sec=parsed.interval)

    client = CodexAppServerClient()

    if "--doctor" in args_list:
        report = client.run_doctor()
        print(json.dumps(report, indent=2, ensure_ascii=False))
        return 0 if report["ok"] else 1

    if "--live" in args_list:
        import signal

        parser = argparse.ArgumentParser(prog="run_server.py")
        parser.add_argument("--live", action="store_true")
        parser.add_argument("--port", type=int, default=resolve_live_port())
        parser.add_argument("--open", action="store_true", dest="open_browser")
        parsed = parser.parse_args(args_list)
        client._server_mode = "standalone_live"
        client._host_name_cache = None
        live = LiveCommandServer(client, port=parsed.port)
        url = live.start(allow_fallback_port=False)
        client._live_server = live
        client.live_url = url
        stop_ev = threading.Event()

        def _handle_term(_signum: int, _frame: Any) -> None:
            stop_ev.set()

        signal.signal(signal.SIGTERM, _handle_term)
        signal.signal(signal.SIGINT, _handle_term)
        print(f"Gravdex unified MCP + Control Plane running at {url} (MCP: {url}/mcp)", flush=True)
        if parsed.open_browser:
            open_in_browser(url)
        try:
            while not stop_ev.is_set():
                stop_ev.wait(timeout=1.0)
        finally:
            client.shutdown()
        return 0

    _ensure_live_server(client)

    with ThreadPoolExecutor(max_workers=6, thread_name_prefix="mcp-worker") as pool:
        for raw_line in sys.stdin.buffer:
            line = raw_line.strip()
            if not line:
                continue
            try:
                message = json.loads(line.decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                _write_stdout(
                    {
                        "jsonrpc": "2.0",
                        "id": None,
                        "error": {"code": -32700, "message": "Invalid JSON."},
                    }
                )
                continue

            if not isinstance(message, dict) or "id" not in message:
                continue

            if message.get("method") == "tools/call":
                pool.submit(_dispatch_request, client, message)
            else:
                _dispatch_request(client, message)
    return 0


if __name__ == "__main__":
    sys.exit(main())
