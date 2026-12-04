"""Workspace-level hard policy enforcement for Antigravity x Codex collaboration."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any


POLICY_FILENAME = ".codex-mcp-policy.json"


def _global_policy_path() -> Path:
    env_path = os.environ.get("CODEX_MCP_GLOBAL_POLICY", "").strip()
    if env_path:
        return Path(env_path)
    return Path.home() / ".gemini" / "config" / "codex-mcp-policy.json"


def _read_json_dict(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except (OSError, ValueError):
        return {}


def load_workspace_policy(cwd: str | None) -> dict[str, Any]:
    """Load effective policy by merging optional global policy with nearest workspace policy."""
    merged: dict[str, Any] = _read_json_dict(_global_policy_path())
    if not cwd:
        return merged
    try:
        current = Path(cwd).resolve()
    except OSError:
        return merged
    if not current.is_dir():
        return merged

    found_file: Path | None = None
    for candidate_dir in (current, *current.parents):
        candidate = candidate_dir / POLICY_FILENAME
        if candidate.is_file():
            found_file = candidate
            break
        if (candidate_dir / ".git").exists():
            break

    if found_file is not None:
        local = _read_json_dict(found_file)
        merged.update(local)
        merged["_policy_path"] = str(found_file)
    return merged


def apply_policy(
    *,
    cwd: str | None,
    model: str | None,
    reasoning_effort: str | None,
    sandbox: str,
    thread_id: str | None,
) -> tuple[str | None, str | None, str | None, dict[str, Any]]:
    """Enforce hard workspace policy and return effective (model, reasoning_effort, thread_id, policy)."""
    policy = load_workspace_policy(cwd)
    if not policy:
        return model, reasoning_effort, thread_id, {}

    if bool(policy.get("codex_disabled", False)):
        raise PermissionError(
            "Policy violation: Codex collaboration is disabled for this workspace (.codex-mcp-policy.json)."
        )

    allowed_sandboxes = policy.get("allow_sandbox")
    if isinstance(allowed_sandboxes, list) and allowed_sandboxes:
        if sandbox not in allowed_sandboxes:
            raise ValueError(
                f"Policy violation: sandbox '{sandbox}' is not allowed in this workspace "
                f"(allowed: {', '.join(str(x) for x in allowed_sandboxes)})."
            )

    pinned_thread = policy.get("pinned_thread_id")
    enforce_pinned = bool(policy.get("enforce_pinned_thread", False))
    effective_thread = thread_id
    if isinstance(pinned_thread, str) and pinned_thread.strip():
        pinned_thread = pinned_thread.strip()
        if effective_thread is None or not str(effective_thread).strip():
            effective_thread = pinned_thread
        elif enforce_pinned and effective_thread.strip() != pinned_thread:
            raise ValueError(
                f"Policy violation: workspace pins thread_id '{pinned_thread}', "
                f"refusing request for different thread_id '{effective_thread}'."
            )

    effective_model = model
    if not effective_model and isinstance(policy.get("default_model"), str) and policy["default_model"].strip():
        effective_model = policy["default_model"].strip()

    effective_effort = reasoning_effort
    if (
        not effective_effort
        and isinstance(policy.get("default_reasoning_effort"), str)
        and policy["default_reasoning_effort"].strip()
    ):
        effective_effort = policy["default_reasoning_effort"].strip()

    return effective_model, effective_effort, effective_thread, policy
