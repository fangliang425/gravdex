# Changelog

All notable changes to `antigravity-codex-mcp` will be documented in this file.

## [4.0.0] - 2026-12-04

### Added
- **100% Pure Swift Native Single-Binary `Gravdex.app` (`swift/Sources/Gravdex/`, `swift/build_gravdex.sh`)**: Zero Python, zero Node, zero WebView, zero third-party dependencies (~3.7 MB native Apple Silicon arm64 binary installed to `/Applications/Gravdex.app`).
- **True All-in-One Lifecycle + Native `NSAlert` Exit Guard**: Launching `Gravdex.app` immediately hosts the built-in MCP Streamable HTTP server (`http://127.0.0.1:18923/mcp`) with automatic 2s self-healing port handoff; closing the main window hides peacefully into the macOS Menu Bar; quitting (`⌘Q` or Menu Bar Quit) shows a native macOS `NSAlert` warning (critical warning if Codex jobs are actively running) and cleanly shuts down `codex app-server` on confirmation.
- **Frosted Graphite SwiftUI + Metal Canvas Interface**: 4-tab native UI (`概览` / `连线协作` / `任务与历史` / `宿主与进程`) with 120Hz 3D Fibonacci `ParticleOrbView`, 28px official Quota Rings, interactive 7-day trend bar chart, and live process/write-lock/`stderr` telemetry.
- **2-Click Visual Session Wiring Studio & Bidirectional Bridge**: Left Antigravity master sessions + animated Metal Bezier conduits + right official Codex `thread/list` worker sessions + smart same-project recommendations + direct bidirectional bridge composer, eliminating hardcoded `thread_id` in `GEMINI.md`.
- **Ultra-Fast Native CLI Subcommands (`<8ms`)**: Same single binary serves `--wait <job_id>`, `--hook-sync`, `--hook-no-poll`, `--doctor`, and `--mcp-stdio`.

## [3.0.0] - 2026-12-03

### Added
- **Atomic Disk-Backed Job Store & Zero-Polling Waiter (`codex_mcp/job_store.py`, `run_server.py --wait <job_id>`, `codex_wait_task`)**: Every async task persists atomic JSON state plus a fine-grained `.events.jsonl` stream under `~/.gemini/config/codex-jobs/`, with automatic PID orphan detection and server-shutdown interruption handling. Agents can now block via a single zero-token background `--wait` process and wake within ~0.3s of completion—eliminating chat spam, polling timers, and MCP 3-minute call timeouts.
- **Standalone Real-Time Web Console (`codex_mcp/live_server.py`, `ui/src/live.ts`, `codex_open_live_app`, `Codex Live.command`)**: Zero-dependency localhost-only (`127.0.0.1:18923`) HTTP + Server-Sent Events (SSE) **Codex Live Command Center** featuring the 7-state particle orb, millisecond-streamed command/file step log, 5h/weekly quota bars, searchable job rail, inline cancel/reset controls, and Dark/Light themes.
- **Workspace Hard Policy Engine (`codex_mcp/policy.py`, `.codex-mcp-policy.json`)**: Supports pinning a workspace `thread_id` (hard-rejecting attempts to open/switch threads), enforcing default model/reasoning effort, restricting sandbox modes, and preventing concurrent `workspace-write` writers on the same repository.
- **Self-Updating Live Inline Task Card (`ui/src/card.ts`, `ui://codex/card.html`)**: Bound directly to `codex_start_task` / `codex_run_task` / `codex_ask` / `codex_task_status` / `codex_wait_task`; running cards auto-refresh in place every 1.5s with live steps, particle orb, elapsed timer, and cancel button before transitioning smoothly to final diff/summary.
- **Fine-Grained Event Extraction & Secret Redaction (`codex_mcp/client.py`)**: Surfaces actual commands, exit codes, edited filenames, search queries, and `service_tier` (`priority` / `ultrafast`) while redacting sensitive tokens/keys/passwords.

### Fixed
- **macOS Python 3.14 Discovery Compatibility**: Fixed `shutil.which` and `Path.is_file` cross-platform mocking edge cases on Python 3.14.

## [2.2.0] - 2026-12-02

### Added
- **7-State Phase-Aware Morphing Particle Orb (36px / 40px)**: Compacted orb dimensions and added distinct physics per execution stage—`idle` (quiet breathing ring), `connecting` (sonar radar ripples), `thinking` (3D neural sphere + synapse pulses), `coding` (dual orbital helix streams), `executing` (kinetic core + amber sparks), `completed` (elastic burst → dotted ring + animated `✓`), and `failed` (damped tremor → coral ring + `×`), with automatic `visibilitychange` background sleep.
- **Unified Linear Icon Library & Micro-Interactions (`ui/src/icons.ts`)**: Added crisp 1.5px linear SVG icons across tabs, KPIs, buttons, and per-`step.kind` checklist items, plus 360° refresh spin, copy-to-checkmark pop-in feedback, glass shimmer progress bars, and hover lift transitions.
- **Upgraded Quota & Chart Visuals**: Added 28px SVG Mini Ring Gauges to the official 5h/weekly quota cards, plus subtle horizontal gridlines and custom frosted-glass hover tooltips to the 7-day activity chart.
- **Activity-Based Idle Timeout Renewal**: Raised default timeouts (`ask=600s`, `run=900s`, `start=1800s`, `CODEX_DEFAULT_TIMEOUT_SEC` override) and automatically extend idle deadlines while Codex emits active events so long-thinking runs are never cut short.

### Improved
- **Zero-Flicker DOM Diffing & Skeletons**: Added signature-based DOM updates to prevent 3s polling from interrupting hover states or animations, plus skeleton loading states and zero-flash dark theme initialization.
- **Input Validation Hardening**: Added strict parameter validation for strings, `timeout_sec`, and `limit` in `run_server.py`.

## [2.1.0] - 2026-11-30

### Added
- **Dedicated Execution-Only Right Sidebar (`codex_open_status` / `ui://codex/sidebar.html`)**: Cleanly separated from the global dashboard—shows only live/recent task progress, 4-state morphing particle orb, step checklist, and changed-file chips with zero clutter.
- **Official 5-Hour & Weekly Codex Quota (`codex_app_quota`)**: Reads live subscription rate limits directly from OpenAI's official `account/rateLimits/read` RPC (60s cache, zero reverse-engineering) and renders remaining percentages, reset countdowns, and free reset credits in the global dashboard.
- **4-State Morphing Particle Orb**: Smoothly transitions between `running` (3D rotating Fibonacci constellation sphere), `completed` (dotted circle ring + animated center checkmark `✓`), `idle` (quiet dotted ring), and `failed` (coral ring + `×`), automatically pausing animation frames when settled.

## [2.0.0] - 2026-11-30

### Added
- **Frosted Graphite UI v2.0**: Clean, Apple/Raycast-inspired minimalist redesign for both the inline Call Card and Codex Monitor dashboard, with automatic Dark/Light host theme sync and CSS Container Query adaptation for narrow Antigravity sidebars (`< 560px`) and wide Bento layouts.
- **Full ZH / EN Bilingual UI Switching**: Instant language toggle in both Call Card and Monitor persisted via `localStorage` with automatic locale detection.
- **Official Protocol Health (`codex_app_health`)**: New app-only MCP tool surfacing live official `codex app-server --stdio` transport verification, auth mode (`ChatGPT Official Session` / `Official API Key`), binary path, zero external proxy guarantee, and UI bundle health directly in the Monitor UI.
- **Modular `codex_mcp/` Package**: Split `codex_client.py` into `discovery.py`, `git_audit.py`, `telemetry.py`, `client.py`, and `__version__.py` while preserving backward-compatible imports and zero external Python dependencies.
- **Enhanced Card & Timeline UX**: Fixed file-chip status badges (`M`/`A`/`D`) with directory/filename separation, added lightweight Markdown rendering for summaries, live step strips in running async cards, single-metric `Calls / Tokens` 7-day chart switcher, "With Files" filter, and JSON export.
- **GitHub Engineering Polish**: Bilingual `README.md` (English) + `README.zh-CN.md` (Chinese), GitHub Actions cross-platform CI matrix, `pyproject.toml`, and issue templates.

### Improved
- **Telemetry Caching & Capacity**: Added `(mtime_ns, size)` in-memory cache to `TelemetryStore` and raised retention capacity to 2,000 records.
- **Unified Versioning**: Single `__version__` source shared across MCP `serverInfo`, Codex `clientInfo`, and `--doctor`.
- **Clean Shutdown**: Automatic cleanup of temporary `codex-mcp-ask-*` directories on exit.

## [1.2.0] - 2026-11-29
- Backend hardening (non-blocking stdio thread pool, per-thread turn locks, 60-line stderr ring buffer, dirty-worktree Git fingerprint audit) and `--doctor` CLI self-check.
- Initial MCP App Call Card and Monitor Dashboard release.
