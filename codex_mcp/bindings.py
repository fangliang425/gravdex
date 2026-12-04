"""Gravdex Session Binding Store, Antigravity Session Cache & Bidirectional Bridge Bus.

Persists visual Antigravity <-> Codex session bindings, sanitized Antigravity session
metadata, and the bidirectional message feed locally under ~/.gemini/config/.
All file writes are atomic (tmp + os.replace) and thread-safe.
"""

from __future__ import annotations

from collections import deque
from datetime import datetime
import json
import os
from pathlib import Path
import threading
import time
from typing import Any, Callable
import uuid


_CONFIG_DIR = Path.home() / ".gemini" / "config"
MAX_BRIDGE_MESSAGES = 400


def _now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _norm_cwd(cwd: str | None) -> str:
    if not cwd:
        return ""
    try:
        return str(Path(cwd).expanduser().resolve())
    except OSError:
        return os.path.abspath(os.path.expanduser(cwd))


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    raw = json.dumps(payload, ensure_ascii=False, indent=2)
    try:
        tmp.write_text(raw, encoding="utf-8")
        os.replace(tmp, path)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


def _read_json_file(path: Path) -> dict[str, Any] | None:
    try:
        if not path.is_file():
            return None
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def load_antigravity_projects(projects_dir: Path | None = None) -> dict[str, dict[str, str]]:
    """Read local ~/.gemini/config/projects/*.json mapping project_id -> {name, path}."""
    base = projects_dir or (_CONFIG_DIR / "projects")
    out: dict[str, dict[str, str]] = {}
    if not base.is_dir():
        return out
    for fp in base.glob("*.json"):
        data = _read_json_file(fp)
        if not data:
            continue
        pid = str(data.get("id") or fp.stem).strip()
        name = str(data.get("name") or "").strip()
        ws_path = ""
        resources = ((data.get("projectResources") or {}).get("resources")) or []
        if isinstance(resources, list):
            for res in resources:
                if not isinstance(res, dict):
                    continue
                gf = res.get("gitFolder") or res.get("folder") or {}
                uri = str(gf.get("folderUri") or gf.get("path") or "").strip()
                if uri.startswith("file://"):
                    ws_path = uri[len("file://") :]
                    break
                if uri:
                    ws_path = uri
                    break
        if pid:
            out[pid] = {"id": pid, "name": name or (Path(ws_path).name if ws_path else pid[:8]), "path": ws_path}
    return out


class SessionBindingStore:
    """Thread-safe manager for Gravdex visual session wires and bidirectional messages."""

    def __init__(
        self,
        *,
        bindings_path: Path | None = None,
        agy_sessions_path: Path | None = None,
        messages_path: Path | None = None,
        runtime_ctx_path: Path | None = None,
        projects_dir: Path | None = None,
    ) -> None:
        env_bind = os.environ.get("GRAVDEX_BINDINGS_FILE", "").strip()
        env_agy = os.environ.get("GRAVDEX_AGY_SESSIONS_FILE", "").strip()
        env_msg = os.environ.get("GRAVDEX_MESSAGES_FILE", "").strip()
        env_ctx = os.environ.get("GRAVDEX_RUNTIME_CTX_FILE", "").strip()

        self.bindings_path = bindings_path or (Path(env_bind) if env_bind else _CONFIG_DIR / "gravdex-bindings.json")
        self.agy_sessions_path = agy_sessions_path or (
            Path(env_agy) if env_agy else _CONFIG_DIR / "gravdex-agy-sessions.json"
        )
        self.messages_path = messages_path or (Path(env_msg) if env_msg else _CONFIG_DIR / "gravdex-messages.jsonl")
        self.runtime_ctx_path = runtime_ctx_path or (
            Path(env_ctx) if env_ctx else _CONFIG_DIR / "gravdex-runtime-ctx.json"
        )
        self.projects_dir = projects_dir
        self._lock = threading.Lock()
        self._listeners: list[Callable[[str, dict[str, Any]], None]] = []

    def subscribe(self, listener: Callable[[str, dict[str, Any]], None]) -> Callable[[], None]:
        with self._lock:
            self._listeners.append(listener)

        def _unsub() -> None:
            with self._lock:
                if listener in self._listeners:
                    self._listeners.remove(listener)

        return _unsub

    def _emit(self, event_type: str, payload: dict[str, Any]) -> None:
        with self._lock:
            listeners = list(self._listeners)
        for fn in listeners:
            try:
                fn(event_type, payload)
            except Exception:
                pass

    def _load_doc_locked(self) -> dict[str, Any]:
        doc = _read_json_file(self.bindings_path) or {}
        bindings = doc.get("bindings")
        if not isinstance(bindings, list):
            bindings = []
        disabled_convs = doc.get("disabled_conversations")
        if not isinstance(disabled_convs, list):
            disabled_convs = []
        disabled_ws = doc.get("disabled_workspaces")
        if not isinstance(disabled_ws, list):
            disabled_ws = []
        return {
            "version": 1,
            "bindings": [b for b in bindings if isinstance(b, dict)],
            "disabled_conversations": [str(x) for x in disabled_convs if isinstance(x, str) and x.strip()],
            "disabled_workspaces": [str(x) for x in disabled_ws if isinstance(x, str) and x.strip()],
            "updated_at": doc.get("updated_at") or _now_iso(),
        }

    def _save_doc_locked(self, doc: dict[str, Any]) -> None:
        doc["updated_at"] = _now_iso()
        _atomic_write_json(self.bindings_path, doc)

    def get_state(self) -> dict[str, Any]:
        with self._lock:
            return self._load_doc_locked()

    def list_bindings(self) -> list[dict[str, Any]]:
        return list(self.get_state().get("bindings") or [])

    def get_binding(self, binding_id: str) -> dict[str, Any] | None:
        for b in self.list_bindings():
            if b.get("id") == binding_id:
                return dict(b)
        return None

    def upsert_binding(
        self,
        *,
        agy_conversation_id: str,
        codex_thread_id: str,
        agy_title: str = "",
        codex_title: str = "",
        cwd: str = "",
        model: str | None = None,
        reasoning_effort: str | None = None,
        enabled: bool = True,
    ) -> dict[str, Any]:
        agy_id = agy_conversation_id.strip()
        codex_id = codex_thread_id.strip()
        if not agy_id:
            raise ValueError("agy_conversation_id is required.")
        if not codex_id:
            raise ValueError("codex_thread_id is required.")
        norm_cwd = _norm_cwd(cwd) if cwd else ""
        now = _now_iso()

        with self._lock:
            doc = self._load_doc_locked()
            bindings: list[dict[str, Any]] = doc["bindings"]
            existing: dict[str, Any] | None = None
            for b in bindings:
                if b.get("agy_conversation_id") == agy_id:
                    existing = b
                    break

            if existing is not None:
                existing["codex_thread_id"] = codex_id
                if agy_title:
                    existing["agy_title"] = agy_title
                if codex_title:
                    existing["codex_title"] = codex_title
                if norm_cwd:
                    existing["cwd"] = norm_cwd
                if model is not None:
                    existing["model"] = model or None
                if reasoning_effort is not None:
                    existing["reasoning_effort"] = reasoning_effort or None
                existing["enabled"] = bool(enabled)
                existing["updated_at"] = now
                record = dict(existing)
            else:
                record = {
                    "id": f"wire-{uuid.uuid4().hex[:8]}",
                    "agy_conversation_id": agy_id,
                    "agy_title": agy_title or agy_id[:8],
                    "codex_thread_id": codex_id,
                    "codex_title": codex_title or codex_id[:8],
                    "cwd": norm_cwd,
                    "model": model or None,
                    "reasoning_effort": reasoning_effort or None,
                    "enabled": bool(enabled),
                    "created_at": now,
                    "updated_at": now,
                    "last_activity_at": None,
                    "message_count": 0,
                }
                bindings.insert(0, record)

            # Re-enabling a wire clears any disabled mark on that Antigravity conversation
            if enabled and agy_id in doc["disabled_conversations"]:
                doc["disabled_conversations"] = [x for x in doc["disabled_conversations"] if x != agy_id]

            self._save_doc_locked(doc)

        self._emit("topology", {"action": "upsert", "binding": record})
        return record

    def delete_binding(self, binding_id: str) -> dict[str, Any]:
        bid = binding_id.strip()
        with self._lock:
            doc = self._load_doc_locked()
            before = len(doc["bindings"])
            doc["bindings"] = [b for b in doc["bindings"] if b.get("id") != bid]
            removed = len(doc["bindings"]) < before
            if not removed:
                raise ValueError(f"Unknown binding id: {bid}")
            self._save_doc_locked(doc)
        self._emit("topology", {"action": "delete", "binding_id": bid})
        return {"deleted": True, "binding_id": bid}

    def set_conversation_disabled(self, agy_conversation_id: str, disabled: bool) -> dict[str, Any]:
        agy_id = agy_conversation_id.strip()
        if not agy_id:
            raise ValueError("agy_conversation_id is required.")
        with self._lock:
            doc = self._load_doc_locked()
            disabled_set = set(doc["disabled_conversations"])
            if disabled:
                disabled_set.add(agy_id)
            else:
                disabled_set.discard(agy_id)
            doc["disabled_conversations"] = sorted(disabled_set)
            for b in doc["bindings"]:
                if b.get("agy_conversation_id") == agy_id:
                    b["enabled"] = not disabled
                    b["updated_at"] = _now_iso()
            self._save_doc_locked(doc)
        res = {"agy_conversation_id": agy_id, "disabled": bool(disabled)}
        self._emit("topology", {"action": "toggle", **res})
        return res

    def _infer_recent_agy_conversation(self, cwd: str | None) -> str | None:
        norm = _norm_cwd(cwd)
        if not norm:
            return None
        ctx = _read_json_file(self.runtime_ctx_path)
        if not ctx:
            return None
        by_cwd = ctx.get("by_cwd")
        if not isinstance(by_cwd, dict):
            return None
        entry = by_cwd.get(norm)
        if not isinstance(entry, dict):
            return None
        ts = float(entry.get("updated_at_ts") or 0)
        if ts > 0 and (time.time() - ts) > 300:
            return None
        cid = str(entry.get("conversation_id") or "").strip()
        return cid or None

    def resolve_binding(
        self,
        *,
        agy_conversation_id: str | None = None,
        cwd: str | None = None,
    ) -> dict[str, Any] | None:
        """Resolve active Antigravity <-> Codex binding.

        Raises PermissionError if Codex collaboration is explicitly disabled for the
        active Antigravity conversation or workspace.
        """
        doc = self.get_state()
        bindings = doc.get("bindings") or []
        disabled_convs = set(doc.get("disabled_conversations") or [])
        disabled_ws = {_norm_cwd(w) for w in (doc.get("disabled_workspaces") or []) if w}

        norm = _norm_cwd(cwd)
        if norm and norm in disabled_ws:
            raise PermissionError(
                f"Gravdex: Workspace '{norm}' has Codex collaboration disabled. Re-enable it in Gravdex."
            )

        effective_agy_id = (agy_conversation_id or "").strip() or self._infer_recent_agy_conversation(norm)
        if effective_agy_id:
            if effective_agy_id in disabled_convs:
                raise PermissionError(
                    f"Gravdex: Antigravity conversation '{effective_agy_id}' has Codex collaboration disabled."
                )
            for b in bindings:
                if b.get("agy_conversation_id") == effective_agy_id:
                    if not b.get("enabled", True):
                        raise PermissionError(
                            f"Gravdex: Wire '{b.get('id')}' for conversation '{effective_agy_id}' is paused."
                        )
                    return dict(b)

        # Fallback: single active binding matching the same workspace cwd
        if norm:
            cwd_matches = [
                dict(b)
                for b in bindings
                if b.get("enabled", True) and _norm_cwd(b.get("cwd")) == norm
            ]
            if len(cwd_matches) == 1:
                return cwd_matches[0]
            if len(cwd_matches) > 1:
                # Pick most recently active/updated binding for this workspace
                cwd_matches.sort(
                    key=lambda x: str(x.get("last_activity_at") or x.get("updated_at") or ""),
                    reverse=True,
                )
                return cwd_matches[0]
        return None

    def list_agy_sessions(self) -> list[dict[str, Any]]:
        """Read cached Antigravity sessions enriched with project paths and wire state."""
        raw = _read_json_file(self.agy_sessions_path) or {}
        sessions_raw = raw.get("conversations")
        if not isinstance(sessions_raw, list):
            sessions_raw = []
        projects = load_antigravity_projects(self.projects_dir)
        doc = self.get_state()
        disabled_convs = set(doc.get("disabled_conversations") or [])
        by_agy = {str(b.get("agy_conversation_id")): b for b in (doc.get("bindings") or [])}

        seen: set[str] = set()
        out: list[dict[str, Any]] = []
        for item in sessions_raw:
            if not isinstance(item, dict):
                continue
            cid = str(item.get("id") or "").strip()
            if not cid or cid in seen:
                continue
            seen.add(cid)
            pid = str(item.get("project_id") or "").strip()
            proj = projects.get(pid) or {}
            ws_path = str(item.get("workspace_path") or proj.get("path") or "").strip()
            proj_name = str(item.get("project_name") or proj.get("name") or (Path(ws_path).name if ws_path else "")).strip()
            title = str(item.get("title") or item.get("summary") or cid[:8]).strip()
            wire = by_agy.get(cid)
            out.append(
                {
                    "id": cid,
                    "title": title,
                    "summary": str(item.get("summary") or "").strip(),
                    "project_id": pid,
                    "project_name": proj_name or "Workspace",
                    "workspace_path": ws_path,
                    "run_state": str(item.get("run_state") or "RUN_STATE_IDLE"),
                    "update_time": str(item.get("update_time") or ""),
                    "disabled": cid in disabled_convs,
                    "binding_id": wire.get("id") if wire else None,
                    "codex_thread_id": wire.get("codex_thread_id") if wire else None,
                }
            )

        # Ensure any bound Antigravity session not yet in cache still appears cleanly
        for b in doc.get("bindings") or []:
            cid = str(b.get("agy_conversation_id") or "").strip()
            if cid and cid not in seen:
                seen.add(cid)
                ws_path = str(b.get("cwd") or "")
                out.append(
                    {
                        "id": cid,
                        "title": str(b.get("agy_title") or cid[:8]),
                        "summary": "",
                        "project_id": "",
                        "project_name": Path(ws_path).name if ws_path else "Workspace",
                        "workspace_path": ws_path,
                        "run_state": "RUN_STATE_IDLE",
                        "update_time": str(b.get("updated_at") or ""),
                        "disabled": cid in disabled_convs,
                        "binding_id": b.get("id"),
                        "codex_thread_id": b.get("codex_thread_id"),
                    }
                )
        return out

    def save_agy_sessions(self, conversations: list[dict[str, Any]]) -> None:
        payload = {
            "updated_at": _now_iso(),
            "conversations": conversations,
        }
        _atomic_write_json(self.agy_sessions_path, payload)
        self._emit("topology", {"action": "agy_sessions_updated", "count": len(conversations)})

    def append_message(
        self,
        *,
        binding_id: str | None,
        agy_conversation_id: str | None,
        codex_thread_id: str | None,
        direction: str,
        content: str,
        status: str = "completed",
        job_id: str | None = None,
        model: str | None = None,
        reasoning_effort: str | None = None,
        duration_ms: int | None = None,
        changed_files_count: int = 0,
    ) -> dict[str, Any]:
        msg = {
            "id": f"msg-{uuid.uuid4().hex[:10]}",
            "ts": _now_iso(),
            "ts_ms": int(time.time() * 1000),
            "binding_id": binding_id,
            "agy_conversation_id": agy_conversation_id,
            "codex_thread_id": codex_thread_id,
            "direction": direction,
            "status": status,
            "job_id": job_id,
            "model": model,
            "reasoning_effort": reasoning_effort,
            "duration_ms": duration_ms,
            "changed_files_count": changed_files_count,
            "content": (content or "").strip()[:4000],
        }
        with self._lock:
            self.messages_path.parent.mkdir(parents=True, exist_ok=True)
            with self.messages_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(msg, ensure_ascii=False) + "\n")
            if binding_id:
                doc = self._load_doc_locked()
                changed = False
                for b in doc["bindings"]:
                    if b.get("id") == binding_id:
                        b["last_activity_at"] = msg["ts"]
                        b["message_count"] = int(b.get("message_count") or 0) + 1
                        changed = True
                        break
                if changed:
                    self._save_doc_locked(doc)
        self._emit("bridge_message", msg)
        return msg

    def list_messages(self, *, binding_id: str | None = None, limit: int = 80) -> list[dict[str, Any]]:
        if not self.messages_path.is_file():
            return []
        buf: deque[dict[str, Any]] = deque(maxlen=max(1, min(limit, MAX_BRIDGE_MESSAGES)))
        try:
            with self.messages_path.open("r", encoding="utf-8") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        rec = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(rec, dict):
                        continue
                    if binding_id and rec.get("binding_id") != binding_id:
                        continue
                    buf.append(rec)
        except OSError:
            return []
        return list(buf)
