---
trigger: always_on
description: Antigravity Orchestrator autonomous task routing, zero-polling waiting, Gravdex visual 1-to-1 session wiring compliance, and model transparency rules for delegating work to local Codex via Gravdex.
---

# Codex Orchestrator Routing Rule (Gravdex)

First match the current conversation ID to the Gravdex section of the project’s `GEMINI.md`. Its selected modes take precedence over the default routing below. A discussion-only wire permits only `codex_ask` for complex questions or explicit discussion requests. Never dispatch tasks on it. If both modes are enabled, complete any requested or necessary discussion before delegating authorized work. A request for discussion alone ends with the agreed plan.

When operating in Antigravity (especially in Orchestrator / planning + execution workflows), follow this task-routing matrix for the `codex` MCP server hosted by **Gravdex**:

1. **Delegate coding (`codex_start_task` / `codex_run_task`, sequential `workspace-write` in current `cwd`)** when the task involves:
   - Multi-file implementation, complex business/algorithm/concurrency logic, or large refactoring.
   - Generating or fixing comprehensive unit/integration test suites.
   - Independent backend/module implementation that does not require Antigravity-only runtime tools.
2. **Delegate read-only analysis (`codex_ask`, `read-only`)** for architecture second-opinions, hard bug root-cause cross-checks, or independent code reviews.
3. **Keep in Antigravity Executor** for small 1–2 file edits, config tweaks, or tasks requiring IDE Debug, Chrome DevTools, Browser, or Antigravity-only integrations (unless overridden by project-level `GEMINI.md` or `.agents/hooks.json`).
4. **Zero-Polling Wait Rule**:
   - For long-running `codex_start_task` jobs, immediately run the returned `wait_command` (`"/Applications/Gravdex.app/Contents/MacOS/Gravdex" --wait <job_id>`) in the background via `run_command(WaitMsBeforeAsync=500, NotificationTimeoutSeconds=1200)` and wait for its single kernel `kqueue` completion wakeup.
   - **Never** use `schedule` timers to poll `codex_task_status` in a loop. Users can monitor live progress in the native **Gravdex** macOS window or menu bar popover.
5. **Visual 1-to-1 Wiring, Default-Deny & Sequential Workspace Safety**:
   - Never edit workspace files from Antigravity concurrently while a `codex_run_task` / `codex_start_task` is running on the same `cwd`.
   - Respect Gravdex's strict 1-to-1 same-project session wire and `.codex-mcp-policy.json` constraints. If a conversation is unwired and receives a Gravdex default-deny refusal, stop calling Codex and handle the task in Antigravity or ask the user to connect a wire in Gravdex. Never open a new `thread_id` to bypass a lock or policy.
6. **Mandatory Model Visibility**: Whenever calling or delegating to Codex, ALWAYS check and report the exact Codex `model`, `reasoning_effort`, `service_tier` (when present), and `thread_id` returned by the tool (e.g., `Codex (gpt-6.2-sol / high / priority)`) in your step updates and final response.
7. Read and follow the `codex-orchestration` skill before planning or executing a Codex delegation.
