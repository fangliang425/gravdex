<div align="center">

<img src="./macos/assets/AppIcon-1024.png" width="112" height="112" alt="Gravdex App Icon" />

# Gravdex

**A pure Swift native macOS control center & MCP bridge for orchestrating your local official OpenAI Codex from Google Antigravity.**

**English** · [简体中文](./README.zh-CN.md)

[![CI](https://github.com/fangliang425/gravdex/actions/workflows/ci.yml/badge.svg)](https://github.com/fangliang425/gravdex/actions/workflows/ci.yml)
[![Platform](https://img.shields.io/badge/macOS-13%2B%20Native-111827?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-Pure%20Native%20(Zero%20Deps)-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-Official%20codex%20app--server-10b981?style=flat-square)](https://openai.com/codex/)
[![License: MIT](https://img.shields.io/badge/License-MIT-3b82f6?style=flat-square)](./LICENSE)

</div>

> [!IMPORTANT]
> **Special Thanks to the Original Author**
>
> Gravdex was born from and deeply inspired by [**`poliucode/antigravity-codex-mcp`**](https://github.com/poliucode/antigravity-codex-mcp) by [**@poliucode**](https://github.com/poliucode).
> The official `codex app-server --stdio` integration model, the Frosted Graphite visual language, the 7-state morphing particle orb, and official rate-limit quota telemetry all trace back to `@poliucode`'s original design. Huge gratitude to the original author for open-sourcing such a thoughtful foundation!
>
> Looking for a **cross-platform Python** version for Windows or Linux? Check out the upstream project [`poliucode/antigravity-codex-mcp`](https://github.com/poliucode/antigravity-codex-mcp) — or feel free to fork Gravdex and adapt its ideas to your own OS and agent stack.

<div align="center">
  <img src="./docs/images/en/overview-dark.png" alt="Gravdex Overview (Dark Mode)" width="96%" />
</div>

<details>
<summary>Preview Light Mode (Frosted Graphite Light)</summary>
<br />
<div align="center">
  <img src="./docs/images/en/overview-light.png" alt="Gravdex Overview (Light Mode)" width="96%" />
</div>
</details>

---

## Highlights

- **Native Swift app**. `Gravdex.app` includes the SwiftUI and Metal interface, the resident MCP server and a lightweight `GravdexHook` client. No additional Python, Node or Electron runtime is required.
- **Visual 1-to-1 Session Wiring & Default-Deny Guard** — Reads local Antigravity project sessions directly from SQLite (`WAL`-safe read-only) on the left and live official Codex `thread/list` threads on the right. Choose a mode for each same-project pair. Cross-process `flock` enforces strict bidirectional uniqueness, and unwired or cross-project conversations fail closed (default-deny).
- **Automatic Idempotent `GEMINI.md` Sync** — Wiring a project automatically maintains a marked `<!-- GRAVDEX:AUTO-WIRE:START -->` block in `<project>/GEMINI.md` (preserving handwritten rules and registering untracked files in `.git/info/exclude`, including linked Git worktrees) and cleanly removes it when disconnected.
- **Per-Wire Live Model, Effort & Speed Controls** — Dynamically reads Codex's live `model/list` (`serviceTiers` + `supportedReasoningEfforts`). Switch Model, Reasoning Effort (`low`–`ultra`), and Speed (`Standard` / `Fast` / `Ultrafast`) independently per wire without restarting `codex app-server`.
- **Event-driven completion**. `codex_wait_task` returns results in chat. For background waiting, run the exact `wait_command` from `codex_start_task`. It watches the job on this wire using macOS `kqueue`.
- **Live Bilingual UI (`EN / 中文`)** — Auto-detects macOS locale on first launch and switches instantaneously between English and Simplified Chinese from the topbar, menu bar popover, or app menu — updating all four tabs, quota labels, menu bar items, quit alerts, and notifications in real time without restarting.
- **Official Protocol Only · Localhost Hardened** — Talks exclusively to your locally installed official OpenAI Codex via `codex app-server --stdio`. Never touches cookies, never proxies traffic, binds strictly to `127.0.0.1` with fail-closed `Host` / `Origin` DNS-rebinding protection, and redacts sensitive secrets from logs and steps.

---

## Visual Tour

### Visual Session Wiring Studio & Bidirectional Bridge
Pair sessions from the same project, edit their collaboration rules and watch active wires light up. The right-hand conversation panel stays open across tabs.

<div align="center">
  <img src="./docs/images/en/wiring-dark.png" alt="Gravdex Visual Session Wiring Studio" width="96%" />
</div>

### Native Menu Bar Popover (Dark & Light)
Closing the main window keeps Gravdex and its MCP server running in the menu bar. Quitting (`⌘Q`) displays a native confirmation that becomes critical when Codex jobs are running. During a Codex restart, `⌘Q` shows progress. Wait for the restart to finish before quitting Gravdex.

<div align="center">
  <img src="./docs/images/en/menubar-popover.png" alt="Gravdex Menu Bar Popover (Dark & Light)" width="78%" />
</div>

<details>
<summary>More Views: Jobs & Diff Inspector · Host & Process Telemetry</summary>
<br />
<div align="center">
  <img src="./docs/images/en/jobs-dark.png" alt="Gravdex Jobs & Diff Inspector" width="96%" />
  <br /><br />
  <img src="./docs/images/en/runtime-dark.png" alt="Gravdex Host & Process Telemetry" width="96%" />
</div>
</details>

---

## Performance Benchmarks

Measured on Apple Silicon macOS (reproducible via `make test` — see `CoreTests`, `HTTPTests`, `LifecycleTests`, and `ProjectWireTests`):

| Subsystem | Baseline / Uncached | Gravdex (v4.2 Native Swift) | Improvement |
| :--- | :--- | :--- | :--- |
| **Settled Idle CPU** | `23.3%` (unpaused canvas + polling) | **`0.0%`** (`0.00s` CPU over 5s idle) | Zero background drain |
| **Resident Memory (RSS)** | Python + WebView stack | **`~42.6 MB`** (single native binary) | Lightweight native |
| **Telemetry Hot Read (`LineCache`)** | `108.2 ms` (cold full JSONL scan) | **`3.85 µs`** (inode + tail cache) | **~28,000× faster** |
| **Process RSS Sampling** | `1.92 ms` (`/bin/ps` subprocess) | **`0.61 µs`** (`proc_pidinfo` syscall) | **~3,199× faster** |
| **Zero-Alloc ISO-8601 Parse** | `449 µs` (`ISO8601DateFormatter`) | **`0.21–0.24 µs`** (UTF-8 byte parser) | **~2,000× faster** |
| **Antigravity Session Catalog (100 rows)** | `6.33 ms` (cold SQLite + annotations) | **`26.5–31.8 µs`** (`kqueue` + WAL stamp) | **~214–239× faster** |
| **Model Catalog Read (24 models)** | `396–447 µs` (disk JSON decode) | **`2.5–3.1 µs`** (stamped memory cache) | **~141–159× faster** |
| **Local HTTP `/api/runtime`** | `10.10 ms` | **`0.15–0.24 ms`** (HTTP/1.1 Keep-Alive) | **~42–68× faster** |
| **Async Job Wakeup (`--wait`)** | `250 ms` (4 Hz `usleep` poll) | **`0.11 ms`** kernel / **`1.7 ms`** CLI stdout | Kernel `EVFILT_VNODE` |
| **CLI Hook Latency (`--hook-no-poll`)** | `16.52 ms` median (max `72.7 ms`) | **`7.92 ms`** median (max `9.06 ms`) | Sub-10 ms guard |

---

## Architecture

```mermaid
flowchart LR
    subgraph AGY["Google Antigravity"]
        ORCH["Planner / Executor<br/>Reads GEMINI.md + Rules"]
        HOOK["Lifecycle Hooks<br/>--hook-sync · --hook-no-poll"]
        WAIT["Background waiter<br/>wait_command"]
    end

    subgraph GRAVDEX["Gravdex.app (Native Swift service and hook)"]
        UI["SwiftUI + Metal Studio<br/>Menu Bar · 4 Tabs · 3D Orb"]
        MCP["Local MCP HTTP Server<br/>127.0.0.1:18923/mcp"]
        CORE["GravdexCore<br/>SQLite WAL · kqueue · flock · GitAudit"]
    end

    CODEX["Official Local OpenAI Codex<br/>codex app-server --stdio<br/>(Direct official process, zero proxy)"]

    ORCH <-->|"MCP stdio"| CARDS["Gravdex --mcp-stdio --inline-cards"]
    CARDS <-->|"Unix socket"| CORE
    HOOK -->|"PreToolUse auto-wire / default-deny"| CORE
    WAIT -.->|"kqueue EVFILT_VNODE (&lt;2ms)"| CORE
    UI <--> CORE
    MCP <--> CORE
    CORE <-->|"Official local JSON-RPC"| CODEX
```

---

## Official Protocol & Security Guarantee

> [!NOTE]
> **100% Official Protocol — Zero Reverse-Engineering, Zero Proxies, Zero Account Risk.**

- **Official Local Binary**: Gravdex spawns your locally installed official OpenAI `codex` binary in `codex app-server --stdio` mode — the exact JSON-RPC transport used by OpenAI's official IDE extensions and Codex Desktop.
- **Zero Credential Handling**: Gravdex never reads, extracts, or transmits ChatGPT cookies, OAuth sessions, or tokens from `~/.codex`. Authentication stays 100% inside official Codex. (Set `CODEX_ALLOW_API_KEY=1` if you explicitly want API-key billing.)
- **Strict Localhost Isolation**: Binds strictly to `127.0.0.1` with fail-closed `Host` and `Origin` validation (`null` and cross-origin requests receive `403 Forbidden`), `job_id` path traversal rejection, POSIX `flock` multi-process locking, and automatic secret redaction for Bearer tokens, JWTs, API keys, and basic-auth URLs.

### Who owns the Codex thread

Gravdex resumes the selected thread before saving a new wire. While Gravdex holds it, a second Codex client using the same local store cannot write to that thread.

- If another app holds the thread, choose **Wait** to retry in the background. You can locate the thread, retry or cancel. Switching windows may leave the thread open. Other wires remain available. Quitting Gravdex cancels unsaved requests.
- If the desktop app keeps the thread open, choose **Restart Codex…** and check the thread and application name (sometimes ChatGPT). Save your work first. Closing the entire app can interrupt other tasks. Confirm **Restart and connect** to check again. If the thread is free, Gravdex connects immediately. Otherwise it requests a normal quit, tries to claim the selected thread and attempts to reopen the app even if the claim fails. Gravdex stops if it cannot identify a single app or confirm the quit in time. It never force-quits the app. Another client may still hold the thread.
- If a save prompt delays quitting, **Stop waiting** appears after 20 seconds. Gravdex waits up to two minutes in total. Reopen the app manually if it quits after the wait ends. After a confirmed quit, Gravdex allows up to eight seconds to claim the thread before reopening the app and up to 12 seconds to confirm launch. A saved wire survives a launch failure.
- No terminal is needed. The optional `Gravdex --restart-codex` command can only show the same confirmation while Gravdex displays an external conflict. Exit code 0 means the prompt opened.
- If a disconnected Gravdex wire still has a turn in progress, **Force takeover** requires confirmation. Gravdex checks the original wire, thread and turn before interrupting that turn, then waits for it to stop. Existing file changes remain. This action leaves the desktop app running.

Pausing keeps ownership. Disconnecting unsubscribes immediately or after the current turn finishes. Quitting or crashing releases the thread. On startup Gravdex tries to resume saved wires. “Waiting for Codex” means the wire is saved but ownership has not been recovered yet.

The menu bar and conversation panel show elapsed time. Questions, synchronous tasks and background jobs use an idle timeout of 1,800 seconds by default. Turn activity renews the timer. Set `timeout_sec` between 10 and 7,200 seconds. A client's own deadline can expire separately. Use `codex_start_task` and `--wait` for long execution tasks. A `--mcp-stdio` child uses the running desktop service when both use the same user and binding registry.

### Where wire history lives

Each connection creates `gravdex/<wire-id>/` in the shared project root. It contains settings in `binding.json`, messages exchanged through Gravdex in `messages.jsonl`, task and synchronous call results in `jobs/` and statistics in `telemetry.jsonl`. The conversation panel shows the latest 1,000 messages for the selected wire. Each folder has its own Git ignore rules. File sharing and cloud sync services may still copy it.

Pausing keeps the history. Disconnecting shows the exact folder to be deleted. Cancel keeps the connection and data. Confirm permanently removes that entire folder, including files you added yourself. Running tasks may continue. Reconnecting allocates a new ID. The original Codex and Antigravity sessions are preserved.

`~/.gemini/config/` stores the routing index, session catalog, preferences, hook signing key and hashes for deduplicating instructions. The index holds wire IDs, project paths, endpoints, enabled flags and checksums. Each wire has a readable `rules.md`. Edit rules in Gravdex. The verified `binding.json` supplies the actual instructions.

---

## Quick Start

### 1. Prerequisites
- **macOS 13.0+** (Ventura / Sonoma / Sequoia; Apple Silicon & Intel supported)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **Official OpenAI Codex** installed and authenticated locally (`codex login` or Codex Desktop app)

### 2. Clone, Build & Install

```bash
git clone https://github.com/fangliang425/gravdex.git
cd gravdex

# Build Gravdex.app and atomically install to /Applications/Gravdex.app
make install

# Launch Gravdex (hosts http://127.0.0.1:18923/mcp immediately)
open /Applications/Gravdex.app
```

> `make install` compiles a standalone ad-hoc-signed `/Applications/Gravdex.app` using APFS atomic swap (`renameatx_np` + `RENAME_SWAP`) with strict signature verification and automatic rollback on failure.

### 3. Connect Antigravity MCP

Add the `codex` server to `~/.gemini/config/mcp_config.json` (full template in [examples/mcp_config.json](./examples/mcp_config.json)):

```json
{
  "mcpServers": {
    "codex": {
      "command": "/Applications/Gravdex.app/Contents/MacOS/Gravdex",
      "args": ["--mcp-stdio", "--inline-cards"],
      "timeoutSeconds": 1800,
      "enabled": true,
      "tools": {
        "codex_ask": { "eager": true },
        "codex_wait_task": { "eager": true }
      }
    }
  }
}
```

When upgrading, remove only the `codex` server’s `serverUrl` and merge these settings with existing tool permissions. HTTP and plain stdio retain synchronous replies.

### 4. Install the required hooks and optional orchestrator rules

Copy or merge the bundled templates into `~/.gemini/config/`:

- **Lifecycle & Anti-Polling Hooks**: [examples/hooks.json](./examples/hooks.json) → `~/.gemini/config/hooks.json`
- **Orchestrator Routing Rule**: [examples/rules/codex-orchestrator.md](./examples/rules/codex-orchestrator.md) → `~/.gemini/config/rules/codex-orchestrator.md`
- **Delegation Playbook Skill**: [examples/skills/codex-orchestration/SKILL.md](./examples/skills/codex-orchestration/SKILL.md) → `~/.gemini/config/skills/codex-orchestration/SKILL.md`
- **Optional Per-Repo Policy**: [examples/codex-mcp-policy.example.json](./examples/codex-mcp-policy.example.json) → `<your-repo>/.codex-mcp-policy.json`

### 5. Run Self-Check & Wire a Project

```bash
/Applications/Gravdex.app/Contents/MacOS/Gravdex --doctor
```

In **Wiring**, pick an Antigravity session and a Codex thread from the same project. Select one or both modes. Edit or reset either instruction beside its checkbox. The wire and project file change only on confirmation.

- **Delegate work** (default for existing wires) lets Antigravity plan and verify authorized work that Codex implements and tests.
- **Challenge the plan** invites Codex through `codex_ask` only for complex decisions or an explicit request. Exchange evidence and counterexamples until both parties agree. Resolve deadlocks with a testable condition or a missing user decision. With this mode alone, task dispatch is blocked and direct messages are read-only.
- With both enabled, finish any necessary discussion before delegating authorized work. A request for discussion alone ends with the plan.

Edit a wire below the canvas or from the conversation header. `GEMINI.md` contains one generic block with no individual IDs or rules. Handwritten text stays intact. Repair damaged markers and retry with the GEMINI.md button.

Configure `SessionStart`, `PreInvocation` and `PreToolUse` with [hooks.json](./examples/hooks.json). Before model invocation, Gravdex matches the host-provided `conversationId` and project to one wire, injecting only changed instructions for that conversation. The tool hook checks the rule revision and signs the call. Both HTTP and stdio verify the signature, arguments, endpoints and job ownership. Missing identity, conflicting IDs, paused wires and stale calls are rejected. Unscoped wait commands and shared message logs are no longer used.

### Read both sides of the conversation in Antigravity

In the Antigravity desktop app with [MCP Apps](https://antigravity.google/docs/mcp-apps/), the purple card shows the question as soon as Gravdex submits it. The final view pairs that question with the green Codex reply, even when earlier steps collapse under “Worked for”. Long messages scroll within each card.

`codex_ask` and `codex_run_task` submit one turn. Antigravity follows the receipt with `codex_wait_task` on the same wire. If a wait expires, wait again with the same `job_id`. Never resend the prompt. Background jobs keep their native IDs and wait commands. An app-only helper, `gravdex_receipt_view`, returns a single boolean to retire the temporary view. It cannot retrieve messages.

Receipts belong to the current MCP process. Refresh only after collecting replies. If the client restarts or stops waiting, check that wire’s jobs and history in Gravdex. Old messages are not backfilled. CLI and IDE clients still receive text results.

**Refresh tools after an upgrade**

1. Check that the updated Gravdex is running and wait for Codex calls on all wires to finish.
2. In Antigravity, go to **Plugins → Installed → MCP Servers** and choose **⋮ → Restart** on the **codex** row. This reloads the tool definitions. Leave the wires connected and the Codex desktop app running.
3. Check the next call. Its Codex card should appear directly in chat without expanding `Worked for`. Earlier steps keep their original presentation.

Gravdex cannot initiate a new assistant message in an idle Antigravity conversation. Disconnecting removes the Gravdex wire directory. Existing client history remains under the client’s control. Wire validation governs Gravdex tools and routing. Processes with local filesystem access can read project files.

Use **Chat** or ⇧⌘D to toggle the right panel. Scrolling up pauses automatic following until you return to the bottom.

---

## CLI Subcommands & MCP Tools

### Native CLI Subcommands (`Gravdex`)

| Command | Description |
| :--- | :--- |
| `Gravdex` (no args) | Launch GUI app + menu bar + built-in MCP HTTP server (single-instance safe) |
| `Gravdex --wait <job_id> --conversation-id ID --binding-id ID [--timeout SEC]` | Wait for the selected wire’s job and print its final JSON |
| `GravdexHook` and `Gravdex --hook-sync` | Validate invocations and tool calls via the helper. Sync the catalog at session start via the CLI |
| `Gravdex --hook-no-poll` | Antigravity `PreToolUse` guard that blocks `schedule` polling loops on Codex jobs |
| `Gravdex --doctor` | Inspect local Codex binary, auth mode, config paths, and resident Gravdex health |
| `Gravdex --mcp-stdio --inline-cards` | Paired question and reply cards for Antigravity |
| `Gravdex --mcp-stdio` | Optional MCP JSON-RPC 2.0 server over stdio |
| `Gravdex --version` / `--help` | Print version or CLI usage |

<details>
<summary>MCP Tools Reference (12 tools exposed at <code>/mcp</code>)</summary>
<br />

| Tool | Purpose |
| :--- | :--- |
| `codex_list_models` | List available local official Codex models, reasoning efforts, and service tiers |
| `codex_ask` | Read-only Q&A, architecture second-opinion, root-cause analysis, or code review |
| `codex_run_task` | Synchronous coding/review task in `cwd` returning `changed_files` and `diff_stat` |
| `codex_start_task` | Start a background job and return `job_id` and `wait_command` |
| `codex_task_status` | Inspect live phase, steps, elapsed time, and final result of an async job |
| `codex_wait_task` | Block in-process until an async job completes (zero polling) |
| `codex_list_jobs` | List running and recent persisted Codex jobs |
| `codex_cancel_task` | Interrupt a running async job and release its workspace write lock |
| `codex_manage_threads` | List the current wire’s thread. Disconnect or release it in Gravdex |
| `codex_open_live_app` | Bring the native Gravdex window to the foreground and return runtime status |
| `codex_open_monitor` | Return telemetry statistics, 7-day trends, model breakdown, and cached quota |
| `codex_open_status` | Return active Codex engine state, write locks, active jobs, and session wires |

</details>

---

## Configuration & Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `CODEX_LIVE_PORT` | `18923` | Localhost port for the built-in MCP Streamable HTTP server (`1024`–`65535`) |
| `CODEX_BIN` | Auto-detected | Explicit path to the official `codex` binary |
| `CODEX_ALLOW_API_KEY` | Disabled | Set to `1` / `true` to authenticate Codex using `OPENAI_API_KEY` / `CODEX_API_KEY` |
| `GRAVDEX_CONFIG_DIR` | `~/.gemini/config` | Global index, cache and runtime directory |
| `CODEX_JOBS_DIR` | `~/.gemini/config/codex-jobs` | Directory for standalone async jobs |
| `CODEX_TELEMETRY_FILE` | `~/.gemini/config/codex-mcp-telemetry.jsonl` | Statistics file for standalone tasks |
| `BUNDLE_ID` *(build time)* | `com.fangliang.gravdex` | Custom macOS bundle identifier when running `swift/build_gravdex.sh` |
| `INSTALL_DEST` *(build time)* | `/Applications/Gravdex.app` | Custom install target for `swift/build_gravdex.sh --install` |

---

## Community, Forking & Platform Ports

> [!TIP]
> **Built for hacking, remixing, and porting!**

Gravdex was crafted around my own macOS + Google Antigravity + OpenAI Codex workflow. Because every developer's environment, macOS version, and agent setup differs, **you may encounter rough edges or occasional bugs** — please feel welcome to fix them, open an issue, or submit a PR.

More importantly, **you are warmly encouraged to fork this repository and adapt it to your own platform**:
- **Windows / Linux ports**: Reuse the architecture — local Streamable HTTP MCP server, strict 1-to-1 project wiring, file-watcher zero-polling `--wait` (`inotify` / `ReadDirectoryChangesW`), and automatic workspace instruction sync.
- **Other AI coding agents**: Swap out `AgyCatalog.swift` and `GeminiSync.swift` to wire Codex (or another worker CLI) to Claude Code, Cursor, Windsurf, or your own orchestrator.
- **More UI languages**: Built-in live `EN / 中文` switching lives in `L10n.swift`; PRs adding additional locales are very welcome!

### Development & Testing

```bash
# Run all 32 Swift Testing tests across 6 suites
make test

# Build Gravdex.app locally without installing
make build

# Regenerate the 1024x1024 macOS app icon
make icon

# Clean build artifacts
make clean
```

Full release history is documented in [CHANGELOG.md](./CHANGELOG.md).

---

## License

Released under the [MIT License](./LICENSE) — Copyright (c) 2026 `poliucode`, Copyright (c) 2026 `fangliang425`.
You are free to use, modify, fork, port, and distribute this software for personal or commercial projects.
