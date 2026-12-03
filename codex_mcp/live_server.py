"""Zero-dependency local HTTP + SSE Live Command Center for antigravity-codex-mcp."""

from __future__ import annotations

from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Empty, Queue
import socket
import subprocess
import sys
import threading
import time
from typing import Any
from urllib.parse import urlparse
import urllib.request

from codex_mcp.__version__ import __version__


DEFAULT_LIVE_HOST = "127.0.0.1"
DEFAULT_LIVE_PORT = 18923
_UI_DIST_DIR = Path(__file__).resolve().parent.parent / "ui" / "dist"


def resolve_live_port() -> int:
    raw = os.environ.get("CODEX_LIVE_PORT", "").strip()
    if raw:
        try:
            port = int(raw)
            if 1024 <= port <= 65535:
                return port
        except ValueError:
            pass
    return DEFAULT_LIVE_PORT


def live_disabled() -> bool:
    return os.environ.get("CODEX_LIVE_DISABLE", "").strip().lower() in {"1", "true", "yes"}


def _probe_existing_live(host: str, port: int, timeout: float = 0.6) -> bool:
    url = f"http://{host}:{port}/api/ping"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            if resp.status != 200:
                return False
            data = json.loads(resp.read().decode("utf-8"))
            return isinstance(data, dict) and data.get("app") == "codex-live-command-center"
    except Exception:
        return False


def open_in_browser(url: str) -> bool:
    try:
        if sys.platform == "darwin":
            subprocess.Popen(["open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        if sys.platform == "win32":
            os.startfile(url)  # type: ignore[attr-defined]
            return True
        subprocess.Popen(["xdg-open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True
    except Exception:
        return False


class _ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class LiveCommandServer:
    """Localhost-only HTTP + SSE live command center backed by CodexAppServerClient + JobStore."""

    def __init__(self, client: Any, *, host: str = DEFAULT_LIVE_HOST, port: int | None = None) -> None:
        self.client = client
        self.host = host
        self.port = port if port is not None else resolve_live_port()
        self._server: _ReusableThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self._lock = threading.Lock()
        self._sse_clients: list[Queue[tuple[str, dict[str, Any]]]] = []
        self._unsubscribe: Any = None
        self._external_url: str | None = None

    @property
    def url(self) -> str:
        if self._external_url:
            return self._external_url
        actual_port = self._server.server_port if self._server is not None else self.port
        return f"http://{self.host}:{actual_port}"

    def is_running(self) -> bool:
        return self._server is not None or self._external_url is not None

    def _broadcast(self, event_type: str, payload: dict[str, Any]) -> None:
        with self._lock:
            queues = list(self._sse_clients)
        for q in queues:
            try:
                if q.qsize() < 200:
                    q.put_nowait((event_type, payload))
            except Exception:
                pass

    def _register_sse(self) -> Queue[tuple[str, dict[str, Any]]]:
        q: Queue[tuple[str, dict[str, Any]]] = Queue(maxsize=256)
        with self._lock:
            self._sse_clients.append(q)
        return q

    def _unregister_sse(self, q: Queue[tuple[str, dict[str, Any]]]) -> None:
        with self._lock:
            if q in self._sse_clients:
                self._sse_clients.remove(q)

    def _build_state_payload(self) -> dict[str, Any]:
        telemetry = self.client.get_telemetry(limit=60)
        jobs = list(self.client.list_jobs(limit=60))
        seen_ids = {str(j.get("job_id") or "") for j in jobs}
        for rec in telemetry.get("history") or []:
            jid = str(rec.get("job_id") or rec.get("call_id") or "").strip()
            if not jid or jid in seen_ids:
                continue
            seen_ids.add(jid)
            jobs.append(
                {
                    "job_id": jid,
                    "call_id": rec.get("call_id"),
                    "tool": rec.get("tool"),
                    "status": rec.get("status") or "completed",
                    "cwd": rec.get("cwd") or "",
                    "sandbox": rec.get("sandbox") or "",
                    "model": rec.get("model") or "unknown",
                    "reasoning_effort": rec.get("reasoning_effort") or "",
                    "thread_id": rec.get("thread_id"),
                    "duration_ms": rec.get("duration_ms") or 0,
                    "elapsed_ms": rec.get("duration_ms") or 0,
                    "token_usage": rec.get("token_usage"),
                    "prompt_preview": rec.get("prompt_preview") or "",
                    "summary_preview": rec.get("summary_preview") or "",
                    "progress_note": rec.get("summary_preview") or rec.get("error") or rec.get("prompt_preview") or "",
                    "steps": rec.get("steps") or [],
                    "changed_files": rec.get("changed_files") or [],
                    "diff_stat": rec.get("diff_stat") or "",
                    "error": rec.get("error"),
                    "started_at_iso": rec.get("timestamp") or "",
                    "from_telemetry": True,
                }
            )
        threads_info = self.client.manage_threads(action="list")
        return {
            "app": "codex-live-command-center",
            "version": __version__,
            "pid": os.getpid(),
            "live_url": self.url,
            "server_time_ms": int(time.time() * 1000),
            "telemetry": telemetry,
            "jobs": jobs[:60],
            "threads": threads_info.get("threads") or [],
        }

    def start(self, *, allow_fallback_port: bool = True) -> str:
        with self._lock:
            if self._server is not None:
                return self.url
            if self._external_url and _probe_existing_live(self.host, self.port):
                return self._external_url
            self._external_url = None

            target_port = self.port
            if target_port != 0 and _probe_existing_live(self.host, target_port):
                self._external_url = f"http://{self.host}:{target_port}"
                return self._external_url

            live_ref = self

            class _Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt: str, *args: Any) -> None:
                    return

                def _send_bytes(self, code: int, body: bytes, content_type: str) -> None:
                    self.send_response(code)
                    self.send_header("Content-Type", content_type)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(body)

                def _send_json(self, code: int, data: dict[str, Any]) -> None:
                    raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
                    self._send_bytes(code, raw, "application/json; charset=utf-8")

                def _check_mutation_origin(self) -> bool:
                    if self.headers.get("X-Codex-Live") != "1":
                        self._send_json(HTTPStatus.FORBIDDEN, {"error": "Missing X-Codex-Live header."})
                        return False
                    origin = self.headers.get("Origin")
                    if origin:
                        parsed = urlparse(origin)
                        if parsed.hostname not in {"127.0.0.1", "localhost"}:
                            self._send_json(HTTPStatus.FORBIDDEN, {"error": "Cross-origin mutation denied."})
                            return False
                    return True

                def do_GET(self) -> None:
                    parsed = urlparse(self.path)
                    path = parsed.path
                    if path in {"/", "/index.html", "/live.html"}:
                        bundle = _UI_DIST_DIR / "live.html"
                        if bundle.is_file():
                            self._send_bytes(200, bundle.read_bytes(), "text/html; charset=utf-8")
                        else:
                            fallback = (
                                "<!doctype html><html><body style='font-family:sans-serif;padding:24px'>"
                                "<h2>Codex Live Command Center</h2>"
                                "<p>UI bundle missing. Run <code>npm --prefix ui run build</code>.</p>"
                                "</body></html>"
                            ).encode("utf-8")
                            self._send_bytes(200, fallback, "text/html; charset=utf-8")
                        return

                    if path == "/api/ping":
                        self._send_json(
                            200,
                            {
                                "ok": True,
                                "app": "codex-live-command-center",
                                "version": __version__,
                                "pid": os.getpid(),
                                "live_url": live_ref.url,
                            },
                        )
                        return

                    if path == "/api/state":
                        try:
                            self._send_json(200, live_ref._build_state_payload())
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    if path == "/api/health":
                        try:
                            self._send_json(200, live_ref.client.run_doctor())
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    if path.startswith("/api/jobs/"):
                        job_id = path[len("/api/jobs/") :].strip("/")
                        if not job_id or "/" in job_id:
                            self._send_json(404, {"error": "Invalid job path."})
                            return
                        try:
                            job = live_ref.client.task_status(job_id)
                        except ValueError:
                            job = live_ref.client.job_store.read_job(job_id)
                        if job is None:
                            # Fallback to telemetry history by job_id or call_id
                            snap = live_ref.client.get_telemetry(limit=100)
                            for rec in snap.get("history") or []:
                                if rec.get("job_id") == job_id or rec.get("call_id") == job_id:
                                    job = {
                                        "job_id": job_id,
                                        "status": rec.get("status") or "completed",
                                        "cwd": rec.get("cwd") or "",
                                        "sandbox": rec.get("sandbox") or "",
                                        "model": rec.get("model") or "unknown",
                                        "reasoning_effort": rec.get("reasoning_effort") or "",
                                        "thread_id": rec.get("thread_id"),
                                        "duration_ms": rec.get("duration_ms") or 0,
                                        "token_usage": rec.get("token_usage"),
                                        "prompt_preview": rec.get("prompt_preview") or "",
                                        "summary_preview": rec.get("summary_preview") or "",
                                        "progress_note": rec.get("summary_preview") or rec.get("prompt_preview") or "",
                                        "steps": rec.get("steps") or [],
                                        "changed_files": rec.get("changed_files") or [],
                                        "diff_stat": rec.get("diff_stat") or "",
                                        "error": rec.get("error"),
                                    }
                                    break
                        if job is None:
                            self._send_json(404, {"error": f"Unknown job_id: {job_id}"})
                            return
                        events = live_ref.client.job_store.read_events(job_id, limit=250)
                        if not events and job.get("steps"):
                            events = [
                                {
                                    "ts": s.get("ts") or "",
                                    "ts_ms": 0,
                                    "job_id": job_id,
                                    "kind": s.get("kind") or "step",
                                    "label": s.get("label") or "",
                                }
                                for s in job.get("steps") or []
                            ]
                        self._send_json(200, {"job": job, "events": events})
                        return

                    if path == "/api/stream":
                        self.send_response(200)
                        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                        self.send_header("Cache-Control", "no-cache")
                        self.send_header("Connection", "keep-alive")
                        self.send_header("X-Accel-Buffering", "no")
                        self.end_headers()
                        q = live_ref._register_sse()
                        try:
                            init_data = json.dumps(live_ref._build_state_payload(), ensure_ascii=False)
                            self.wfile.write(f"event: snapshot\ndata: {init_data}\n\n".encode("utf-8"))
                            self.wfile.flush()
                            while True:
                                try:
                                    evt_type, payload = q.get(timeout=15.0)
                                    encoded = json.dumps(payload, ensure_ascii=False)
                                    self.wfile.write(f"event: {evt_type}\ndata: {encoded}\n\n".encode("utf-8"))
                                    self.wfile.flush()
                                except Empty:
                                    self.wfile.write(b": keepalive\n\n")
                                    self.wfile.flush()
                        except (BrokenPipeError, ConnectionResetError, OSError):
                            pass
                        finally:
                            live_ref._unregister_sse(q)
                        return

                    self._send_json(404, {"error": "Not found."})

                def do_POST(self) -> None:
                    if not self._check_mutation_origin():
                        return
                    parsed = urlparse(self.path)
                    path = parsed.path
                    if path.startswith("/api/jobs/") and path.endswith("/cancel"):
                        job_id = path[len("/api/jobs/") : -len("/cancel")].strip("/")
                        try:
                            res = live_ref.client.cancel_task(job_id)
                            self._send_json(200, res)
                        except ValueError as exc:
                            self._send_json(404, {"error": str(exc)})
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    if path == "/api/threads/reset":
                        try:
                            res = live_ref.client.manage_threads(action="reset")
                            live_ref._broadcast("snapshot", live_ref._build_state_payload())
                            self._send_json(200, res)
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    if path == "/api/quota/refresh":
                        try:
                            res = live_ref.client.get_rate_limits(force=True)
                            live_ref._broadcast("snapshot", live_ref._build_state_payload())
                            self._send_json(200, res)
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    if path == "/api/telemetry/clear":
                        try:
                            res = live_ref.client.clear_telemetry()
                            live_ref._broadcast("snapshot", live_ref._build_state_payload())
                            self._send_json(200, res)
                        except Exception as exc:
                            self._send_json(500, {"error": str(exc)})
                        return

                    self._send_json(404, {"error": "Not found."})

            try:
                server = _ReusableThreadingHTTPServer((self.host, target_port), _Handler)
            except OSError:
                if not allow_fallback_port:
                    raise
                server = _ReusableThreadingHTTPServer((self.host, 0), _Handler)

            self._server = server
            self._unsubscribe = self.client.job_store.subscribe(self._broadcast)
            self._thread = threading.Thread(
                target=server.serve_forever,
                kwargs={"poll_interval": 0.4},
                name="codex-live-http",
                daemon=True,
            )
            self._thread.start()
            return self.url

    def stop(self) -> None:
        with self._lock:
            unsub = self._unsubscribe
            self._unsubscribe = None
            server = self._server
            self._server = None
            thread = self._thread
            self._thread = None
        if unsub is not None:
            try:
                unsub()
            except Exception:
                pass
        if server is not None:
            try:
                server.shutdown()
                server.server_close()
            except Exception:
                pass
        if thread is not None and thread.is_alive():
            thread.join(timeout=1.5)
