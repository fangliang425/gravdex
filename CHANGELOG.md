# Changelog

All notable changes to **Gravdex** (originally evolved from [`poliucode/antigravity-codex-mcp`](https://github.com/poliucode/antigravity-codex-mcp)) are documented in this file.

## [4.6.0] - 2026-12-13

- Show the outgoing question immediately in Antigravity and pair it with the Codex reply when the turn finishes. Refresh the codex MCP server using the updated stdio configuration after outstanding calls finish.
- Bind each receipt to the signed wire and its current rules. Waits never restart a turn. Plain stdio and HTTP keep their synchronous tool results.

## [4.5.0] - 2026-12-13

- Show the Codex reply inline in Antigravity through MCP Apps. Text results remain available to the model.
- Keep private rules under each wire and a single generic project block. Reject unsigned calls, missing identities, stale instructions and foreign job IDs.
- Use a lightweight same-user hook client for invocations and tools. Refresh the session catalog at session start.
- Breaking change. Install the new hooks together with the app. Use the returned `wait_command` verbatim. MCP thread management lists only the caller’s thread. Shared message logs and unsigned routes are ignored.

## [4.4.0] - 2026-12-12

- Offer a confirmed desktop restart when a new wire encounters an external Codex writer. Keep background waiting as the default. Show the selected pair, affected app and progress.
- Recheck before requesting a normal quit, claim the original thread first and reopen the desktop even if the claim fails. Preserve successful connections if reopening fails.
- Allow `--restart-codex` to open the same confirmation for the current conflict only.

## [4.3.0] - 2026-12-12

- When a Codex thread is busy, locate it by ID, retry, cancel or wait in the background. New wires are saved only after the selected thread is available.
- Allow a confirmed interruption of a previous disconnected Gravdex turn only when the selected thread, turn and original subscription still match. Leave other clients and their work running.
- Cover concurrent same-project conversations, per-wire rules, delayed replies, cancellation and exclusive ownership with regression tests.

## [4.2.1] - 2026-12-12

- Claim a local Codex thread when wiring and unsubscribe on disconnect. Route stdio requests through the desktop owner when available.
- Show elapsed time and activity for synchronous and background calls. Keep progress messages out of final replies. Renew the idle timeout on turn activity.
- Keep each wire’s messages, job records and telemetry in the project. Reject stale hook calls after reconnecting and recover interrupted metadata updates.
- Protect concurrent workspace writes across processes and check the application destination before installing.

## [4.2.0] - 2026-12-04

### Added
- **Direct Local Antigravity Project-Session Discovery (`swift/Sources/GravdexCore/AgyCatalog.swift`)**: Reads `~/.gemini/antigravity/conversation_summaries.db` via built-in macOS `libsqlite3` (`SQLITE_OPEN_READONLY`, WAL-safe) together with `annotations/*.pbtxt` and `~/.gemini/config/projects/*.json`. Automatically filters out archived, subagent (`nesting_depth != 0`), `outside-of-project`, `default-cli-project`, and non-project `/tmp` sessions so both columns display only real project-scoped sessions with prominent project badges.
- **Strict 1-to-1 Same-Project Wiring & Default-Deny Enforcement (`Stores.swift`, `CLISubcommands.swift`, `CodexEngine.swift`, `TopologyView.swift`)**:
  - Bidirectional uniqueness enforced under cross-process `flock` (no 1-to-many or many-to-1) plus same-project directory enforcement.
  - UI locks occupied Codex threads with `"已被占用"` badges, keeps already-wired left cards in inspect/chat mode (must disconnect first to rewire), and provides one-click same-project Codex creation when no idle thread exists.
  - Default-Deny (fail-closed) in both `--hook-sync` and MCP `CodexEngine`: unwired or cross-project Antigravity conversations are physically blocked from invoking `codex_start_task`, `codex_run_task`, or `codex_ask`.
- **Automatic Idempotent Project `GEMINI.md` Sync (`swift/Sources/GravdexCore/GeminiSync.swift`)**: Automatically creates or updates `<!-- GRAVDEX:AUTO-WIRE:START --> ... <!-- GRAVDEX:AUTO-WIRE:END -->` in the wired project's `GEMINI.md` (full delegation instructions for new projects, compact status block preserving 100% of handwritten rules when custom Gravdex rules already exist), registers untracked `GEMINI.md` in `.git/info/exclude` (supporting normal repos and linked worktrees), and cleanly removes the marker block or auto-created file when the last active wire is disconnected.
- **Per-Wire Live Model, Reasoning Effort & Speed Selection (`ModelCatalog.swift`, `CodexEngine.swift`, `TopologyView.swift`, `Views.swift`)**: Dynamically loads official Codex `model/list` (`serviceTiers` + `supportedReasoningEfforts`), lets each wire independently pick Model, Effort (`low`–`ultra`), and Speed (`标准` / `Fast (1.5x/2x)` / `Ultrafast`), auto-clamps unsupported tiers on model switch, updates `GEMINI.md`, and passes official `serviceTier` directly in `turn/start` without restarting Codex.

### Performance & Polish
- **100×+ Hot-Path Caching on New v4.2 Paths**:
  - `BindingStore.listAgySessions` (100 SQLite rows, 8 projects, 32 annotations): **`6.33 ms` → `26.5–31.8 µs`** (**214×–239× faster**).
  - `CodexEngine.listModelOptions` (24 models): **`396–447 µs` → `2.5–3.1 µs`** (**141×–159× faster**).
  - Live settled idle CPU: **`0.0%`**, RSS **`42.6 MB`**, Keep-Alive `/api/runtime` median **`0.239 ms`**.
- **Apple Studio Visual Hierarchy Polish**: Refined muted eyebrow project badges with 13pt bold session titles, compact divider-separated Model/Effort/Speed controls, single-row Overview wire banner, humanized speed labels (`标准` / `Fast (2x)` / `Ultrafast`), live Antigravity titles across all ribbons, and Markdown table noise stripping in one-line previews.
- **Live Bilingual UI (`EN / 中文`, `L10n.swift`)**: Auto-detects macOS system locale on first launch and supports instant in-place switching between English and Simplified Chinese across the main 4-tab window, menu bar popover, native `NSMenu`, quit confirmation `NSAlert`, system notifications, and user-facing error messages.
- **Expanded Test Suite**: **32/32 Swift Testing tests (6 suites)** passing, including 8-way concurrent 1-to-1 lock race, WAL/annotation/symlink cache invalidation, worktree `info/exclude`, offscreen Retina wire pixels, WCAG AA contrast, and EN/ZH localization coverage.

### Repository & Open-Source Polish
- **Pure Swift Repository Cleanup**: Removed legacy v3.0 Python MCP server, TypeScript Web UI, obsolete screenshots, and unused artifacts; added root `Makefile`, macOS Swift GitHub Actions CI, dual-attribution MIT `LICENSE`, updated v4.2 Antigravity MCP/Hooks/Rules/Skills examples, and bilingual `README.md` / `README.zh-CN.md` with freshly rendered native Retina screenshots.

## [4.1.0] - 2026-12-04

### Added
- **SwiftPM Architecture & Automated Swift Testing Suite (`swift/Package.swift`, `swift/Sources/GravdexCore/`, `swift/Tests/GravdexTests/`)**: Refactored the pure Swift codebase into testable `GravdexCore` + thin `Gravdex` executable with 19 automated tests across 5 suites covering models, storage, concurrency, POSIX `flock` multi-process safety, HTTP/1.1 Keep-Alive & chunked framing, DNS-rebinding security, `EVFILT_VNODE` watcher, cancel/shutdown lifecycle, WCAG AA contrast, and offscreen Retina topology wire rendering.
- **APFS Zero-Downtime Atomic Installer (`swift/SwapBundles.swift`, `swift/build_gravdex.sh`)**: Replaces `/Applications/Gravdex.app` atomically via `renameatx_np(..., RENAME_SWAP)` with strict signature verification and automatic rollback on failure.
- **Dynamic Official Quota Windows & Pro Reset Credits**: Derives quota card labels from the live `windowDurationMins` returned by OpenAI's official RPC (`5 小时额度` / `周额度 (7 天)` / `N 天额度`) and surfaces `reset_credits_available` when present.

### Performance (Verified Before vs. After)
- **Idle CPU**: **`23.3%` → `0.0%`** (0.00s CPU over 4–5s settled idle) by pausing `ParticleOrbView` and `TopologyStudioView` `TimelineView` when idle/hidden/reduced-motion/low-power, bucketing orb strokes into 3 `Path`s, moving `refreshLocalState()` off `@MainActor` with `Equatable` no-op guards (`0 objectWillChange` on unchanged snapshots), and switching hidden idle polling to 60s.
- **Process Telemetry (`proc_pidinfo`)**: **`1.92 ms` (`/bin/ps`) → `0.61 µs`** (**~3,199× faster**).
- **Telemetry Hot Read (`LineCache`)**: **`108.2 ms` (cold full JSONL scan) → `3.85 µs`** (**~28,000×–29,800× faster**) with `(inode, mtime_ns, size)` incremental tail caching and automatic log compaction.
- **Zero-Alloc ISO-8601 Parsing**: **`449 µs` (`ISO8601DateFormatter`) → `0.21–0.24 µs`** (**~1,900×–2,130× faster**).
- **HTTP `/api/runtime` Latency**: **`10.10 ms` → `0.147 ms` (Keep-Alive, 68.7× faster)** / **`0.466 ms` (fresh connection, 21.7× faster)**.
- **Zero-Polling `--wait` Wakeup**: Replaced 4Hz `usleep` polling (250ms) with kernel `kqueue` `EVFILT_VNODE` watching (`0.11 ms` write-to-wakeup, `1.7 ms` end-to-end CLI output).
- **CLI Hook Latency**: `--hook-no-poll` median **`16.52 ms` (max `72.72 ms`) → `7.92 ms` (max `9.06 ms`)**.

### Fixed
- **Window Close Crash & Single-Instance Lifecycle**: Fixed `NSWindow.isReleasedWhenClosed = false` + `windowShouldClose` hide-to-menu-bar crash (`SIGSEGV`), added `DistributedNotificationCenter` single-instance reopen, multi-screen frame clamping, `NSWorkspace.willPowerOffNotification` clean shutdown, and `UNUserNotificationCenter` bundle safety.
- **Backend Reliability & Security**: Added `SIGPIPE` ignore + `SO_NOSIGPIPE`, `FD_CLOEXEC`, fail-closed `Origin` (`null` / cross-origin → `403`) & `Host` DNS-rebinding guards, `limit`/`timeout_sec` bounds clamping, POSIX `flock` + `O_APPEND` multi-process JSONL safety, `GitAudit` pipe-deadlock + `--show-toplevel` + `-z` + `reverted_or_committed` fixes, fail-closed `PolicyEngine`, cross-project/cross-conversation binding isolation, `job_id` path traversal rejection, and expanded secret redaction.
- **Topology Wire & Visual Polish**: Fixed SwiftUI `anchorPreference` clobbering (`transformAnchorPreference`) so luminous Bezier wires accurately connect port-dot centers across Dark Mode, Light Mode, and `940×640`; fixed `MenuBarPopoverView` Dark/Light theme sync and model truncation; fixed `StatusPill` `strokeBorder` edge clipping; unified WCAG AA ≥ 4.5:1 Dark & Light semantic palettes, comma-free PIDs, Chinese job status labels, and clean Markdown previews.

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
