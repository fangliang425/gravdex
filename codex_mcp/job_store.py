"""Atomic file-backed async job state store, event stream, and zero-polling waiter."""

from __future__ import annotations

from datetime import datetime
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
from typing import Any


TERMINAL_STATUSES = frozenset({"completed", "failed", "cancelled", "interrupted", "orphaned"})
DEFAULT_RETENTION_SEC = 72 * 3600
MAX_STORED_JOBS = 200
MAX_STEP_HISTORY = 60


def default_jobs_dir() -> Path:
    env_dir = os.environ.get("CODEX_JOBS_DIR", "").strip()
    if env_dir:
        return Path(env_dir)
    return Path.home() / ".gemini" / "config" / "codex-jobs"


def _pid_is_alive(pid: int | None) -> bool:
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(raw)
            fh.flush()
        os.replace(tmp_name, path)
    except OSError:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _read_json_safe(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else None
    except (OSError, ValueError):
        return None


class JobStore:
    """Thread-safe atomic disk store for async Codex jobs and fine-grained live events."""

    def __init__(self, directory: Path | None = None) -> None:
        self.directory = Path(directory) if directory is not None else default_jobs_dir()
        self._lock = threading.Lock()
        self._listeners: list[Any] = []

    def state_path(self, job_id: str) -> Path:
        safe = "".join(ch for ch in job_id if ch.isalnum() or ch in ("-", "_"))
        if not safe:
            raise ValueError("Invalid job_id.")
        return self.directory / f"{safe}.json"

    def events_path(self, job_id: str) -> Path:
        safe = "".join(ch for ch in job_id if ch.isalnum() or ch in ("-", "_"))
        if not safe:
            raise ValueError("Invalid job_id.")
        return self.directory / f"{safe}.events.jsonl"

    def subscribe(self, callback: Any) -> Any:
        with self._lock:
            self._listeners.append(callback)

        def _unsubscribe() -> None:
            with self._lock:
                if callback in self._listeners:
                    self._listeners.remove(callback)

        return _unsubscribe

    def _emit(self, event_type: str, payload: dict[str, Any]) -> None:
        with self._lock:
            listeners = list(self._listeners)
        for cb in listeners:
            try:
                cb(event_type, payload)
            except Exception:
                pass

    def write_job(self, job_snapshot: dict[str, Any]) -> None:
        job_id = str(job_snapshot.get("job_id") or "").strip()
        if not job_id:
            return
        now_ts = time.time()
        record = dict(job_snapshot)
        record.setdefault("server_pid", os.getpid())
        record["updated_at_ts"] = now_ts
        record["updated_at"] = datetime.now().astimezone().isoformat(timespec="seconds")
        with self._lock:
            try:
                _atomic_write_json(self.state_path(job_id), record)
            except OSError:
                return
        self._emit("job_update", record)

    def append_event(self, job_id: str, event: dict[str, Any]) -> None:
        if not job_id:
            return
        entry = {
            "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
            "ts_ms": int(time.time() * 1000),
            "job_id": job_id,
            **event,
        }
        with self._lock:
            try:
                path = self.events_path(job_id)
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(entry, ensure_ascii=False, separators=(",", ":")) + "\n")
            except OSError:
                return
        self._emit("job_event", entry)

    def read_job(self, job_id: str, *, check_orphan: bool = True) -> dict[str, Any] | None:
        data = _read_json_safe(self.state_path(job_id))
        if data is None:
            return None
        if check_orphan and data.get("status") == "running":
            owner_pid = data.get("server_pid")
            if isinstance(owner_pid, int) and owner_pid > 0 and not _pid_is_alive(owner_pid):
                data = dict(data)
                data["status"] = "orphaned"
                data["error"] = f"Codex MCP server process (pid={owner_pid}) exited before job finished."
                data["progress_note"] = "Server exited unexpectedly"
                try:
                    _atomic_write_json(self.state_path(job_id), data)
                except OSError:
                    pass
        if data.get("status") == "running" and isinstance(data.get("started_at_ts"), (int, float)):
            data = dict(data)
            data["elapsed_ms"] = max(0, int((time.time() - float(data["started_at_ts"])) * 1000))
        return data

    def read_events(self, job_id: str, *, limit: int = 200) -> list[dict[str, Any]]:
        path = self.events_path(job_id)
        if not path.is_file():
            return []
        out: list[dict[str, Any]] = []
        try:
            for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = line.strip()
                if not line:
                    continue
                try:
                    parsed = json.loads(line)
                    if isinstance(parsed, dict):
                        out.append(parsed)
                except ValueError:
                    continue
        except OSError:
            return []
        return out[-max(1, limit) :]

    def list_jobs(self, *, limit: int = 50, check_orphan: bool = True) -> list[dict[str, Any]]:
        if not self.directory.is_dir():
            return []
        items: list[dict[str, Any]] = []
        try:
            paths = sorted(
                self.directory.glob("*.json"),
                key=lambda p: p.stat().st_mtime_ns if p.exists() else 0,
                reverse=True,
            )
        except OSError:
            return []
        for path in paths[: max(1, limit * 2)]:
            job_id = path.stem
            data = self.read_job(job_id, check_orphan=check_orphan)
            if data is not None:
                items.append(data)
            if len(items) >= limit:
                break
        items.sort(
            key=lambda x: (
                0 if x.get("status") == "running" else 1,
                -(float(x.get("updated_at_ts") or x.get("started_at_ts") or 0)),
            )
        )
        return items[:limit]

    def prune_old(self, *, retention_sec: float = DEFAULT_RETENTION_SEC, max_jobs: int = MAX_STORED_JOBS) -> int:
        if not self.directory.is_dir():
            return 0
        cutoff = time.time() - retention_sec
        removed = 0
        try:
            json_files = sorted(
                self.directory.glob("*.json"),
                key=lambda p: p.stat().st_mtime if p.exists() else 0.0,
                reverse=True,
            )
        except OSError:
            return 0
        for idx, path in enumerate(json_files):
            try:
                mtime = path.stat().st_mtime
            except OSError:
                continue
            if idx < max_jobs and mtime >= cutoff:
                continue
            data = _read_json_safe(path)
            if data and data.get("status") == "running" and _pid_is_alive(data.get("server_pid")):
                continue
            try:
                path.unlink(missing_ok=True)
                self.events_path(path.stem).unlink(missing_ok=True)
                removed += 1
            except OSError:
                pass
        return removed


def wait_for_job_file(
    job_id: str,
    *,
    jobs_dir: Path | None = None,
    timeout_sec: float = 3600.0,
    poll_interval_sec: float = 0.3,
    startup_grace_sec: float = 8.0,
) -> dict[str, Any]:
    """Block efficiently until an async Codex job reaches a terminal state.

    Uses zero LLM tokens and zero MCP calls while waiting, checking file mtime locally.
    """
    store = JobStore(jobs_dir)
    path = store.state_path(job_id)
    deadline = time.monotonic() + max(1.0, float(timeout_sec))
    grace_deadline = time.monotonic() + max(1.0, float(startup_grace_sec))
    interval = max(0.05, min(2.0, float(poll_interval_sec)))
    last_mtime_ns: int | None = None
    last_data: dict[str, Any] | None = None
    last_orphan_check = 0.0

    while True:
        now = time.monotonic()
        try:
            st = path.stat()
            mtime_ns = st.st_mtime_ns
        except OSError:
            mtime_ns = None

        if mtime_ns is None:
            if now >= grace_deadline or now >= deadline:
                return {
                    "job_id": job_id,
                    "status": "not_found",
                    "error": f"Job state file not found for job_id='{job_id}' in {store.directory}",
                }
            time.sleep(min(interval, max(0.05, grace_deadline - now)))
            continue

        should_read = (mtime_ns != last_mtime_ns) or (now - last_orphan_check >= 3.0)
        if should_read:
            last_mtime_ns = mtime_ns
            last_orphan_check = now
            data = store.read_job(job_id, check_orphan=True)
            if data is not None:
                last_data = data
                if data.get("status") in TERMINAL_STATUSES:
                    return data

        if now >= deadline:
            snapshot = dict(last_data or {"job_id": job_id, "status": "running"})
            snapshot["wait_timed_out"] = True
            return snapshot

        time.sleep(min(interval, max(0.05, deadline - now)))


def run_wait_cli(
    job_id: str,
    *,
    jobs_dir: Path | None = None,
    timeout_sec: float = 3600.0,
    poll_interval_sec: float = 0.3,
) -> int:
    """CLI entrypoint for `run_server.py --wait <job_id>`."""
    result = wait_for_job_file(
        job_id,
        jobs_dir=jobs_dir,
        timeout_sec=timeout_sec,
        poll_interval_sec=poll_interval_sec,
    )
    compact = dict(result)
    res_obj = compact.get("result")
    if isinstance(res_obj, dict) and isinstance(res_obj.get("text"), str) and len(res_obj["text"]) > 12000:
        res_copy = dict(res_obj)
        res_copy["text"] = res_copy["text"][:12000] + "\n...[truncated; inspect via codex_task_status]"
        compact["result"] = res_copy
    print(json.dumps(compact, ensure_ascii=False, indent=2))
    sys.stdout.flush()
    status = compact.get("status")
    if status == "completed":
        return 0
    if compact.get("wait_timed_out"):
        return 124
    return 1
