"""Regression tests for antigravity-codex-mcp v3.0 architecture upgrades."""

from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

from codex_mcp import (
    CodexAppServerClient,
    JobStore,
    LiveCommandServer,
    apply_policy,
    wait_for_job_file,
)
from codex_mcp.client import _describe_item, _redact_sensitive
import run_server


class TestV3JobStoreAndWaiter(unittest.TestCase):
    def test_atomic_write_events_and_zero_polling_waiter(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            jobs_dir = Path(tmp) / "jobs"
            store = JobStore(jobs_dir)
            job_id = "job1234567"
            store.write_job(
                {
                    "job_id": job_id,
                    "status": "running",
                    "model": "gpt-6.2-astra",
                    "reasoning_effort": "low",
                    "started_at_ts": time.time(),
                    "progress_note": "starting",
                    "server_pid": os.getpid(),
                }
            )
            store.append_event(job_id, {"kind": "commandExecution", "label": "Run: pytest"})

            def _complete_soon() -> None:
                time.sleep(0.25)
                store.append_event(job_id, {"kind": "lifecycle", "label": "Task completed", "status": "completed"})
                store.write_job(
                    {
                        "job_id": job_id,
                        "status": "completed",
                        "model": "gpt-6.2-astra",
                        "reasoning_effort": "low",
                        "started_at_ts": time.time() - 1,
                        "progress_note": "All green",
                        "result": {"text": "Done", "changed_files": []},
                        "server_pid": os.getpid(),
                    }
                )

            t = threading.Thread(target=_complete_soon, daemon=True)
            t.start()
            t0 = time.monotonic()
            final = wait_for_job_file(job_id, jobs_dir=jobs_dir, timeout_sec=5.0, poll_interval_sec=0.05)
            elapsed = time.monotonic() - t0
            t.join(timeout=2)

            self.assertEqual(final["status"], "completed")
            self.assertLess(elapsed, 2.0)
            events = store.read_events(job_id)
            self.assertEqual(len(events), 2)
            self.assertEqual(events[0]["label"], "Run: pytest")

    def test_orphan_detection_when_owner_pid_dead(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            jobs_dir = Path(tmp) / "jobs"
            store = JobStore(jobs_dir)
            store.write_job(
                {
                    "job_id": "deadpid01",
                    "status": "running",
                    "server_pid": 99999999,
                    "started_at_ts": time.time(),
                }
            )
            with patch("codex_mcp.job_store._pid_is_alive", return_value=False):
                res = wait_for_job_file("deadpid01", jobs_dir=jobs_dir, timeout_sec=3.0, poll_interval_sec=0.05)
            self.assertEqual(res["status"], "orphaned")
            self.assertIn("exited before job finished", res["error"])


class TestV3WorkspacePolicyAndWriterGuard(unittest.TestCase):
    def test_workspace_policy_enforces_pinned_thread_and_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp)
            (ws / ".git").mkdir()
            (ws / ".codex-mcp-policy.json").write_text(
                json.dumps(
                    {
                        "pinned_thread_id": "thread-fixed-001",
                        "enforce_pinned_thread": True,
                        "default_model": "gpt-6.2-astra",
                        "default_reasoning_effort": "low",
                        "allow_sandbox": ["read-only", "workspace-write"],
                    }
                ),
                encoding="utf-8",
            )
            with patch.dict(os.environ, {"CODEX_MCP_GLOBAL_POLICY": str(ws / "none.json")}):
                model, effort, tid, _pol = apply_policy(
                    cwd=str(ws),
                    model=None,
                    reasoning_effort=None,
                    sandbox="workspace-write",
                    thread_id=None,
                )
                self.assertEqual(model, "gpt-6.2-astra")
                self.assertEqual(effort, "low")
                self.assertEqual(tid, "thread-fixed-001")

                with self.assertRaisesRegex(ValueError, "pins thread_id 'thread-fixed-001'"):
                    apply_policy(
                        cwd=str(ws),
                        model="gpt-6.2-astra",
                        reasoning_effort="low",
                        sandbox="workspace-write",
                        thread_id="other-thread-999",
                    )

    def test_concurrent_workspace_writer_is_blocked_with_clear_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp) / "repo"
            ws.mkdir()
            jobs_dir = Path(tmp) / "jobs"
            tel_file = Path(tmp) / "telemetry.jsonl"
            with patch.dict(os.environ, {"CODEX_TELEMETRY_FILE": str(tel_file)}):
                client = CodexAppServerClient(jobs_dir=jobs_dir)
                started = threading.Event()
                release = threading.Event()

                def _slow_turn(**kwargs):
                    started.set()
                    release.wait(timeout=5.0)
                    return {
                        "status": "completed",
                        "thread_id": "t-1",
                        "turn_id": "u-1",
                        "model": "gpt-6.2-astra",
                        "reasoning_effort": "low",
                        "service_tier": "priority",
                        "sandbox": "workspace-write",
                        "cwd": str(ws),
                        "duration_ms": 50,
                        "token_usage": None,
                        "text": "ok",
                    }

                try:
                    with patch.object(client, "_execute_turn", side_effect=_slow_turn):
                        job = client.start_task(prompt="task 1", cwd=str(ws), sandbox="workspace-write")
                        self.assertTrue(started.wait(timeout=3.0))
                        self.assertIn("--wait", job["wait_command"])
                        with self.assertRaisesRegex(RuntimeError, "already has an active writer"):
                            client.start_task(prompt="task 2", cwd=str(ws), sandbox="workspace-write")
                        release.set()
                        done = client.wait_task(job["job_id"], max_wait_sec=5.0)
                        self.assertEqual(done["status"], "completed")
                finally:
                    client.shutdown()


class TestV3EventDescriptionAndRedaction(unittest.TestCase):
    def test_describe_item_extracts_command_and_redacts_secrets(self) -> None:
        label = _describe_item(
            "commandExecution",
            {"command": "zsh -lc 'API_KEY=supersecret123 npm --prefix frontend test'", "exitCode": 0},
            completed=True,
        )
        self.assertIn("Done (0):", label)
        self.assertIn("npm --prefix frontend test", label)
        self.assertNotIn("supersecret123", label)
        self.assertIn("API_KEY=***", label)

        edit_label = _describe_item(
            "fileChange",
            {"changes": [{"path": "frontend/app/A.tsx"}, {"path": "frontend/app/B.tsx"}, {"path": "frontend/app/C.tsx"}]},
            completed=False,
        )
        self.assertEqual(edit_label, "Editing: A.tsx, B.tsx (+1)")
        self.assertEqual(_redact_sensitive("Bearer sk-abcdef1234567890"), "Bearer ***")


class TestV3LiveServerAndMcpTools(unittest.TestCase):
    def test_live_server_http_sse_and_csrf_protection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            jobs_dir = Path(tmp) / "jobs"
            tel_file = Path(tmp) / "telemetry.jsonl"
            with patch.dict(os.environ, {"CODEX_TELEMETRY_FILE": str(tel_file)}):
                client = CodexAppServerClient(jobs_dir=jobs_dir)
                client.job_store.write_job(
                    {
                        "job_id": "livejob001",
                        "status": "completed",
                        "model": "gpt-6.2-astra",
                        "reasoning_effort": "low",
                        "cwd": tmp,
                        "progress_note": "Finished",
                        "started_at_ts": time.time() - 5,
                        "server_pid": os.getpid(),
                    }
                )
                live = LiveCommandServer(client, port=0)
                url = live.start(allow_fallback_port=True)
                try:
                    with urllib.request.urlopen(f"{url}/api/ping", timeout=3) as resp:
                        ping = json.loads(resp.read().decode("utf-8"))
                        self.assertTrue(ping["ok"])
                        self.assertEqual(ping["app"], "codex-live-command-center")

                    with urllib.request.urlopen(f"{url}/api/state", timeout=3) as resp:
                        st = json.loads(resp.read().decode("utf-8"))
                        self.assertEqual(st["jobs"][0]["job_id"], "livejob001")

                    with urllib.request.urlopen(f"{url}/api/jobs/livejob001", timeout=3) as resp:
                        detail = json.loads(resp.read().decode("utf-8"))
                        self.assertEqual(detail["job"]["status"], "completed")

                    # Telemetry-only history record is also surfaced seamlessly in /api/state and /api/jobs/<call_id>
                    cid = client.telemetry.start_call(
                        tool="codex_run_task",
                        model="gpt-6.2-astra",
                        reasoning_effort="low",
                        sandbox="workspace-write",
                        cwd=tmp,
                        prompt="historical run",
                        thread_id="t-hist",
                    )
                    client.telemetry.finish_call(cid, status="completed", duration_ms=120, summary_preview="Historical summary")
                    with urllib.request.urlopen(f"{url}/api/state", timeout=3) as resp:
                        st2 = json.loads(resp.read().decode("utf-8"))
                        self.assertIn(cid, {j["job_id"] for j in st2["jobs"]})
                    with urllib.request.urlopen(f"{url}/api/jobs/{cid}", timeout=3) as resp:
                        hist_detail = json.loads(resp.read().decode("utf-8"))
                        self.assertEqual(hist_detail["job"]["summary_preview"], "Historical summary")

                    # Mutation without X-Codex-Live header must be rejected with 403
                    req = urllib.request.Request(f"{url}/api/threads/reset", data=b"{}", method="POST")
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        urllib.request.urlopen(req, timeout=3)
                    self.assertEqual(ctx.exception.code, 403)
                    ctx.exception.close()

                    # SSE stream sends initial snapshot event
                    with urllib.request.urlopen(f"{url}/api/stream", timeout=3) as resp:
                        first_line = resp.readline().decode("utf-8").strip()
                        self.assertEqual(first_line, "event: snapshot")
                finally:
                    live.stop()
                    client.shutdown()

    def test_mcp_exposes_v3_tools_and_card_binding(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tel_file = Path(tmp) / "telemetry.jsonl"
            with patch.dict(os.environ, {"CODEX_TELEMETRY_FILE": str(tel_file)}):
                client = CodexAppServerClient(jobs_dir=Path(tmp) / "jobs")
                try:
                    tools_res = run_server.handle_message(client, {"method": "tools/list"})
                    names = {t["name"]: t for t in tools_res["tools"]}
                    self.assertIn("codex_wait_task", names)
                    self.assertIn("codex_list_jobs", names)
                    self.assertIn("codex_open_live_app", names)
                    self.assertEqual(names["codex_start_task"]["_meta"]["ui"]["resourceUri"], run_server.CARD_URI)

                    res_list = run_server.handle_message(client, {"method": "resources/list"})
                    uris = {r["uri"] for r in res_list["resources"]}
                    self.assertIn(run_server.CARD_URI, uris)
                    self.assertIn(run_server.SIDEBAR_URI, uris)
                    self.assertIn(run_server.DASHBOARD_URI, uris)
                finally:
                    client.shutdown()


if __name__ == "__main__":
    unittest.main()
