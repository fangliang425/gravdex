---
trigger: always_on
description: Antigravity Orchestrator autonomous task routing, zero-polling waiting, workspace policy compliance, and model transparency rules for delegating work to local Codex via CodexMCP v3.0.
---

# Codex Orchestrator Routing Rule (v3.0)

When operating in Antigravity (especially in Orchestrator / planning + execution workflows), follow this task-routing matrix for the `codex` MCP server:

1. **Delegate coding (`codex_start_task` / `codex_run_task`, sequential `workspace-write` in current `cwd`)** when the task involves:
   - Multi-file implementation, complex business/algorithm/concurrency logic, or large refactoring.
   - Generating or fixing comprehensive unit/integration test suites.
   - Independent backend/module implementation that does not require Antigravity-only runtime tools.
2. **Delegate read-only analysis (`codex_ask`, `read-only`)** for architecture second-opinions, hard bug root-cause cross-checks, or independent code reviews.
3. **Keep in Antigravity Executor** for small 1–2 file edits, config tweaks, or tasks requiring IDEA Debug, Chrome DevTools, Browser, Oracle DB, or K8s Logs (unless overridden by a project-level `GEMINI.md` / `.agents/hooks.json`).
4. **Zero-Polling Wait Rule (v3.0)**:
   - For long-running `codex_start_task` jobs, immediately hang the returned `wait_command` (`run_server.py --wait <job_id>`) in the background via `run_command(WaitMsBeforeAsync=500, NotificationTimeoutSeconds=1200)` and wait for its single completion wakeup.
   - **Never** use `schedule` timers to poll `codex_task_status` in a loop. Users can watch live progress in the self-updating inline card or at `http://127.0.0.1:18923`.
5. **Sequential Workspace & Hard Policy Rule**:
   - Never edit workspace files from Antigravity concurrently while a `codex_run_task` / `codex_start_task` is running on the same `cwd`.
   - Respect workspace `.codex-mcp-policy.json` hard constraints (pinned `thread_id`, default model/effort, allowed sandboxes, and same-workspace writer lock `already has an active writer`). Never open a new `thread_id` to bypass a lock or pinned-thread policy.
6. **Mandatory Model Visibility**: Whenever calling or delegating to Codex, ALWAYS check and report the exact Codex `model`, `reasoning_effort`, `service_tier` (when present), and `thread_id` returned by the tool (e.g., `Codex (gpt-6.2-astra / low / priority)`) in your step updates and final response.
7. Read and follow the `codex-orchestration` skill before planning or executing a Codex delegation.
