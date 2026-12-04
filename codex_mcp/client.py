"""Persistent official OpenAI Codex app-server client."""

from __future__ import annotations

import atexit
from collections import deque
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import datetime
import json
import os
from pathlib import Path
import platform
from queue import Empty, Queue
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
import uuid

from codex_mcp.__version__ import __version__
from codex_mcp.bindings import SessionBindingStore
from codex_mcp.discovery import find_codex_exe, read_codex_defaults
from codex_mcp.git_audit import compute_git_delta, get_git_status_map
from codex_mcp.job_store import JobStore, MAX_STEP_HISTORY, TERMINAL_STATUSES
from codex_mcp.policy import apply_policy
from codex_mcp.telemetry import TelemetryStore, _normalize_token_usage


_ITEM_LABELS = {
    "commandExecution": "command execution",
    "fileChange": "file changes",
    "reasoning": "reasoning",
    "agentMessage": "agent message",
    "mcpToolCall": "MCP tool call",
    "dynamicToolCall": "dynamic tool call",
    "webSearch": "web search",
    "plan": "plan",
    "contextCompaction": "context compaction",
}

_PROJECT_ROOT = Path(__file__).resolve().parent.parent

_SECRET_RE = re.compile(
    r"(?i)("
    r"(?:bearer|token|api[_-]?key|secret|password|passwd|authorization|signature)\s*[:=]\s*[^\s\"'&;,]+"
    r"|sk-[a-z0-9_-]{12,}"
    r"|gh[pousr]_[a-z0-9_]{16,}"
    r")"
)


def _redact_sensitive(text: str) -> str:
    if not text:
        return ""
    return _SECRET_RE.sub(lambda m: m.group(0).split("=")[0].split(":")[0] + "=***" if ("=" in m.group(0) or ":" in m.group(0)) else "***", text)


def _compact_cmd(raw_cmd: Any) -> str:
    if isinstance(raw_cmd, list):
        cmd_str = " ".join(str(x) for x in raw_cmd if x is not None)
    elif isinstance(raw_cmd, str):
        cmd_str = raw_cmd
    else:
        return ""
    cmd_str = " ".join(cmd_str.strip().split())
    # Unwrap common `zsh -lc "..."` / `bash -lc "..."` wrappers so the actual command shines.
    for prefix in ("/bin/zsh -lc ", "zsh -lc ", "/bin/bash -lc ", "bash -lc ", "sh -c "):
        if cmd_str.startswith(prefix):
            inner = cmd_str[len(prefix) :].strip()
            if len(inner) >= 2 and inner[0] == inner[-1] and inner[0] in {"'", '"'}:
                inner = inner[1:-1]
            cmd_str = inner.strip()
            break
    cmd_str = _redact_sensitive(cmd_str)
    return cmd_str[:110] + ("…" if len(cmd_str) > 110 else "")


def _extract_file_paths(item: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    for key in ("changes", "files", "edits"):
        val = item.get(key)
        if isinstance(val, list):
            for entry in val:
                if isinstance(entry, str) and entry:
                    paths.append(entry)
                elif isinstance(entry, dict):
                    p = entry.get("path") or entry.get("file") or entry.get("filename")
                    if isinstance(p, str) and p:
                        paths.append(p)
        elif isinstance(val, dict):
            paths.extend(str(k) for k in val.keys() if k)
    single = item.get("path") or item.get("file")
    if isinstance(single, str) and single:
        paths.append(single)
    deduped: list[str] = []
    seen: set[str] = set()
    for p in paths:
        name = Path(p).name or p
        if name not in seen:
            seen.add(name)
            deduped.append(name)
    return deduped


def _describe_item(kind: str, item: dict[str, Any], completed: bool) -> str:
    base = f"{'Completed' if completed else 'Started'} {_ITEM_LABELS.get(kind, kind)}"
    if kind == "commandExecution":
        cmd = _compact_cmd(item.get("command") or item.get("cmd") or item.get("parsedCmd"))
        if cmd:
            exit_code = item.get("exitCode")
            if completed and exit_code is not None:
                return f"Done ({exit_code}): {cmd}"
            return f"{'Done' if completed else 'Run'}: {cmd}"
        return base
    if kind == "fileChange":
        names = _extract_file_paths(item)
        if names:
            shown = ", ".join(names[:2])
            more = f" (+{len(names) - 2})" if len(names) > 2 else ""
            return f"{'Edited' if completed else 'Editing'}: {shown}{more}"
        return base
    if kind == "webSearch":
        q = _redact_sensitive(str(item.get("query") or "")).strip()
        if q:
            return f"{'Searched' if completed else 'Searching'}: {q[:80]}"
        return base
    if kind == "mcpToolCall":
        tool = item.get("tool") or item.get("name")
        if isinstance(tool, str) and tool:
            return f"{'Done MCP' if completed else 'MCP'}: {tool}"
        return base
    return base


def _resolve_phase(status: str, steps: list[dict[str, Any]]) -> str:
    if status in {"completed", "failed", "cancelled", "interrupted", "orphaned"}:
        return "completed" if status == "completed" else "failed"
    if not steps:
        return "connecting"
    kind = str(steps[-1].get("kind") or "")
    if kind == "fileChange":
        return "coding"
    if kind in {"commandExecution", "mcpToolCall", "dynamicToolCall", "webSearch"}:
        return "executing"
    return "thinking"


def _build_wait_command(job_id: str) -> str:
    server_py = str(_PROJECT_ROOT / "run_server.py")
    py_exe = sys.executable or "python3"
    return f"{shlex.quote(py_exe)} {shlex.quote(server_py)} --wait {shlex.quote(job_id)}"


def _resolve_timeout(explicit: float | None, fallback: float) -> float:
    if explicit is not None:
        return max(10.0, float(explicit))
    raw = os.environ.get("CODEX_DEFAULT_TIMEOUT_SEC", "").strip()
    if raw:
        try:
            parsed = float(raw)
            if parsed >= 10.0:
                return parsed
        except ValueError:
            pass
    return fallback


_PROC_METRICS_LOCK = threading.Lock()
_PROC_METRICS_CACHE: dict[int, tuple[float, dict[str, Any]]] = {}


def _probe_process_metrics(pid: int | None) -> dict[str, Any]:
    """Return lightweight cached {rss_mb, cpu_percent, ppid, comm} for a PID on POSIX."""
    if not pid or pid <= 0:
        return {"rss_mb": None, "cpu_percent": None, "ppid": None, "comm": None}
    now = time.monotonic()
    with _PROC_METRICS_LOCK:
        cached = _PROC_METRICS_CACHE.get(pid)
        if cached is not None and (now - cached[0]) < 2.0:
            return dict(cached[1])
    result: dict[str, Any] = {"rss_mb": None, "cpu_percent": None, "ppid": None, "comm": None}
    if os.name == "posix":
        try:
            proc = subprocess.run(
                ["ps", "-o", "rss=,%cpu=,ppid=,comm=", "-p", str(pid)],
                capture_output=True,
                text=True,
                timeout=1.5,
                check=False,
            )
            line = (proc.stdout or "").strip()
            if proc.returncode == 0 and line:
                parts = line.split(None, 3)
                if len(parts) >= 3:
                    result["rss_mb"] = round(int(parts[0]) / 1024.0, 1)
                    result["cpu_percent"] = round(float(parts[1]), 1)
                    result["ppid"] = int(parts[2])
                if len(parts) >= 4:
                    result["comm"] = parts[3].strip()
        except Exception:
            pass
    with _PROC_METRICS_LOCK:
        _PROC_METRICS_CACHE[pid] = (now, dict(result))
    return result


def _detect_host_name(server_mode: str) -> str:
    explicit = os.environ.get("GRAVDEX_HOST_NAME", "").strip()
    if explicit:
        return explicit
    if server_mode == "standalone_live":
        return "Gravdex"
    if os.name != "posix":
        return "MCP Host"
    cur = os.getppid()
    seen: set[int] = set()
    first_name: str | None = None
    for _ in range(6):
        if cur <= 1 or cur in seen:
            break
        seen.add(cur)
        info = _probe_process_metrics(cur)
        comm = str(info.get("comm") or "").strip()
        low = comm.lower()
        if comm and first_name is None:
            first_name = Path(comm).name
        if "antigravity" in low or "language_server" in low:
            return "Antigravity"
        if "cursor" in low:
            return "Cursor"
        if "claude" in low:
            return "Claude Code"
        if "code" in low and "codex" not in low:
            return "VS Code"
        nxt = info.get("ppid")
        if not isinstance(nxt, int):
            break
        cur = nxt
    return first_name or "MCP Host"


def _looks_like_needs_input(text: str) -> bool:
    s = (text or "").strip()
    if not s:
        return False
    tail = s[-280:]
    if "?" in tail or "？" in tail:
        return any(
            k in tail.lower()
            for k in ("请确认", "是否", "需要你", "哪个", "confirm", "which ", "would you", "should i", "clarif")
        )
    return False


class _PendingRequest:
    def __init__(self) -> None:
        self.event = threading.Event()
        self.response: dict[str, Any] | None = None


class CodexAppServerClient:
    """Thread-safe persistent wrapper around official `codex app-server --stdio`."""

    def __init__(self, codex_exe: str | None = None, *, jobs_dir: Path | None = None) -> None:
        self._explicit_exe = codex_exe
        self._resolved_exe: str | None = None
        self._proc: subprocess.Popen[str] | None = None
        self._lifecycle_lock = threading.Lock()
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._next_id = 1
        self._pending: dict[int, _PendingRequest] = {}
        self._thread_queues: dict[str, Queue[dict[str, Any] | None]] = {}
        self._threads: dict[str, dict[str, Any]] = {}
        self._thread_locks: dict[str, threading.Lock] = {}
        self._thread_lock_users: dict[str, int] = {}
        self._active_writers: dict[str, dict[str, Any]] = {}
        self._stderr_tail: deque[str] = deque(maxlen=60)
        self._diag_logs: deque[dict[str, Any]] = deque(maxlen=160)
        self._stderr_thread: threading.Thread | None = None
        self._started_at_ts: float = time.time()
        self._started_at_iso: str = datetime.now().astimezone().isoformat(timespec="seconds")
        self._proc_started_at_ts: float | None = None
        self._proc_last_exit_code: int | None = None
        self._server_mode: str = "mcp_stdio"
        self._host_name_cache: str | None = None
        self._codex_threads_cache: tuple[float, list[dict[str, Any]]] | None = None
        self._jobs: dict[str, dict[str, Any]] = {}
        self._job_events: dict[str, threading.Event] = {}
        self._user_agent: str | None = None
        self._account: dict[str, Any] = {}
        self._ask_cwd: str | None = None
        self._quota_cache: tuple[float, dict[str, Any]] | None = None
        self._quota_refreshing = False
        self.telemetry = TelemetryStore()
        self.job_store = JobStore(jobs_dir)
        self.bindings = SessionBindingStore()
        self.live_url: str | None = None
        self._live_server: Any = None
        self._quota_cache_path = self.telemetry.path.parent / "codex-mcp-quota-cache.json"
        self._load_quota_disk_cache()
        self._record_diag("mcp", "info", f"Gravdex MCP server v{__version__} initialized (pid={os.getpid()})")
        atexit.register(self.shutdown)

    @property
    def codex_exe(self) -> str:
        if not self._resolved_exe or not os.path.isfile(self._resolved_exe):
            self._resolved_exe = find_codex_exe(self._explicit_exe)
        return self._resolved_exe

    def _get_ask_cwd(self) -> str:
        if self._ask_cwd and os.path.isdir(self._ask_cwd):
            return self._ask_cwd
        self._ask_cwd = tempfile.mkdtemp(prefix="codex-mcp-ask-")
        return self._ask_cwd

    def _allow_api_key(self) -> bool:
        return os.environ.get("CODEX_ALLOW_API_KEY", "").strip().lower() in {"1", "true", "yes"}

    def _build_env(self) -> dict[str, str]:
        if self._allow_api_key():
            return dict(os.environ)
        return {
            k: v
            for k, v in os.environ.items()
            if k.upper() not in {"OPENAI_API_KEY", "CODEX_API_KEY"}
        }

    def _send_json(self, payload: dict[str, Any]) -> None:
        line = json.dumps(payload, ensure_ascii=True)
        with self._write_lock:
            proc = self._proc
            if proc is None or proc.stdin is None or proc.poll() is not None:
                raise self._app_server_error("Codex app-server process is not running.")
            try:
                proc.stdin.write(line + "\n")
                proc.stdin.flush()
            except (OSError, ValueError) as exc:
                raise self._app_server_error("Codex app-server connection closed while writing.") from exc

    def _app_server_error(self, message: str, stderr_tail: deque[str] | None = None) -> RuntimeError:
        with self._state_lock:
            tail = "\n".join(self._stderr_tail if stderr_tail is None else stderr_tail)
        if tail:
            message += f"\nCodex app-server stderr:\n{tail}"
        return RuntimeError(message)

    def _record_diag(self, source: str, level: str, message: str) -> None:
        clean = _redact_sensitive(str(message or "").strip())
        if not clean:
            return
        entry = {
            "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
            "ts_ms": int(time.time() * 1000),
            "source": source,
            "level": level,
            "message": clean[:400],
        }
        with self._state_lock:
            self._diag_logs.append(entry)

    def clear_diag_logs(self) -> dict[str, Any]:
        with self._state_lock:
            count = len(self._diag_logs)
            self._diag_logs.clear()
        self._record_diag("mcp", "info", "Diagnostic logs cleared by user.")
        return {"cleared": count}

    def _read_stderr(self, proc: subprocess.Popen[str], tail: deque[str]) -> None:
        assert proc.stderr is not None
        with proc.stderr:
            for line in proc.stderr:
                cleaned = line.rstrip()
                with self._state_lock:
                    tail.append(cleaned)
                if cleaned.strip():
                    low = cleaned.lower()
                    lvl = "error" if ("error" in low or "panic" in low or "fatal" in low) else "warn" if "warn" in low else "stderr"
                    self._record_diag("codex_stderr", lvl, cleaned)

    def _reader_loop(self, proc: subprocess.Popen[str], stderr_thread: threading.Thread) -> None:
        try:
            assert proc.stdout is not None
            for raw_line in proc.stdout:
                if self._proc is not proc:
                    break
                raw_line = raw_line.strip()
                if not raw_line:
                    continue
                try:
                    event = json.loads(raw_line)
                except ValueError:
                    continue

                if "method" in event and "id" in event:
                    try:
                        self._send_json(
                            {
                                "id": event["id"],
                                "error": {
                                    "code": -32601,
                                    "message": "Server requests are disabled.",
                                },
                            }
                        )
                    except RuntimeError:
                        break
                    continue

                if "id" in event and "method" not in event:
                    req_id = event["id"]
                    with self._state_lock:
                        pending = self._pending.get(req_id)
                    if pending is not None:
                        pending.response = event
                        pending.event.set()
                    continue

                params = event.get("params") or {}
                thread_id = params.get("threadId")
                if thread_id:
                    with self._state_lock:
                        queue = self._thread_queues.get(thread_id)
                    if queue is not None:
                        queue.put(event)
        finally:
            stderr_thread.join(timeout=0.5)
            with self._state_lock:
                if self._proc is proc:
                    self._notify_disconnected_locked()

    def _notify_disconnected_locked(self) -> None:
        for pending in self._pending.values():
            pending.event.set()
        for queue in self._thread_queues.values():
            queue.put(None)

    def _request(self, method: str, params: dict[str, Any], timeout_sec: float = 30.0) -> dict[str, Any]:
        with self._state_lock:
            req_id = self._next_id
            self._next_id += 1
            pending = _PendingRequest()
            self._pending[req_id] = pending
            stderr_tail = self._stderr_tail

        try:
            self._send_json({"id": req_id, "method": method, "params": params})
            if not pending.event.wait(timeout=timeout_sec):
                raise RuntimeError(f"Codex {method} timed out after {timeout_sec:.0f}s.")
            if pending.response is None:
                raise self._app_server_error(f"Codex app-server closed while waiting for {method}.", stderr_tail)
            if "error" in pending.response:
                err = pending.response["error"]
                raise RuntimeError(f"Codex {method} failed: {err.get('message', err)}")
            return pending.response.get("result") or {}
        finally:
            with self._state_lock:
                self._pending.pop(req_id, None)

    def ensure_started(self) -> None:
        with self._lifecycle_lock:
            if self._proc is not None and self._proc.poll() is None:
                return
            self._start_locked()

    def _start_locked(self) -> None:
        self._terminate_proc_locked()
        with self._state_lock:
            self._clear_threads_locked()
            self._thread_queues.clear()
            self._stderr_tail = deque(maxlen=60)
        self._user_agent = None
        self._account = {}
        exe = self.codex_exe
        env = self._build_env()
        try:
            proc = subprocess.Popen(
                [exe, "app-server", "--stdio"],
                cwd=str(Path.home()),
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
            )
        except OSError as exc:
            raise self._app_server_error(f"Could not start Codex app-server: {exc}") from exc
        self._proc = proc
        self._proc_started_at_ts = time.time()
        self._proc_last_exit_code = None
        self._record_diag("codex", "info", f"Spawned codex app-server (pid={proc.pid})")
        stderr_thread = threading.Thread(target=self._read_stderr, args=(proc, self._stderr_tail), daemon=True)
        self._stderr_thread = stderr_thread
        stderr_thread.start()
        threading.Thread(target=self._reader_loop, args=(proc, stderr_thread), daemon=True).start()

        try:
            init_res = self._request(
                "initialize",
                {"clientInfo": {"name": "codex_mcp", "version": __version__}},
                timeout_sec=20.0,
            )
            self._user_agent = init_res.get("userAgent")
            self._send_json({"method": "initialized"})

            acct_res = self._request("account/read", {"refreshToken": False}, timeout_sec=15.0)
            account = acct_res.get("account") or {}
            if not self._allow_api_key() and account.get("type") != "chatgpt":
                raise RuntimeError(
                    "Codex app-server did not report an active ChatGPT login. Run `codex login` first."
                )
            self._account = account
        except Exception as exc:
            self._terminate_proc_locked()
            message = str(exc).partition("\nCodex app-server stderr:\n")[0]
            raise self._app_server_error(message) from exc

    def _terminate_proc_locked(self) -> None:
        with self._state_lock:
            proc = self._proc
            self._proc = None
            self._proc_started_at_ts = None
        if proc is None:
            return
        old_pid = getattr(proc, "pid", None)
        try:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
        except (OSError, subprocess.SubprocessError):
            try:
                proc.kill()
                proc.wait(timeout=2)
            except (OSError, subprocess.SubprocessError):
                pass
        finally:
            rc = proc.poll()
            self._proc_last_exit_code = rc
            self._record_diag("codex", "info", f"Stopped codex app-server (pid={old_pid}, exit={rc})")
            if self._stderr_thread is not None:
                self._stderr_thread.join(timeout=0.5)
                self._stderr_thread = None
            with self._state_lock:
                self._notify_disconnected_locked()
            for stream in (proc.stdin, proc.stdout):
                if stream is not None:
                    try:
                        stream.close()
                    except OSError:
                        pass

    def shutdown(self) -> None:
        interrupted: list[dict[str, Any]] = []
        with self._state_lock:
            for job in self._jobs.values():
                if job.get("status") == "running":
                    job["status"] = "interrupted"
                    job["error"] = "MCP server shut down while job was running."
                    job["progress_note"] = "Server shut down"
                    interrupted.append(self._serialize_job_locked(job))
            for ev in self._job_events.values():
                ev.set()
        for snap in interrupted:
            self.job_store.write_job(snap)
        if self._live_server is not None:
            try:
                self._live_server.stop()
            except Exception:
                pass
            self._live_server = None
        with self._lifecycle_lock:
            self._terminate_proc_locked()
            with self._state_lock:
                self._clear_threads_locked()
        if self._ask_cwd and os.path.isdir(self._ask_cwd):
            shutil.rmtree(self._ask_cwd, ignore_errors=True)
            self._ask_cwd = None

    def list_models(self) -> dict[str, Any]:
        self.ensure_started()
        defaults = read_codex_defaults()
        live = self._request("model/list", {}, timeout_sec=15.0)
        cached = defaults.get("cached_models") or {}

        models: list[dict[str, Any]] = []
        for entry in live.get("data") or []:
            model_id = entry.get("id") or entry.get("model")
            if not model_id:
                continue
            cache_meta = cached.get(model_id) or {}
            supported = cache_meta.get("supported_reasoning_levels") or [
                lvl.get("effort")
                for lvl in (entry.get("supportedReasoningEfforts") or [])
                if lvl.get("effort")
            ]
            models.append(
                {
                    "id": model_id,
                    "display_name": entry.get("displayName") or cache_meta.get("display_name") or model_id,
                    "description": entry.get("description") or cache_meta.get("description") or "",
                    "default_reasoning_effort": (
                        entry.get("defaultReasoningEffort")
                        or cache_meta.get("default_reasoning_level")
                    ),
                    "supported_reasoning_efforts": supported,
                    "is_cli_default": bool(entry.get("isDefault")),
                    "is_configured_default": model_id == defaults.get("default_model"),
                }
            )

        return {
            "codex_exe": self.codex_exe,
            "user_agent": self._user_agent,
            "account": {
                "type": self._account.get("type"),
                "plan_type": self._account.get("planType"),
            },
            "configured_default_model": defaults.get("default_model"),
            "configured_default_reasoning_effort": defaults.get("default_reasoning_effort"),
            "models": models,
        }

    def run_doctor(self) -> dict[str, Any]:
        defaults = read_codex_defaults()
        allow_api_key = self._allow_api_key()
        report: dict[str, Any] = {
            "ok": False,
            "server_version": __version__,
            "python_version": sys.version.split()[0],
            "protocol": "codex app-server --stdio",
            "official_binary": True,
            "external_proxy": False,
            "telemetry_storage": "local_jsonl",
            "auth_mode": "api_key" if allow_api_key else "chatgpt_official",
            "codex_exe": None,
            "user_agent": None,
            "account": {},
            "configured_default_model": defaults.get("default_model"),
            "configured_default_reasoning_effort": defaults.get("default_reasoning_effort"),
            "configured_service_tier": defaults.get("service_tier"),
            "live_url": self.live_url,
            "model_count": 0,
            "ui_bundles": {},
        }
        errors = []
        if sys.version_info < (3, 11):
            errors.append("Python 3.11 or newer is required.")

        for name in ("card", "sidebar", "dashboard", "live"):
            path = _PROJECT_ROOT / "ui" / "dist" / f"{name}.html"
            exists = False
            size = 0
            try:
                info = path.stat()
                exists = stat.S_ISREG(info.st_mode)
                if exists:
                    size = info.st_size
            except OSError:
                pass
            report["ui_bundles"][name] = {"path": str(path), "exists": exists, "size_bytes": size}
            if not size:
                errors.append(f"UI bundle is missing or empty: {path}")

        try:
            report["codex_exe"] = self.codex_exe
            self.ensure_started()
            models = self.list_models()
            for key in ("user_agent", "account", "configured_default_model", "configured_default_reasoning_effort"):
                report[key] = models[key]
            report["model_count"] = len(models["models"])
            acct_type = (report["account"] or {}).get("type")
            if acct_type == "chatgpt":
                report["auth_mode"] = "chatgpt_official"
            elif allow_api_key:
                report["auth_mode"] = "api_key"
        except (OSError, RuntimeError) as exc:
            errors.append(str(exc))

        report["ok"] = not errors
        if errors:
            report["errors"] = errors
        return report

    @contextmanager
    def _thread_turn_lock(self, thread_id: str | None) -> Iterator[None]:
        if not thread_id:
            yield
            return
        with self._state_lock:
            lock = self._thread_locks.get(thread_id)
            if lock is None:
                lock = self._thread_locks[thread_id] = threading.Lock()
            self._thread_lock_users[thread_id] = self._thread_lock_users.get(thread_id, 0) + 1
        try:
            with lock:
                yield
        finally:
            with self._state_lock:
                self._thread_lock_users[thread_id] -= 1
                if not self._thread_lock_users[thread_id]:
                    del self._thread_lock_users[thread_id]
                    if thread_id not in self._threads:
                        self._thread_locks.pop(thread_id, None)

    def _clear_threads_locked(self) -> None:
        self._threads.clear()
        for thread_id in self._thread_locks.keys() - self._thread_lock_users.keys():
            del self._thread_locks[thread_id]

    def _start_or_resume_thread(
        self,
        *,
        cwd: str,
        sandbox: str,
        model: str | None,
        reasoning_effort: str | None,
        thread_id: str | None,
    ) -> tuple[str, dict[str, Any]]:
        if thread_id:
            with self._state_lock:
                tracked = self._threads.get(thread_id)
            if tracked is not None:
                return thread_id, dict(tracked)
            try:
                resumed = self._request("thread/resume", {"threadId": thread_id}, timeout_sec=15.0)
                meta = {
                    "thread_id": thread_id,
                    "model": resumed.get("model"),
                    "reasoning_effort": resumed.get("reasoningEffort"),
                    "model_provider": resumed.get("modelProvider"),
                    "sandbox": (resumed.get("sandbox") or {}).get("type") or sandbox,
                    "cwd": resumed.get("cwd") or cwd,
                    "created_at": time.time(),
                    "last_used": time.time(),
                    "turn_count": 0,
                }
                with self._state_lock:
                    self._threads[thread_id] = meta
                return thread_id, dict(meta)
            except RuntimeError as exc:
                raise RuntimeError(
                    f"Thread '{thread_id}' is not active or could not be resumed: {exc}"
                ) from exc

        params: dict[str, Any] = {
            "cwd": cwd,
            "sandbox": sandbox,
            "approvalPolicy": "never",
            "ephemeral": False,
        }
        if model:
            params["model"] = model
        if reasoning_effort:
            params["config"] = {"model_reasoning_effort": reasoning_effort}

        started = self._request("thread/start", params, timeout_sec=20.0)
        new_tid = (started.get("thread") or {}).get("id")
        if not new_tid:
            raise RuntimeError("Codex thread/start did not return a thread id.")

        meta = {
            "thread_id": new_tid,
            "model": started.get("model"),
            "reasoning_effort": started.get("reasoningEffort"),
            "model_provider": started.get("modelProvider"),
            "sandbox": (started.get("sandbox") or {}).get("type") or sandbox,
            "cwd": started.get("cwd") or cwd,
            "created_at": time.time(),
            "last_used": time.time(),
            "turn_count": 0,
        }
        with self._state_lock:
            self._threads[new_tid] = meta
        return new_tid, dict(meta)

    def _execute_turn(
        self,
        *,
        prompt: str,
        cwd: str,
        sandbox: str,
        model: str | None = None,
        reasoning_effort: str | None = None,
        thread_id: str | None = None,
        timeout_sec: float = 180.0,
        progress_cb: Any = None,
        milestone_cb: Any = None,
    ) -> dict[str, Any]:
        if not os.path.isdir(cwd):
            raise ValueError(f"Working directory does not exist: {cwd}")

        self.ensure_started()
        t0 = time.monotonic()
        tid, meta = self._start_or_resume_thread(
            cwd=cwd,
            sandbox=sandbox,
            model=model,
            reasoning_effort=reasoning_effort,
            thread_id=thread_id,
        )

        with self._thread_turn_lock(tid if not thread_id else None):
            return self._run_turn(
                tid, meta, prompt, cwd, sandbox, model, reasoning_effort, timeout_sec, t0, progress_cb, milestone_cb
            )

    def _run_turn(
        self,
        tid: str,
        meta: dict[str, Any],
        prompt: str,
        cwd: str,
        sandbox: str,
        model: str | None,
        reasoning_effort: str | None,
        timeout_sec: float,
        t0: float,
        progress_cb: Any,
        milestone_cb: Any,
    ) -> dict[str, Any]:
        effective_model = model or meta.get("model")
        effective_effort = reasoning_effort or meta.get("reasoning_effort")

        event_queue: Queue[dict[str, Any] | None] = Queue()
        with self._state_lock:
            self._thread_queues[tid] = event_queue
            stderr_tail = self._stderr_tail

        turn_id: str | None = None
        token_usage: dict[str, int] | None = None
        try:
            if progress_cb:
                progress_cb(tid, None, effective_model, effective_effort, "inProgress", "thread ready")
            turn_params: dict[str, Any] = {
                "threadId": tid,
                "input": [{"type": "text", "text": prompt}],
            }
            if model:
                turn_params["model"] = model
            if reasoning_effort:
                turn_params["effort"] = reasoning_effort

            turn_res = self._request("turn/start", turn_params, timeout_sec=20.0)
            turn_id = (turn_res.get("turn") or {}).get("id")
            if progress_cb:
                progress_cb(tid, turn_id, effective_model, effective_effort, "inProgress", "running")

            final_messages: list[str] = []
            all_messages: list[str] = []
            idle_timeout = max(10.0, float(timeout_sec))
            hard_cap = max(idle_timeout * 3.0, 3600.0)
            turn_started = time.monotonic()
            last_activity = turn_started
            last_step = "running"

            while True:
                now = time.monotonic()
                idle_remaining = (last_activity + idle_timeout) - now
                hard_remaining = (turn_started + hard_cap) - now
                remaining = min(idle_remaining, hard_remaining)
                if remaining <= 0:
                    self._try_interrupt(tid, turn_id)
                    reason = (
                        f"Codex turn exceeded hard limit of {hard_cap:.0f}s"
                        if hard_remaining <= 0
                        else f"Codex turn timed out after {idle_timeout:.0f}s without progress"
                    )
                    raise RuntimeError(f"{reason} (thread_id={tid}, last_step={last_step}).")
                try:
                    event = event_queue.get(timeout=remaining)
                except Empty:
                    self._try_interrupt(tid, turn_id)
                    now = time.monotonic()
                    reason = (
                        f"Codex turn exceeded hard limit of {hard_cap:.0f}s"
                        if (turn_started + hard_cap) - now <= 0
                        else f"Codex turn timed out after {idle_timeout:.0f}s without progress"
                    )
                    raise RuntimeError(f"{reason} (thread_id={tid}, last_step={last_step}).") from None

                if event is None:
                    raise self._app_server_error("Codex app-server connection closed during turn.", stderr_tail)

                method = event.get("method")
                params = event.get("params") or {}
                if turn_id and params.get("turnId", turn_id) != turn_id:
                    continue
                item = params.get("item") or {}

                if method == "thread/tokenUsage/updated":
                    last_activity = time.monotonic()
                    tu = params.get("tokenUsage") or {}
                    normalized = _normalize_token_usage(tu.get("last") or tu.get("total"))
                    if normalized is not None:
                        token_usage = normalized
                elif method in {"item/started", "item/completed"}:
                    last_activity = time.monotonic()
                    kind = item.get("type")
                    if not kind:
                        continue
                    completed = method == "item/completed"
                    label = _describe_item(kind, item, completed)
                    if completed and kind == "agentMessage":
                        text = item.get("text") or ""
                        if text:
                            all_messages.append(text)
                            if item.get("phase") == "final_answer":
                                final_messages.append(text)
                            label = _redact_sensitive(text[:200])
                    last_step = label[:120]
                    if progress_cb:
                        progress_cb(tid, turn_id, effective_model, effective_effort, "inProgress", label)
                    if milestone_cb:
                        milestone_cb(kind, label)
                elif method == "turn/completed":
                    turn = params.get("turn") or {}
                    if turn_id and turn.get("id") and turn.get("id") != turn_id:
                        continue
                    status = turn.get("status")
                    if status != "completed":
                        err = turn.get("error") or status
                        raise RuntimeError(f"Codex turn did not complete cleanly: {err}")

                    output_text = "\n\n".join(final_messages or all_messages).strip()
                    if not output_text:
                        raise RuntimeError("Codex completed the turn without returning any text.")

                    with self._state_lock:
                        if tid in self._threads:
                            self._threads[tid]["model"] = effective_model
                            self._threads[tid]["reasoning_effort"] = effective_effort
                            self._threads[tid]["last_used"] = time.time()
                            self._threads[tid]["turn_count"] = self._threads[tid].get("turn_count", 0) + 1

                    return {
                        "status": "completed",
                        "thread_id": tid,
                        "turn_id": turn.get("id") or turn_id,
                        "model": effective_model,
                        "reasoning_effort": effective_effort,
                        "service_tier": read_codex_defaults().get("service_tier"),
                        "sandbox": meta.get("sandbox") or sandbox,
                        "cwd": cwd,
                        "duration_ms": int((time.monotonic() - t0) * 1000),
                        "token_usage": token_usage,
                        "text": output_text,
                    }
        finally:
            with self._state_lock:
                if self._thread_queues.get(tid) is event_queue:
                    self._thread_queues.pop(tid)

    def _try_interrupt(self, thread_id: str, turn_id: str | None) -> None:
        if not turn_id:
            return
        try:
            self._request("turn/interrupt", {"threadId": thread_id, "turnId": turn_id}, timeout_sec=5.0)
        except RuntimeError:
            pass

    def _serialize_job_locked(self, job: dict[str, Any]) -> dict[str, Any]:
        snapshot = dict(job)
        snapshot["steps"] = [dict(s) for s in job.get("steps") or []]
        started = snapshot.pop("started_at", None)
        if snapshot.get("status") == "running" and isinstance(started, (int, float)):
            snapshot["elapsed_ms"] = max(0, int((time.monotonic() - started) * 1000))
        elif snapshot.get("elapsed_ms") is None and isinstance(started, (int, float)):
            snapshot["elapsed_ms"] = max(0, int((time.monotonic() - started) * 1000))
        snapshot["phase"] = _resolve_phase(str(snapshot.get("status") or "running"), snapshot["steps"])
        return snapshot

    @contextmanager
    def _workspace_write_guard(
        self,
        *,
        cwd: str,
        sandbox: str,
        prevent_concurrent: bool,
        owner_id: str,
        already_held_owner: str | None = None,
    ) -> Iterator[None]:
        if sandbox != "workspace-write" or not prevent_concurrent:
            yield
            return
        canon = os.path.realpath(cwd)
        acquired = False
        with self._state_lock:
            existing = self._active_writers.get(canon)
            if existing is not None:
                if already_held_owner and existing.get("owner_id") == already_held_owner:
                    pass
                else:
                    elapsed_s = max(0, int(time.monotonic() - float(existing.get("started_at") or time.monotonic())))
                    raise RuntimeError(
                        f"Workspace '{cwd}' already has an active writer "
                        f"(job_id={existing.get('owner_id')}, elapsed={elapsed_s}s). "
                        "Wait for it to finish or cancel it before starting another workspace-write task."
                    )
            else:
                self._active_writers[canon] = {"owner_id": owner_id, "started_at": time.monotonic()}
                acquired = True
        try:
            yield
        finally:
            if acquired:
                with self._state_lock:
                    cur = self._active_writers.get(canon)
                    if cur is not None and cur.get("owner_id") == owner_id:
                        self._active_writers.pop(canon, None)

    def _apply_binding_and_policy(
        self,
        *,
        cwd: str | None,
        model: str | None,
        reasoning_effort: str | None,
        sandbox: str,
        thread_id: str | None,
        agy_conversation_id: str | None = None,
    ) -> tuple[str | None, str | None, str | None, dict[str, Any], dict[str, Any] | None]:
        binding = self.bindings.resolve_binding(agy_conversation_id=agy_conversation_id, cwd=cwd)
        eff_thread = thread_id
        eff_model = model
        eff_effort = reasoning_effort
        if binding is not None:
            if not eff_thread or not str(eff_thread).strip():
                eff_thread = str(binding.get("codex_thread_id") or "").strip() or None
            if not eff_model and binding.get("model"):
                eff_model = str(binding["model"]).strip() or None
            if not eff_effort and binding.get("reasoning_effort"):
                eff_effort = str(binding["reasoning_effort"]).strip() or None

        eff_model, eff_effort, eff_thread, policy = apply_policy(
            cwd=cwd,
            model=eff_model,
            reasoning_effort=eff_effort,
            sandbox=sandbox,
            thread_id=eff_thread,
        )
        return eff_model, eff_effort, eff_thread, policy, binding

    def _record_bridge_event(
        self,
        binding: dict[str, Any] | None,
        *,
        direction: str,
        content: str,
        status: str = "completed",
        job_id: str | None = None,
        thread_id: str | None = None,
        model: str | None = None,
        reasoning_effort: str | None = None,
        duration_ms: int | None = None,
        changed_files_count: int = 0,
    ) -> None:
        if binding is None:
            return
        try:
            self.bindings.append_message(
                binding_id=binding.get("id"),
                agy_conversation_id=binding.get("agy_conversation_id"),
                codex_thread_id=thread_id or binding.get("codex_thread_id"),
                direction=direction,
                content=_redact_sensitive(content),
                status=status,
                job_id=job_id,
                model=model,
                reasoning_effort=reasoning_effort,
                duration_ms=duration_ms,
                changed_files_count=changed_files_count,
            )
        except Exception:
            pass

    def ask(
        self,
        *,
        prompt: str,
        model: str | None = None,
        reasoning_effort: str | None = None,
        thread_id: str | None = None,
        cwd: str | None = None,
        timeout_sec: float | None = None,
    ) -> dict[str, Any]:
        effective_timeout = _resolve_timeout(timeout_sec, 600.0)
        target_cwd = cwd or self._get_ask_cwd()
        model, reasoning_effort, thread_id, _policy, binding = self._apply_binding_and_policy(
            cwd=cwd,
            model=model,
            reasoning_effort=reasoning_effort,
            sandbox="read-only",
            thread_id=thread_id,
        )
        defaults = read_codex_defaults()
        call_id = self.telemetry.start_call(
            tool="codex_ask",
            model=model or defaults.get("default_model"),
            reasoning_effort=reasoning_effort or defaults.get("default_reasoning_effort"),
            sandbox="read-only",
            cwd=target_cwd,
            prompt=prompt,
            thread_id=thread_id,
        )
        t0 = time.monotonic()

        def _on_progress(tid: str, _turn_id: str | None, m: str | None, e: str | None, _st: str, note: str | None) -> None:
            self.telemetry.update_call(call_id, thread_id=tid, model=m, reasoning_effort=e, progress_note=note)

        try:
            with self._thread_turn_lock(thread_id):
                res = self._execute_turn(
                    prompt=prompt,
                    cwd=target_cwd,
                    sandbox="read-only",
                    model=model,
                    reasoning_effort=reasoning_effort,
                    thread_id=thread_id,
                    timeout_sec=effective_timeout,
                    progress_cb=_on_progress,
                    milestone_cb=lambda kind, label: self.telemetry.record_step(call_id, kind, label),
                )
            self.telemetry.finish_call(
                call_id,
                status="completed",
                model=res.get("model"),
                reasoning_effort=res.get("reasoning_effort"),
                sandbox=res.get("sandbox"),
                cwd=res.get("cwd"),
                thread_id=res.get("thread_id"),
                duration_ms=res.get("duration_ms", 0),
                token_usage=res.get("token_usage"),
                summary_preview=res.get("text", ""),
            )
            self._record_bridge_event(
                binding,
                direction="agy_to_codex",
                content=prompt,
                status="sent",
                thread_id=res.get("thread_id"),
                model=res.get("model"),
                reasoning_effort=res.get("reasoning_effort"),
            )
            reply_text = str(res.get("text") or "")
            self._record_bridge_event(
                binding,
                direction="codex_to_agy",
                content=reply_text,
                status="needs_input" if _looks_like_needs_input(reply_text) else "completed",
                thread_id=res.get("thread_id"),
                model=res.get("model"),
                reasoning_effort=res.get("reasoning_effort"),
                duration_ms=res.get("duration_ms", 0),
            )
            return res
        except Exception as exc:
            self.telemetry.finish_call(
                call_id,
                status="failed",
                duration_ms=int((time.monotonic() - t0) * 1000),
                error=str(exc),
            )
            raise

    def run_task(
        self,
        *,
        prompt: str,
        cwd: str,
        model: str | None = None,
        reasoning_effort: str | None = None,
        sandbox: str = "workspace-write",
        thread_id: str | None = None,
        timeout_sec: float | None = None,
        progress_cb: Any = None,
        milestone_cb: Any = None,
        _telemetry_tool: str = "codex_run_task",
        _job_id: str | None = None,
    ) -> dict[str, Any]:
        if sandbox not in {"read-only", "workspace-write"}:
            raise ValueError("sandbox must be 'read-only' or 'workspace-write'.")
        effective_timeout = _resolve_timeout(timeout_sec, 900.0)
        model, reasoning_effort, thread_id, policy, binding = self._apply_binding_and_policy(
            cwd=cwd,
            model=model,
            reasoning_effort=reasoning_effort,
            sandbox=sandbox,
            thread_id=thread_id,
        )
        prevent_concurrent = bool(policy.get("prevent_concurrent_writers", True))
        writer_owner = _job_id or f"run-{uuid.uuid4().hex[:8]}"
        if _job_id is None:
            self._record_bridge_event(
                binding,
                direction="agy_to_codex",
                content=prompt,
                status="sent",
                thread_id=thread_id,
                model=model,
                reasoning_effort=reasoning_effort,
            )

        defaults = read_codex_defaults()
        call_id = self.telemetry.start_call(
            tool=_telemetry_tool,
            model=model or defaults.get("default_model"),
            reasoning_effort=reasoning_effort or defaults.get("default_reasoning_effort"),
            sandbox=sandbox,
            cwd=cwd,
            prompt=prompt,
            thread_id=thread_id,
            job_id=_job_id,
        )
        t0 = time.monotonic()

        def _combined_progress(tid: str, turn_id: str | None, m: str | None, e: str | None, st: str, note: str | None) -> None:
            self.telemetry.update_call(call_id, thread_id=tid, model=m, reasoning_effort=e, progress_note=note)
            if progress_cb:
                progress_cb(tid, turn_id, m, e, st, note)

        def _combined_milestone(kind: str, label: str) -> None:
            self.telemetry.record_step(call_id, kind, label)
            if milestone_cb:
                milestone_cb(kind, label)

        try:
            with self._workspace_write_guard(
                cwd=cwd,
                sandbox=sandbox,
                prevent_concurrent=prevent_concurrent,
                owner_id=writer_owner,
                already_held_owner=_job_id,
            ):
                with self._thread_turn_lock(thread_id):
                    before_map = get_git_status_map(cwd)
                    result = self._execute_turn(
                        prompt=prompt,
                        cwd=cwd,
                        sandbox=sandbox,
                        model=model,
                        reasoning_effort=reasoning_effort,
                        thread_id=thread_id,
                        timeout_sec=effective_timeout,
                        progress_cb=_combined_progress,
                        milestone_cb=_combined_milestone,
                    )
                    result.update(compute_git_delta(cwd, before_map))
            self.telemetry.finish_call(
                call_id,
                status="completed",
                model=result.get("model"),
                reasoning_effort=result.get("reasoning_effort"),
                sandbox=result.get("sandbox"),
                cwd=result.get("cwd"),
                thread_id=result.get("thread_id"),
                duration_ms=result.get("duration_ms", 0),
                token_usage=result.get("token_usage"),
                summary_preview=result.get("text", ""),
                changed_files=result.get("changed_files"),
                diff_stat=result.get("diff_stat", ""),
            )
            if _job_id is None:
                reply_text = str(result.get("text") or "")
                self._record_bridge_event(
                    binding,
                    direction="codex_to_agy",
                    content=reply_text,
                    status="needs_input" if _looks_like_needs_input(reply_text) else "completed",
                    thread_id=result.get("thread_id"),
                    model=result.get("model"),
                    reasoning_effort=result.get("reasoning_effort"),
                    duration_ms=result.get("duration_ms", 0),
                    changed_files_count=len(result.get("changed_files") or []),
                )
            return result
        except Exception as exc:
            self.telemetry.finish_call(
                call_id,
                status="failed",
                duration_ms=int((time.monotonic() - t0) * 1000),
                error=str(exc),
            )
            raise

    def start_task(
        self,
        *,
        prompt: str,
        cwd: str,
        model: str | None = None,
        reasoning_effort: str | None = None,
        sandbox: str = "workspace-write",
        thread_id: str | None = None,
        timeout_sec: float | None = None,
        _agy_conversation_id: str | None = None,
        _bridge_direction: str = "agy_to_codex",
    ) -> dict[str, Any]:
        if not os.path.isdir(cwd):
            raise ValueError(f"Working directory does not exist: {cwd}")
        if sandbox not in {"read-only", "workspace-write"}:
            raise ValueError("sandbox must be 'read-only' or 'workspace-write'.")
        effective_timeout = _resolve_timeout(timeout_sec, 1800.0)
        model, reasoning_effort, thread_id, policy, binding = self._apply_binding_and_policy(
            cwd=cwd,
            model=model,
            reasoning_effort=reasoning_effort,
            sandbox=sandbox,
            thread_id=thread_id,
            agy_conversation_id=_agy_conversation_id,
        )
        prevent_concurrent = bool(policy.get("prevent_concurrent_writers", True))

        defaults = read_codex_defaults()
        expected_model = model or defaults.get("default_model")
        expected_effort = reasoning_effort or defaults.get("default_reasoning_effort")
        service_tier = defaults.get("service_tier")
        job_id = uuid.uuid4().hex[:10]
        started_ts = time.time()
        canon_cwd = os.path.realpath(cwd)

        job: dict[str, Any] = {
            "job_id": job_id,
            "status": "running",
            "cwd": cwd,
            "sandbox": sandbox,
            "model": expected_model,
            "reasoning_effort": expected_effort,
            "service_tier": service_tier,
            "thread_id": thread_id,
            "turn_id": None,
            "prompt_preview": (prompt or "")[:240],
            "started_at": time.monotonic(),
            "started_at_ts": started_ts,
            "started_at_iso": datetime.now().astimezone().isoformat(timespec="seconds"),
            "progress_note": "starting",
            "steps": [],
            "result": None,
            "error": None,
            "wait_command": _build_wait_command(job_id),
            "live_url": self.live_url,
            "server_pid": os.getpid(),
        }
        done_event = threading.Event()
        with self._state_lock:
            if sandbox == "workspace-write" and prevent_concurrent:
                existing = self._active_writers.get(canon_cwd)
                if existing is not None:
                    elapsed_s = max(0, int(time.monotonic() - float(existing.get("started_at") or time.monotonic())))
                    raise RuntimeError(
                        f"Workspace '{cwd}' already has an active writer "
                        f"(job_id={existing.get('owner_id')}, elapsed={elapsed_s}s). "
                        "Wait for it to finish or cancel it before starting another workspace-write task."
                    )
                self._active_writers[canon_cwd] = {"owner_id": job_id, "started_at": time.monotonic()}
            self._jobs[job_id] = job
            self._job_events[job_id] = done_event
            initial_snap = self._serialize_job_locked(job)

        self.job_store.write_job(initial_snap)
        self.job_store.append_event(job_id, {"kind": "lifecycle", "label": "Task started", "status": "running"})
        self.job_store.prune_old()
        self._record_diag("job", "info", f"Started job {job_id} ({sandbox}, {Path(cwd).name})")
        self._record_bridge_event(
            binding,
            direction=_bridge_direction,
            content=prompt,
            status="sent",
            job_id=job_id,
            thread_id=thread_id,
            model=expected_model,
            reasoning_effort=expected_effort,
        )

        def _on_progress(tid: str, turn_id: str | None, m: str | None, e: str | None, st: str, note: str | None) -> None:
            snap: dict[str, Any] | None = None
            with self._state_lock:
                j = self._jobs.get(job_id)
                if not j:
                    return
                j["thread_id"] = tid
                if turn_id:
                    j["turn_id"] = turn_id
                if m:
                    j["model"] = m
                if e:
                    j["reasoning_effort"] = e
                if note:
                    j["progress_note"] = note
                snap = self._serialize_job_locked(j)
            if snap is not None:
                self.job_store.write_job(snap)

        def _on_milestone(kind: str, label: str) -> None:
            snap: dict[str, Any] | None = None
            step_item = {
                "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
                "kind": kind,
                "label": label,
            }
            with self._state_lock:
                j = self._jobs.get(job_id)
                if not j:
                    return
                steps: list[dict[str, str]] = j["steps"]
                steps.append(step_item)
                del steps[:-MAX_STEP_HISTORY]
                j["progress_note"] = label
                snap = self._serialize_job_locked(j)
            self.job_store.append_event(job_id, {"kind": kind, "label": label})
            if snap is not None:
                self.job_store.write_job(snap)

        def _worker() -> None:
            final_snap: dict[str, Any] | None = None
            final_event: dict[str, Any] | None = None
            try:
                res = self.run_task(
                    prompt=prompt,
                    cwd=cwd,
                    model=model,
                    reasoning_effort=reasoning_effort,
                    sandbox=sandbox,
                    thread_id=thread_id,
                    timeout_sec=effective_timeout,
                    progress_cb=_on_progress,
                    milestone_cb=_on_milestone,
                    _telemetry_tool="codex_start_task",
                    _job_id=job_id,
                )
                with self._state_lock:
                    j = self._jobs.get(job_id)
                    if j and j["status"] != "cancelled":
                        j["status"] = "completed"
                        j["model"] = res.get("model")
                        j["reasoning_effort"] = res.get("reasoning_effort")
                        j["service_tier"] = res.get("service_tier") or j.get("service_tier")
                        j["thread_id"] = res.get("thread_id")
                        j["turn_id"] = res.get("turn_id")
                        j["elapsed_ms"] = res.get("duration_ms")
                        j["token_usage"] = res.get("token_usage")
                        j["changed_files"] = res.get("changed_files")
                        j["diff_stat"] = res.get("diff_stat")
                        j["progress_note"] = (res.get("text") or "Completed")[:200]
                        j["result"] = res
                        final_snap = self._serialize_job_locked(j)
                        final_event = {"kind": "lifecycle", "label": "Task completed", "status": "completed"}
                reply_text = str(res.get("text") or "")
                self._record_diag("job", "info", f"Completed job {job_id} ({res.get('duration_ms', 0)}ms)")
                self._record_bridge_event(
                    binding,
                    direction="codex_to_agy",
                    content=reply_text,
                    status="needs_input" if _looks_like_needs_input(reply_text) else "completed",
                    job_id=job_id,
                    thread_id=res.get("thread_id"),
                    model=res.get("model"),
                    reasoning_effort=res.get("reasoning_effort"),
                    duration_ms=res.get("duration_ms", 0),
                    changed_files_count=len(res.get("changed_files") or []),
                )
            except Exception as exc:
                with self._state_lock:
                    j = self._jobs.get(job_id)
                    if j and j["status"] != "cancelled":
                        j["status"] = "failed"
                        j["error"] = str(exc)
                        j["progress_note"] = str(exc)[:200]
                        final_snap = self._serialize_job_locked(j)
                        final_event = {"kind": "lifecycle", "label": f"Task failed: {str(exc)[:160]}", "status": "failed"}
                self._record_diag("job", "error", f"Failed job {job_id}: {str(exc)[:160]}")
                self._record_bridge_event(
                    binding,
                    direction="codex_to_agy",
                    content=f"执行失败：{exc}",
                    status="failed",
                    job_id=job_id,
                    thread_id=thread_id,
                    model=expected_model,
                    reasoning_effort=expected_effort,
                )
            finally:
                with self._state_lock:
                    cur = self._active_writers.get(canon_cwd)
                    if cur is not None and cur.get("owner_id") == job_id:
                        self._active_writers.pop(canon_cwd, None)
                    ev = self._job_events.get(job_id)
                if final_event is not None:
                    self.job_store.append_event(job_id, final_event)
                if final_snap is not None:
                    self.job_store.write_job(final_snap)
                if ev is not None:
                    ev.set()

        threading.Thread(target=_worker, daemon=True).start()
        return {
            "job_id": job_id,
            "status": "running",
            "phase": "connecting",
            "model": expected_model,
            "reasoning_effort": expected_effort,
            "service_tier": service_tier,
            "sandbox": sandbox,
            "thread_id": thread_id,
            "cwd": cwd,
            "progress_note": "starting",
            "steps": [],
            "wait_command": _build_wait_command(job_id),
            "live_url": self.live_url,
        }

    def task_status(self, job_id: str) -> dict[str, Any]:
        with self._state_lock:
            job = self._jobs.get(job_id)
            if job is not None:
                return self._serialize_job_locked(job)
        persisted = self.job_store.read_job(job_id, check_orphan=True)
        if persisted is not None:
            return persisted
        raise ValueError(f"Unknown job_id: {job_id}")

    def wait_task(self, job_id: str, *, max_wait_sec: float = 120.0) -> dict[str, Any]:
        """Wait for an in-process async job using a zero-polling threading.Event."""
        with self._state_lock:
            job = self._jobs.get(job_id)
            ev = self._job_events.get(job_id)
        if job is None:
            persisted = self.job_store.read_job(job_id, check_orphan=True)
            if persisted is not None:
                return persisted
            raise ValueError(f"Unknown job_id: {job_id}")
        if ev is not None and job.get("status") not in TERMINAL_STATUSES:
            ev.wait(timeout=max(1.0, min(300.0, float(max_wait_sec))))
        return self.task_status(job_id)

    def list_jobs(self, *, limit: int = 50) -> list[dict[str, Any]]:
        merged: dict[str, dict[str, Any]] = {}
        for item in self.job_store.list_jobs(limit=limit, check_orphan=True):
            jid = item.get("job_id")
            if isinstance(jid, str) and jid:
                merged[jid] = item
        with self._state_lock:
            for jid, job in self._jobs.items():
                merged[jid] = self._serialize_job_locked(job)
        items = list(merged.values())
        items.sort(
            key=lambda x: (
                0 if x.get("status") == "running" else 1,
                -(float(x.get("updated_at_ts") or x.get("started_at_ts") or 0)),
            )
        )
        return items[:limit]

    def cancel_task(self, job_id: str) -> dict[str, Any]:
        snap: dict[str, Any] | None = None
        with self._state_lock:
            job = self._jobs.get(job_id)
            if not job:
                raise ValueError(f"Unknown job_id: {job_id}")
            tid = job.get("thread_id")
            turn_id = job.get("turn_id")
            if job["status"] == "running":
                job["status"] = "cancelled"
                job["progress_note"] = "Cancelled by user"
                snap = self._serialize_job_locked(job)
            ev = self._job_events.get(job_id)
        if tid and turn_id:
            self._try_interrupt(tid, turn_id)
        if snap is not None:
            self.job_store.append_event(job_id, {"kind": "lifecycle", "label": "Task cancelled", "status": "cancelled"})
            self.job_store.write_job(snap)
        if ev is not None:
            ev.set()
        return self.task_status(job_id)

    def manage_threads(self, action: str, thread_id: str | None = None) -> dict[str, Any]:
        if action == "list":
            with self._state_lock:
                threads = [dict(v) for v in self._threads.values()]
            return {"action": "list", "count": len(threads), "threads": threads}

        if action == "close":
            if not thread_id:
                raise ValueError("thread_id is required when action is 'close'.")
            with self._state_lock:
                removed = self._threads.pop(thread_id, None)
                if thread_id not in self._thread_lock_users:
                    self._thread_locks.pop(thread_id, None)
            return {
                "action": "close",
                "thread_id": thread_id,
                "closed": removed is not None,
            }

        if action == "reset":
            with self._lifecycle_lock:
                self._terminate_proc_locked()
                with self._state_lock:
                    cleared = len(self._threads)
                    self._clear_threads_locked()
            return {"action": "reset", "cleared_threads": cleared}

        raise ValueError("action must be one of: 'list', 'close', 'reset'.")

    def get_telemetry(self, limit: int = 50) -> dict[str, Any]:
        defaults = read_codex_defaults()
        exe_path: str | None = None
        try:
            exe_path = self.codex_exe
        except FileNotFoundError:
            exe_path = None
        snap = self.telemetry.get_snapshot(
            limit=limit,
            defaults={
                "default_model": defaults.get("default_model"),
                "default_reasoning_effort": defaults.get("default_reasoning_effort"),
                "service_tier": defaults.get("service_tier"),
                "codex_exe": exe_path,
                "live_url": self.live_url,
            },
        )
        cached_quota = self.get_cached_rate_limits()
        if cached_quota is not None:
            snap["quota"] = cached_quota
        return snap

    def clear_telemetry(self) -> dict[str, Any]:
        return self.telemetry.clear()

    def _load_quota_disk_cache(self) -> None:
        try:
            if not self._quota_cache_path.is_file():
                return
            data = json.loads(self._quota_cache_path.read_text(encoding="utf-8"))
            if isinstance(data, dict) and data.get("available"):
                age = max(0.0, time.time() - float(data.get("fetched_at") or 0))
                self._quota_cache = (time.monotonic() - age, data)
        except (OSError, ValueError):
            pass

    def _save_quota_disk_cache(self, payload: dict[str, Any]) -> None:
        if not payload.get("available"):
            return
        try:
            self._quota_cache_path.parent.mkdir(parents=True, exist_ok=True)
            self._quota_cache_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        except OSError:
            pass

    def get_cached_rate_limits(self) -> dict[str, Any] | None:
        if self._allow_api_key():
            return {
                "available": False,
                "mode": "api_key",
                "reason": "API Key billing mode has no 5h/weekly subscription window.",
                "primary": None,
                "secondary": None,
                "plan_type": None,
                "reset_credits_available": 0,
            }
        with self._state_lock:
            cached = self._quota_cache
        return dict(cached[1]) if cached is not None else None

    def _fetch_rate_limits_live(self) -> dict[str, Any]:
        now = time.monotonic()
        try:
            self.ensure_started()
            raw = self._request("account/rateLimits/read", {}, timeout_sec=15.0)
            rl = raw.get("rateLimits") or {}
            primary = rl.get("primary") or None
            secondary = rl.get("secondary") or None
            reset_credits = raw.get("rateLimitResetCredits") or {}

            def _fmt_window(win: dict[str, Any] | None) -> dict[str, Any] | None:
                if not isinstance(win, dict):
                    return None
                used = int(win.get("usedPercent") or 0)
                return {
                    "used_percent": max(0, min(100, used)),
                    "remaining_percent": max(0, min(100, 100 - used)),
                    "window_minutes": int(win.get("windowDurationMins") or 0),
                    "resets_at": win.get("resetsAt"),
                }

            payload: dict[str, Any] = {
                "available": bool(primary or secondary),
                "mode": "chatgpt_official",
                "ordinary_usage_allowed": bool(raw.get("ordinaryUsageAllowed", True)),
                "plan_type": rl.get("planType") or self._account.get("planType"),
                "primary": _fmt_window(primary),
                "secondary": _fmt_window(secondary),
                "reset_credits_available": int(reset_credits.get("availableCount") or 0),
                "fetched_at": int(time.time()),
            }
        except (OSError, RuntimeError) as exc:
            payload = {
                "available": False,
                "mode": "unavailable",
                "reason": str(exc),
                "primary": None,
                "secondary": None,
                "plan_type": self._account.get("planType"),
                "reset_credits_available": 0,
            }

        with self._state_lock:
            if payload.get("available") or self._quota_cache is None:
                self._quota_cache = (now, payload)
        self._save_quota_disk_cache(payload)
        return dict(payload)

    def get_rate_limits(self, *, force: bool = False) -> dict[str, Any]:
        """Read official 5h/weekly rate limits with disk-backed SWR cache (60s fresh TTL)."""
        now = time.monotonic()
        if self._allow_api_key():
            return self.get_cached_rate_limits() or {}

        with self._state_lock:
            cached = self._quota_cache
            refreshing = self._quota_refreshing

        if not force and cached is not None:
            age = now - cached[0]
            if age < 60.0:
                return dict(cached[1])
            # Stale-While-Revalidate: return cached immediately and refresh asynchronously
            if not refreshing:
                with self._state_lock:
                    self._quota_refreshing = True

                def _bg_refresh() -> None:
                    try:
                        self._fetch_rate_limits_live()
                    finally:
                        with self._state_lock:
                            self._quota_refreshing = False

                threading.Thread(target=_bg_refresh, daemon=True).start()
            return dict(cached[1])

        return self._fetch_rate_limits_live()

    def get_runtime_snapshot(self, *, sse_clients: int = 0, include_logs: bool = True) -> dict[str, Any]:
        """Return live MCP Server + codex app-server process heartbeat, locks, and diagnostic logs."""
        defaults = read_codex_defaults()
        mcp_pid = os.getpid()
        mcp_metrics = _probe_process_metrics(mcp_pid)
        if self._host_name_cache is None:
            self._host_name_cache = _detect_host_name(self._server_mode)

        with self._state_lock:
            proc = self._proc
            proc_started = self._proc_started_at_ts
            proc_last_exit = self._proc_last_exit_code
            writers = [
                {
                    "cwd": w_cwd,
                    "owner_id": str(info.get("owner_id") or ""),
                    "elapsed_sec": max(0, int(time.monotonic() - float(info.get("started_at") or time.monotonic()))),
                }
                for w_cwd, info in self._active_writers.items()
            ]
            running_jobs = sum(1 for j in self._jobs.values() if j.get("status") == "running")
            thread_count = len(self._threads)
            logs = list(self._diag_logs) if include_logs else []

        codex_alive = proc is not None and proc.poll() is None
        codex_pid = proc.pid if codex_alive and proc is not None else None
        codex_metrics = _probe_process_metrics(codex_pid) if codex_pid else {"rss_mb": None, "cpu_percent": None}
        if codex_alive:
            codex_state = "running"
        elif proc_last_exit is not None and proc_last_exit != 0:
            codex_state = "exited"
        else:
            codex_state = "standby"

        exe_path: str | None = None
        try:
            exe_path = self.codex_exe
        except FileNotFoundError:
            exe_path = None

        now = time.time()
        return {
            "server_time_ms": int(now * 1000),
            "mcp_server": {
                "version": __version__,
                "mode": self._server_mode,
                "host_name": self._host_name_cache,
                "pid": mcp_pid,
                "ppid": os.getppid(),
                "python_version": platform.python_version(),
                "started_at_ts": self._started_at_ts,
                "started_at_iso": self._started_at_iso,
                "uptime_sec": max(0, int(now - self._started_at_ts)),
                "rss_mb": mcp_metrics.get("rss_mb"),
                "cpu_percent": mcp_metrics.get("cpu_percent"),
                "live_url": self.live_url,
                "sse_clients": sse_clients,
                "running_jobs": running_jobs,
            },
            "codex_engine": {
                "state": codex_state,
                "alive": codex_alive,
                "pid": codex_pid,
                "started_at_ts": proc_started,
                "uptime_sec": max(0, int(now - proc_started)) if (codex_alive and proc_started) else 0,
                "rss_mb": codex_metrics.get("rss_mb"),
                "cpu_percent": codex_metrics.get("cpu_percent"),
                "last_exit_code": proc_last_exit,
                "codex_exe": exe_path,
                "auth_mode": "api_key_opt_in" if self._allow_api_key() else "chatgpt_official",
                "plan_type": self._account.get("planType"),
                "default_model": defaults.get("default_model"),
                "default_reasoning_effort": defaults.get("default_reasoning_effort"),
                "service_tier": defaults.get("service_tier"),
                "thread_count": thread_count,
            },
            "active_writers": writers,
            "logs": logs,
        }

    def list_codex_threads(
        self,
        *,
        limit: int = 40,
        force: bool = False,
        allow_start: bool = True,
    ) -> list[dict[str, Any]]:
        """List local Codex threads via official `thread/list` RPC with 12s cache."""
        now = time.monotonic()
        with self._state_lock:
            cached = self._codex_threads_cache
            mem_threads = {tid: dict(meta) for tid, meta in self._threads.items()}
            proc_alive = self._proc is not None and self._proc.poll() is None

        if not force and cached is not None and (now - cached[0]) < 12.0:
            return [dict(item) for item in cached[1][:limit]]

        items: list[dict[str, Any]] = []
        if proc_alive or allow_start:
            try:
                self.ensure_started()
                raw = self._request("thread/list", {"limit": max(1, min(limit, 80))}, timeout_sec=12.0)
                for row in raw.get("data") or []:
                    if not isinstance(row, dict):
                        continue
                    tid = str(row.get("id") or "").strip()
                    if not tid or row.get("ephemeral"):
                        continue
                    git_info = row.get("gitInfo") if isinstance(row.get("gitInfo"), dict) else {}
                    cwd_val = str(row.get("cwd") or "").strip()
                    preview = str(row.get("preview") or "").strip()
                    name = str(row.get("name") or "").strip()
                    if not name:
                        first_line = preview.splitlines()[0].strip() if preview else ""
                        name = first_line[:42] + ("…" if len(first_line) > 42 else "") if first_line else tid[:8]
                    items.append(
                        {
                            "id": tid,
                            "name": name,
                            "preview": preview[:180],
                            "cwd": cwd_val,
                            "project_name": Path(cwd_val).name if cwd_val else "",
                            "model": row.get("model") or "",
                            "reasoning_effort": row.get("reasoningEffort") or "",
                            "branch": git_info.get("branch") or "",
                            "updated_at": row.get("updatedAt") or row.get("createdAt") or 0,
                            "active_in_memory": tid in mem_threads,
                        }
                    )
            except Exception as exc:
                self._record_diag("codex", "warn", f"thread/list fallback: {exc}")

        if not items and mem_threads:
            for tid, meta in mem_threads.items():
                cwd_val = str(meta.get("cwd") or "")
                items.append(
                    {
                        "id": tid,
                        "name": Path(cwd_val).name if cwd_val else tid[:8],
                        "preview": "",
                        "cwd": cwd_val,
                        "project_name": Path(cwd_val).name if cwd_val else "",
                        "model": meta.get("model") or "",
                        "reasoning_effort": meta.get("reasoning_effort") or "",
                        "branch": "",
                        "updated_at": int(time.time()),
                        "active_in_memory": True,
                    }
                )

        if items:
            with self._state_lock:
                self._codex_threads_cache = (now, [dict(x) for x in items])
        return items[:limit]

    def create_codex_thread(
        self,
        *,
        cwd: str,
        name: str | None = None,
        model: str | None = None,
        reasoning_effort: str | None = None,
    ) -> dict[str, Any]:
        """Spawn a new persistent Codex thread via official `thread/start` RPC."""
        target_cwd = cwd.strip() if cwd else str(Path.home())
        if not os.path.isdir(target_cwd):
            raise ValueError(f"Directory does not exist: {target_cwd}")
        self.ensure_started()
        defaults = read_codex_defaults()
        eff_model = model or defaults.get("default_model")
        eff_effort = reasoning_effort or defaults.get("default_reasoning_effort")
        params: dict[str, Any] = {
            "cwd": target_cwd,
            "approvalPolicy": "never",
            "sandbox": "workspace-write",
        }
        if eff_model:
            params["model"] = eff_model
        res = self._request("thread/start", params, timeout_sec=20.0)
        thread_obj = res.get("thread") or {}
        tid = str(thread_obj.get("id") or "").strip()
        if not tid:
            raise RuntimeError("Codex thread/start did not return a thread id.")
        clean_name = (name or "").strip() or Path(target_cwd).name
        try:
            self._request("thread/name/set", {"threadId": tid, "name": clean_name}, timeout_sec=10.0)
        except Exception:
            pass
        with self._state_lock:
            self._threads[tid] = {
                "thread_id": tid,
                "model": eff_model,
                "reasoning_effort": eff_effort,
                "cwd": target_cwd,
                "turn_count": 0,
            }
            self._codex_threads_cache = None
        self._record_diag("codex", "info", f"Created Codex thread '{clean_name}' ({tid[:8]})")
        return {
            "id": tid,
            "name": clean_name,
            "cwd": target_cwd,
            "project_name": Path(target_cwd).name,
            "model": eff_model or "",
            "reasoning_effort": eff_effort or "",
            "updated_at": int(time.time()),
            "active_in_memory": True,
        }

    def send_binding_message(
        self,
        *,
        binding_id: str,
        prompt: str,
        sandbox: str = "read-only",
    ) -> dict[str, Any]:
        """Send a direct message from Gravdex UI into a wired Codex session asynchronously."""
        binding = self.bindings.get_binding(binding_id)
        if binding is None:
            raise ValueError(f"Unknown binding id: {binding_id}")
        if not binding.get("enabled", True):
            raise PermissionError("This session wire is currently paused.")
        cwd = str(binding.get("cwd") or "").strip()
        if not cwd or not os.path.isdir(cwd):
            cwd = str(Path.home())
        return self.start_task(
            prompt=prompt,
            cwd=cwd,
            model=binding.get("model"),
            reasoning_effort=binding.get("reasoning_effort"),
            sandbox=sandbox if sandbox in {"read-only", "workspace-write"} else "read-only",
            thread_id=binding.get("codex_thread_id"),
            _agy_conversation_id=binding.get("agy_conversation_id"),
            _bridge_direction="user_to_codex",
        )
