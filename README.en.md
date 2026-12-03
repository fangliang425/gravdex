<div align="center">

# Antigravity Codex MCP (`antigravity-codex-mcp`) v3.0

**Zero-polling job engine, workspace hard policy guard, self-updating inline status card, and standalone localhost SSE Command Center for delegating coding, refactoring, testing, and code review from Google Antigravity to your local official OpenAI Codex.**

[简体中文](./README.md) · **English**

[![Python](https://img.shields.io/badge/Python-3.11%2B%20(Zero%20Deps)-3776ab?style=flat-square)](https://www.python.org/)
[![Protocol](https://img.shields.io/badge/Protocol-Official%20codex%20app--server-10b981?style=flat-square)](https://openai.com/codex/)
[![MCP Apps](https://img.shields.io/badge/MCP-Tools%20%2B%20SEP--1865%20Apps-6366f1?style=flat-square)](https://modelcontextprotocol.io/)
[![License: MIT](https://img.shields.io/badge/License-MIT-10b981?style=flat-square)](./LICENSE)

</div>

---

## What's New in v3.0.0

- **Zero-Polling Persistent Job Engine (`codex_mcp/job_store.py`)**: Every async job is atomically persisted under `~/.gemini/config/codex-jobs/` with structured `.events.jsonl` streams and owner-PID orphan detection. `codex_start_task` returns a ready-to-run `wait_command` (`run_server.py --wait <job_id>`) that blocks with zero LLM tokens and wakes Antigravity within `0.3s` of completion — eliminating `schedule` polling spam forever.
- **Workspace Hard Policy & Writer Lock (`codex_mcp/policy.py`)**: Drop `.codex-mcp-policy.json` in any repository root (see [examples/codex-mcp-policy.example.json](./examples/codex-mcp-policy.example.json)) to enforce a pinned `thread_id`, default `model` / `reasoning_effort`, allowed `sandbox` modes, and same-workspace concurrent writer blocking (`already has an active writer`).
- **Self-Updating Inline Chat Card (`ui/dist/card.html`)**: Bound via `_meta.ui.resourceUri` to `codex_ask`, `codex_run_task`, `codex_start_task`, `codex_task_status`, and `codex_wait_task`. Auto-polls live progress every `1.5s` while running with the 7-state particle orb, secret-redacted command/file steps, cancel button, and one-click Live Console link.
- **Standalone Localhost SSE Command Center (`http://127.0.0.1:18923`)**: Zero-dependency HTTP + SSE real-time web app auto-started (or reused) alongside the MCP server, or launched independently via `python3 run_server.py --live --open` / double-clicking `Codex Live.command` on macOS. Seamlessly merges live persisted jobs and historical JSONL telemetry, with CSRF/origin protection (`X-Codex-Live: 1`), 5h/weekly quota bars, light/dark toggle, and live thread/app-server controls.

---

## Official Protocol Guarantee · Zero Unofficial Ban or Risk-Control Risk

> [!IMPORTANT]
> **`antigravity-codex-mcp` runs 100% on OpenAI's official local `codex app-server --stdio` protocol.**
> It is **NOT** a reverse-engineered web wrapper, cookie harvester, OAuth hijacker, or third-party proxy pool.

- **Direct Official Binary**: Spawns your locally installed official OpenAI Codex executable (`codex app-server --stdio`).
- **Zero Credential Access**: Never reads, extracts, or transmits cookies, session tokens, or API keys from `~/.codex`.
- **Localhost Only**: The Live Command Center binds strictly to `127.0.0.1` (disable via `CODEX_LIVE_DISABLE=1`, change port via `CODEX_LIVE_PORT`). Zero outbound HTTP calls are made by this server.

---

## Quick Start

### 1. Prerequisites
- **Python 3.11+** (zero external Python dependencies)
- **Official OpenAI Codex** installed and signed in locally (`codex login` or Codex Desktop app)

### 2. Clone & Register MCP Server

```bash
git clone https://github.com/fangliang425/antigravity-codex-mcp.git
```

Add `"codex"` to `~/.gemini/config/mcp_config.json` (see [examples/mcp_config.json](./examples/mcp_config.json)) and verify your environment:

```bash
python3 run_server.py --doctor
```

### 3. Enable v3.0 Orchestrator Rules & Skills (Recommended)
Copy the bundled Rule and Skill into `~/.gemini/config/`:
- Rule: [examples/rules/codex-orchestrator.md](./examples/rules/codex-orchestrator.md) → `~/.gemini/config/rules/codex-orchestrator.md`
- Skill: [examples/skills/codex-orchestration/SKILL.md](./examples/skills/codex-orchestration/SKILL.md) → `~/.gemini/config/skills/codex-orchestration/SKILL.md`
- Optional per-workspace hard policy: [examples/codex-mcp-policy.example.json](./examples/codex-mcp-policy.example.json) → `<your-repo>/.codex-mcp-policy.json`

### 4. Standalone Live Command Center CLI

```bash
# Start & open http://127.0.0.1:18923
python3 run_server.py --live --open

# Zero-polling blocker for an async job
python3 run_server.py --wait <job_id>
```

---

## Development & Testing

```bash
python3 -m unittest discover -s tests -v
npm --prefix ui ci && npm --prefix ui run build
```

See [CHANGELOG.md](./CHANGELOG.md) for full release notes.
