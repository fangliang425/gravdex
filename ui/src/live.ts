import { ICONS, stepKindIcon } from "./icons.js";
import { renderLightMarkdown } from "./markdown.js";
import { ParticleOrb, resolveOrbPhase } from "./particle-orb.js";
import {
  cacheHitRate,
  copyWithFeedback,
  escapeHtml,
  formatClockTime,
  formatDuration,
  formatTokens,
  FROSTED_BASE_CSS,
  renderColorizedDiff,
  renderEffortPips,
  renderFileChips,
  renderModelBadge,
  renderTokenBreakdown,
  renderTokenVial,
  SHIELD_SVG,
  shortCwd,
  showToast,
  type CallStep,
  type CodexCallPayload,
  type QuotaWindow,
  type TelemetryDay,
  type TelemetrySnapshot,
} from "./shared.js";

interface LiveJob extends CodexCallPayload {
  job_id: string;
  status: string;
  phase?: string;
  started_at_ts?: number;
  updated_at_ts?: number;
  started_at_iso?: string;
  updated_at?: string;
  server_pid?: number;
}

interface LiveEvent {
  ts: string;
  ts_ms: number;
  job_id: string;
  kind: string;
  label: string;
  status?: string;
}

interface ThreadItem {
  thread_id: string;
  model?: string;
  reasoning_effort?: string;
  cwd?: string;
  turn_count?: number;
}

interface RuntimeLogItem {
  ts: string;
  ts_ms: number;
  source: string;
  level: string;
  message: string;
}

interface RuntimeSnapshot {
  server_time_ms: number;
  mcp_server: {
    version: string;
    mode: string;
    host_name: string;
    pid: number;
    ppid: number;
    python_version: string;
    started_at_iso: string;
    uptime_sec: number;
    rss_mb: number | null;
    cpu_percent: number | null;
    live_url: string | null;
    sse_clients: number;
    running_jobs: number;
  };
  codex_engine: {
    state: "running" | "standby" | "exited";
    alive: boolean;
    pid: number | null;
    uptime_sec: number;
    rss_mb: number | null;
    cpu_percent: number | null;
    last_exit_code: number | null;
    codex_exe: string | null;
    auth_mode: string;
    plan_type: string | null;
    default_model: string | null;
    default_reasoning_effort: string | null;
    service_tier: string | null;
    thread_count: number;
  };
  active_writers: { cwd: string; owner_id: string; elapsed_sec: number }[];
  threads?: ThreadItem[];
  logs?: RuntimeLogItem[];
}

interface SessionBinding {
  id: string;
  agy_conversation_id: string;
  agy_title: string;
  codex_thread_id: string;
  codex_title: string;
  cwd: string;
  model?: string | null;
  reasoning_effort?: string | null;
  enabled: boolean;
  created_at?: string;
  updated_at?: string;
  last_activity_at?: string | null;
  message_count?: number;
}

interface AgySessionItem {
  id: string;
  title: string;
  summary: string;
  project_id: string;
  project_name: string;
  workspace_path: string;
  run_state: string;
  update_time: string;
  disabled: boolean;
  binding_id: string | null;
  codex_thread_id: string | null;
}

interface CodexThreadCatalogItem {
  id: string;
  name: string;
  preview: string;
  cwd: string;
  project_name: string;
  model: string;
  reasoning_effort: string;
  branch: string;
  updated_at: number;
  active_in_memory: boolean;
}

interface BridgeMessage {
  id: string;
  ts: string;
  ts_ms: number;
  binding_id: string | null;
  agy_conversation_id: string | null;
  codex_thread_id: string | null;
  direction: "agy_to_codex" | "codex_to_agy" | "user_to_codex" | string;
  status: string;
  job_id?: string | null;
  model?: string | null;
  reasoning_effort?: string | null;
  duration_ms?: number | null;
  changed_files_count?: number;
  content: string;
}

interface TopologyPayload {
  agy_sessions: AgySessionItem[];
  codex_threads: CodexThreadCatalogItem[];
  bindings: SessionBinding[];
  disabled_conversations: string[];
  messages: BridgeMessage[];
}

interface LiveStatePayload {
  app: string;
  brand?: string;
  version: string;
  pid: number;
  live_url: string;
  server_time_ms: number;
  telemetry: TelemetrySnapshot;
  jobs: LiveJob[];
  threads: ThreadItem[];
  runtime?: RuntimeSnapshot;
  bindings?: SessionBinding[];
}

type MainTab = "overview" | "topology" | "jobs" | "runtime";

const GRAVDEX_MARK_SVG = `
<svg class="brand-svg" viewBox="0 0 28 28" width="22" height="22" fill="none" aria-hidden="true">
  <rect width="28" height="28" rx="7" fill="url(#gd-bg)"/>
  <path d="M9.5 11.2L14 6.6L18.5 11.2" stroke="url(#gd-apex)" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>
  <line x1="14" y1="11.5" x2="14" y2="15.8" stroke="#60a5fa" stroke-width="1.35" stroke-linecap="round"/>
  <circle cx="14" cy="18.6" r="1.7" fill="#3b82f6"/>
  <circle cx="10.2" cy="17.2" r="1.3" fill="#64748b"/>
  <circle cx="10.2" cy="20.8" r="1.3" fill="#64748b"/>
  <circle cx="17.8" cy="17.2" r="1.45" fill="#38bdf8"/>
  <circle cx="17.8" cy="20.8" r="1.55" fill="#10b981"/>
  <circle cx="14" cy="22.4" r="1.35" fill="#38bdf8"/>
  <defs>
    <linearGradient id="gd-bg" x1="14" y1="0" x2="14" y2="28" gradientUnits="userSpaceOnUse">
      <stop stop-color="#1d2432"/><stop offset="1" stop-color="#0b0e15"/>
    </linearGradient>
    <linearGradient id="gd-apex" x1="14" y1="6.5" x2="14" y2="11.5" gradientUnits="userSpaceOnUse">
      <stop stop-color="#f0f9ff"/><stop offset="1" stop-color="#3b82f6"/>
    </linearGradient>
  </defs>
</svg>`;

const GRAVDEX_CSS = `
${FROSTED_BASE_CSS}
* { box-sizing: border-box; }
html, body {
  margin: 0; padding: 0; min-height: 100vh;
  background: var(--fg-bg); color: var(--fg-text);
  font-variant-numeric: tabular-nums;
  -webkit-font-smoothing: antialiased;
}
body.is-native-shell .g-shell { padding-top: 34px; }
.g-shell {
  max-width: 1240px; margin: 0 auto;
  padding: clamp(12px, 2vw, 20px) clamp(12px, 2.2vw, 22px) 32px;
  display: grid; gap: 13px;
}

/* Unified Codex Monitor Frosted Graphite Topbar */
.g-topbar {
  border-radius: var(--fg-radius);
  background: var(--fg-surface);
  border: 1px solid var(--fg-border);
  box-shadow: var(--fg-shadow);
  overflow: hidden;
}
.g-topbar-row {
  display: flex; align-items: center; justify-content: space-between;
  flex-wrap: wrap; gap: 10px 14px; padding: 12px 16px;
}
.g-brand { display: flex; align-items: center; gap: 9px; flex-wrap: wrap; min-width: 0; }
.g-brand h1 { margin: 0; font-size: 15.5px; font-weight: 700; letter-spacing: -0.02em; }
.brand-svg { flex: none; display: block; border-radius: 7px; }
.g-actions { display: flex; align-items: center; gap: 7px; flex-wrap: wrap; }
.sse-pill {
  display: inline-flex; align-items: center; gap: 6px; padding: 3px 10px;
  border-radius: 999px; font-size: 11.5px; font-weight: 600;
  border: 1px solid var(--fg-border); background: var(--fg-surface-2);
  color: var(--fg-muted); white-space: nowrap; flex-shrink: 0;
}
.sse-pill[data-live="ok"] {
  color: var(--fg-ok);
  background: color-mix(in srgb, var(--fg-ok) 11%, var(--fg-surface-2));
  border-color: color-mix(in srgb, var(--fg-ok) 32%, transparent);
}
.sse-pill[data-live="reconnecting"] {
  color: var(--fg-warn);
  background: color-mix(in srgb, var(--fg-warn) 12%, var(--fg-surface-2));
  border-color: color-mix(in srgb, var(--fg-warn) 34%, transparent);
}
.btn-accent {
  background: var(--fg-accent) !important; color: #fff !important;
  border-color: transparent !important; font-weight: 600;
}
.btn-accent:hover { filter: brightness(1.08); }
.g-tabs-bar {
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  padding: 0 16px; border-top: 1px solid var(--fg-border);
  overflow-x: auto; scrollbar-width: none;
}
.g-tabs-bar::-webkit-scrollbar { display: none; }
.g-tabs { display: flex; gap: 20px; align-items: center; }
.g-tab {
  position: relative; display: inline-flex; align-items: center; gap: 6px;
  padding: 10px 2px; border: 0; background: transparent;
  color: var(--fg-muted); font: 550 12.5px/1.2 var(--fg-sans);
  cursor: pointer; white-space: nowrap; transition: color 150ms ease;
}
.g-tab:hover { color: var(--fg-text); }
.g-tab[aria-selected="true"] { color: var(--fg-text); font-weight: 650; }
.g-tab[aria-selected="true"]::after {
  content: ""; position: absolute; left: 0; right: 0; bottom: -1px; height: 2px;
  border-radius: 2px; background: var(--fg-accent);
}
.tab-badge {
  display: inline-flex; align-items: center; justify-content: center;
  min-width: 17px; height: 17px; padding: 0 5px; border-radius: 999px;
  font-size: 10.5px; font-weight: 650;
  background: color-mix(in srgb, var(--fg-accent) 16%, transparent);
  color: var(--fg-accent);
}
.tab-dot { width: 6.5px; height: 6.5px; border-radius: 50%; background: var(--fg-ok); }
.tab-dot[data-state="warn"] { background: var(--fg-warn); }
.tab-dot[data-state="err"] { background: var(--fg-err); }
.tab-hint { font-size: 11px; color: var(--fg-subtle); white-space: nowrap; }

.g-pane { display: grid; gap: 12px; min-width: 0; }
.g-pane[hidden] { display: none !important; }

/* Wire Ribbon on Overview */
.wire-ribbon {
  display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
  padding: 10px 15px; border-radius: var(--fg-radius);
  background: linear-gradient(90deg, color-mix(in srgb, var(--fg-accent) 9%, var(--fg-surface)), color-mix(in srgb, var(--fg-ok) 7%, var(--fg-surface)));
  border: 1px solid color-mix(in srgb, var(--fg-accent) 26%, var(--fg-border));
}
.wire-ribbon-left { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; min-width: 0; font-size: 12.5px; }
.wire-node-chip {
  display: inline-flex; align-items: center; gap: 6px; padding: 3px 10px;
  border-radius: 999px; background: var(--fg-surface); border: 1px solid var(--fg-border-strong);
  font-weight: 600; font-size: 12px;
}
.wire-arrow {
  display: inline-flex; align-items: center; gap: 4px; color: var(--fg-accent);
  font-family: var(--fg-mono); font-size: 11px; font-weight: 600;
}

/* Codex Monitor Exact Cards, Hero, Quota Rings, KPIs, 7d Chart */
.section {
  display: grid; gap: 11px; padding: 14px 16px;
  border-radius: var(--fg-radius); background: var(--fg-surface);
  border: 1px solid var(--fg-border); box-shadow: var(--fg-shadow);
  min-width: 0;
}
.section-head { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 8px 12px; }
.section-title { display: inline-flex; align-items: center; gap: 7px; }
.section-title svg { color: var(--fg-accent); opacity: 0.92; }
.section h2 { margin: 0; font-size: 13.5px; font-weight: 650; letter-spacing: -0.01em; }

.orb-hero-top { display: flex; align-items: center; gap: 13px; }
.orb-canvas-wrap { width: 44px; height: 44px; flex: none; display: grid; place-items: center; }
.orb-head-info { flex: 1; min-width: 0; display: grid; gap: 3px; }
.orb-title-row { display: flex; justify-content: space-between; align-items: center; gap: 8px; flex-wrap: wrap; }
.orb-title-left { display: inline-flex; align-items: center; gap: 7px; min-width: 0; flex-wrap: wrap; }
.orb-title { font-size: 14.5px; font-weight: 650; letter-spacing: -0.01em; }
.phase-chip {
  display: inline-flex; align-items: center; padding: 2px 8px; border-radius: 999px;
  font-size: 11px; font-weight: 600;
  background: color-mix(in srgb, var(--fg-accent) 16%, transparent); color: var(--fg-accent);
}
.phase-chip[data-ok="true"] { background: color-mix(in srgb, var(--fg-ok) 16%, transparent); color: var(--fg-ok); }
.phase-chip[data-err="true"] { background: color-mix(in srgb, var(--fg-err) 16%, transparent); color: var(--fg-err); }
.orb-sub { font-size: 12px; color: var(--fg-muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }

.dot-progress { display: flex; align-items: center; gap: 7px; padding: 2px 0; }
.dot-pill { height: 6px; border-radius: 999px; background: var(--fg-accent); transition: width 280ms ease; }
.dot-pill[data-done="true"] { background: var(--fg-ok); width: 100% !important; }
.dot-pill[data-idle="true"] { background: var(--fg-border-strong); width: 18% !important; }
.dot-ticks { display: flex; flex: 1; justify-content: space-between; align-items: center; gap: 4px; }
.dot-tick { width: 3.5px; height: 3.5px; border-radius: 50%; background: var(--fg-border-strong); }

.orb-step-list { display: grid; gap: 3px; }
.orb-step-item {
  display: flex; align-items: center; gap: 8px; padding: 5px 9px; border-radius: 8px;
  font-size: 12px; color: var(--fg-muted);
}
.orb-step-item.is-active { background: var(--fg-surface-2); color: var(--fg-text); font-weight: 550; }
.orb-step-label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.orb-hero-foot {
  display: flex; justify-content: space-between; align-items: center; gap: 8px; flex-wrap: wrap;
  padding-top: 8px; border-top: 1px solid var(--fg-border); font-size: 11.5px; color: var(--fg-subtle);
}

.quota-grid { display: grid; gap: 12px; grid-template-columns: repeat(2, minmax(0, 1fr)); }
.quota-item {
  display: flex; align-items: center; gap: 13px; padding: 12px 14px;
  border-radius: var(--fg-radius-sm); background: var(--fg-surface-soft); border: 1px solid var(--fg-border);
}
.quota-ring { width: 30px; height: 30px; flex: none; }
.quota-body { flex: 1; min-width: 0; display: grid; gap: 6px; }
.quota-top { display: flex; justify-content: space-between; align-items: baseline; gap: 8px; }
.quota-name { font-size: 12px; font-weight: 600; color: var(--fg-muted); }
.quota-rem { font-size: 15.5px; font-weight: 700; color: var(--fg-text); }
.quota-bar { height: 6px; border-radius: 999px; overflow: hidden; background: var(--fg-surface); border: 1px solid var(--fg-border); }
.quota-fill { height: 100%; border-radius: inherit; transition: width 320ms cubic-bezier(.22,1,.36,1); }
.quota-fill.q-ok { background: var(--fg-bar-1); }
.quota-fill.q-warn { background: var(--fg-warn); }
.quota-fill.q-err { background: var(--fg-err); }
.quota-foot { display: flex; justify-content: space-between; align-items: center; gap: 8px; font-size: 11px; color: var(--fg-subtle); }

.kpi-grid { display: grid; gap: 10px; grid-template-columns: repeat(4, minmax(0, 1fr)); }
.kpi-card {
  display: grid; align-content: start; gap: 4px; padding: 13px 14px;
  border-radius: var(--fg-radius); background: var(--fg-surface);
  border: 1px solid var(--fg-border); box-shadow: var(--fg-shadow);
}
.kpi-card.is-clickable { cursor: pointer; transition: border-color 140ms ease; }
.kpi-card.is-clickable:hover { border-color: var(--fg-accent); }
.kpi-head { display: flex; justify-content: space-between; align-items: center; gap: 8px; }
.kpi-card h3 { margin: 0; color: var(--fg-muted); font-size: 11.5px; font-weight: 600; }
.kpi-value { font: 700 20px/1.2 var(--fg-mono); padding-top: 2px; }
.kpi-foot { font-size: 11.5px; color: var(--fg-subtle); }

.bento { display: grid; gap: 12px; grid-template-columns: minmax(0, 7fr) minmax(0, 5fr); align-items: stretch; }
.bento-col { display: grid; gap: 12px; min-width: 0; align-content: start; }
.chart-stage { position: relative; flex: 1; display: flex; flex-direction: column; padding: 16px 0 4px; min-height: 190px; }
.chart-gridlines {
  position: absolute; left: 0; right: 0; top: 34px; bottom: 26px;
  display: flex; flex-direction: column; justify-content: space-between; pointer-events: none;
}
.chart-gridlines i { display: block; border-top: 1px dashed var(--fg-border); }
.chart-bars { position: relative; z-index: 1; flex: 1; display: grid; grid-template-columns: repeat(7, minmax(0, 1fr)); gap: 8px; align-items: end; }
.chart-col { position: relative; display: flex; flex-direction: column; align-items: center; justify-content: flex-end; gap: 6px; height: 100%; }
.chart-val { font-size: 11px; color: var(--fg-subtle); }
.chart-col.is-today .chart-val { color: var(--fg-text); font-weight: 650; }
.chart-bar-wrap { width: 100%; flex: 1; min-height: 116px; display: flex; align-items: flex-end; justify-content: center; }
.chart-bar {
  width: 100%; max-width: 28px; border-radius: 7px 7px 3px 3px;
  background: linear-gradient(180deg, color-mix(in srgb, var(--fg-bar-1) 56%, var(--fg-surface-2)), color-mix(in srgb, var(--fg-bar-1) 34%, var(--fg-surface-2)));
  transition: height 260ms ease, filter 160ms ease;
}
.chart-col.is-today .chart-bar { background: linear-gradient(180deg, var(--fg-bar-1), color-mix(in srgb, var(--fg-bar-1) 76%, #1d4ed8)); }
.chart-col:hover .chart-bar { filter: brightness(1.12); }
.chart-day { font-size: 11px; color: var(--fg-subtle); }
.chart-tooltip {
  position: absolute; bottom: calc(100% + 6px); left: 50%; transform: translateX(-50%) translateY(4px);
  opacity: 0; pointer-events: none; z-index: 30; padding: 7px 10px; border-radius: 10px; white-space: nowrap;
  background: var(--fg-surface); border: 1px solid var(--fg-border-strong);
  box-shadow: 0 10px 26px rgba(0, 0, 0, 0.22); font-size: 11px; line-height: 1.45;
  transition: opacity 150ms ease, transform 150ms ease;
}
.chart-col:hover .chart-tooltip { opacity: 1; transform: translateX(-50%) translateY(0); }

.model-row { display: grid; gap: 6px; }
.model-row + .model-row { border-top: 1px solid var(--fg-border); padding-top: 9px; }
.bar-track { height: 6px; border-radius: 999px; overflow: hidden; background: var(--fg-surface-2); }
.bar-fill { height: 100%; border-radius: inherit; background: var(--fg-bar-1); }

.health-list { display: grid; gap: 7px; font-size: 12px; }
.health-row { display: flex; justify-content: space-between; align-items: baseline; gap: 12px; }
.health-key { color: var(--fg-subtle); flex: none; }
.health-val { color: var(--fg-text); text-align: right; overflow-wrap: anywhere; }

/* ============================================================
   TAB 2: VISUAL SESSION WIRING CANVAS & BIDIRECTIONAL BRIDGE
   ============================================================ */
.topo-guide {
  display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
  padding: 10px 14px; border-radius: var(--fg-radius-sm);
  background: var(--fg-surface-2); border: 1px solid var(--fg-border); font-size: 12px; color: var(--fg-muted);
}
.topo-guide[data-pairing="true"] {
  background: color-mix(in srgb, var(--fg-accent) 12%, var(--fg-surface-2));
  border-color: color-mix(in srgb, var(--fg-accent) 45%, transparent);
  color: var(--fg-text);
}
.topo-stage {
  position: relative;
  display: grid; grid-template-columns: minmax(260px, 1fr) 150px minmax(260px, 1fr);
  gap: 0; align-items: stretch; min-height: 360px;
}
.topo-col {
  display: grid; gap: 9px; align-content: start; padding: 12px;
  border-radius: var(--fg-radius-sm); background: var(--fg-surface-soft);
  border: 1px solid var(--fg-border); min-width: 0; z-index: 2;
}
.topo-col-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; }
.topo-col-title { display: inline-flex; align-items: center; gap: 7px; font-size: 12.5px; font-weight: 650; }
.role-tag {
  font-size: 10px; font-weight: 700; padding: 1.5px 6px; border-radius: 999px;
  letter-spacing: 0.02em;
}
.role-tag.master { background: color-mix(in srgb, var(--fg-accent) 18%, transparent); color: var(--fg-accent); }
.role-tag.worker { background: color-mix(in srgb, var(--fg-ok) 16%, transparent); color: var(--fg-ok); }
.topo-search {
  width: 100%; padding: 6px 10px; border-radius: 8px;
  border: 1px solid var(--fg-border); background: var(--fg-surface);
  color: var(--fg-text); font-size: 12px; outline: none;
}
.topo-search:focus { border-color: var(--fg-accent); }
.topo-list {
  display: grid; gap: 8px; max-height: 380px; overflow-y: auto; padding-right: 2px;
}
.session-node {
  position: relative; text-align: left; width: 100%;
  padding: 10px 12px; border-radius: 11px;
  border: 1px solid var(--fg-border); background: var(--fg-surface);
  color: var(--fg-text); display: grid; gap: 5px; cursor: pointer;
  transition: border-color 150ms ease, box-shadow 150ms ease, background 150ms ease, transform 120ms ease;
}
.session-node:hover { border-color: var(--fg-border-strong); background: var(--fg-surface-2); }
.session-node[data-selected="true"] {
  border-color: var(--fg-accent);
  box-shadow: 0 0 0 2px color-mix(in srgb, var(--fg-accent) 24%, transparent);
}
.session-node[data-wired="true"] {
  border-color: color-mix(in srgb, var(--fg-ok) 40%, var(--fg-border));
}
.session-node[data-recommended="true"] {
  border-color: var(--fg-accent);
  background: color-mix(in srgb, var(--fg-accent) 8%, var(--fg-surface));
}
.session-node[data-disabled="true"] { opacity: 0.56; }
.node-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
.node-title { font-size: 12.5px; font-weight: 650; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.node-sub { font-size: 11px; color: var(--fg-muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.node-meta { display: flex; align-items: center; justify-content: space-between; gap: 6px; flex-wrap: wrap; font-size: 10.5px; color: var(--fg-subtle); }
.port-dot {
  position: absolute; top: 50%; transform: translateY(-50%);
  width: 11px; height: 11px; border-radius: 50%;
  background: var(--fg-surface-2); border: 2px solid var(--fg-border-strong);
  transition: all 150ms ease; z-index: 4;
}
.port-dot.right { right: -6px; }
.port-dot.left { left: -6px; }
.session-node[data-wired="true"] .port-dot {
  background: var(--fg-ok); border-color: var(--fg-surface);
  box-shadow: 0 0 0 3px color-mix(in srgb, var(--fg-ok) 25%, transparent);
}
.session-node[data-selected="true"] .port-dot {
  background: var(--fg-accent); border-color: var(--fg-surface);
  box-shadow: 0 0 0 3px color-mix(in srgb, var(--fg-accent) 32%, transparent);
}

.wire-svg-layer {
  position: absolute; inset: 0; width: 100%; height: 100%;
  pointer-events: none; z-index: 3; overflow: visible;
}
.wire-mid-col {
  position: relative; display: flex; flex-direction: column;
  align-items: center; justify-content: center; gap: 8px; padding: 12px 6px;
  pointer-events: none; z-index: 1;
}
.wire-empty-badge {
  padding: 5px 10px; border-radius: 999px; font-size: 11px; color: var(--fg-subtle);
  background: var(--fg-surface-2); border: 1px dashed var(--fg-border-strong); text-align: center;
}
.wire-path {
  fill: none; stroke-width: 2.4; stroke-linecap: round;
  transition: stroke-width 150ms ease, opacity 150ms ease;
}
.wire-path-glow { fill: none; stroke-width: 7; opacity: 0.18; stroke-linecap: round; }
.wire-pill-list { display: flex; gap: 7px; flex-wrap: wrap; align-items: center; }
.wire-chip {
  display: inline-flex; align-items: center; gap: 7px; padding: 5px 10px;
  border-radius: 999px; background: var(--fg-surface-2); border: 1px solid var(--fg-border);
  font-size: 11.5px; cursor: pointer; transition: border-color 140ms ease;
}
.wire-chip[data-active="true"] {
  border-color: var(--fg-accent);
  background: color-mix(in srgb, var(--fg-accent) 12%, var(--fg-surface-2));
}
.wire-chip-del {
  border: 0; background: transparent; color: var(--fg-subtle); cursor: pointer;
  padding: 0 2px; font-size: 13px; line-height: 1;
}
.wire-chip-del:hover { color: var(--fg-err); }

/* Inline New Codex Thread Bar */
.create-thread-box {
  display: grid; gap: 7px; padding: 10px; border-radius: 10px;
  background: var(--fg-surface); border: 1px solid var(--fg-accent);
}
.create-thread-row { display: flex; gap: 6px; }

/* Bidirectional Bridge Feed */
.bridge-feed {
  display: grid; gap: 9px; max-height: 300px; overflow-y: auto;
  padding: 12px; border-radius: var(--fg-radius-sm);
  background: var(--fg-surface-soft); border: 1px solid var(--fg-border);
}
.bridge-msg {
  max-width: 86%; padding: 10px 13px; border-radius: 12px;
  border: 1px solid var(--fg-border); display: grid; gap: 5px; font-size: 12.5px; line-height: 1.5;
}
.bridge-msg.from-agy {
  justify-self: start;
  background: color-mix(in srgb, var(--fg-accent) 10%, var(--fg-surface));
  border-color: color-mix(in srgb, var(--fg-accent) 28%, var(--fg-border));
}
.bridge-msg.from-codex {
  justify-self: end;
  background: color-mix(in srgb, var(--fg-ok) 9%, var(--fg-surface));
  border-color: color-mix(in srgb, var(--fg-ok) 28%, var(--fg-border));
}
.bridge-msg.is-needs-input {
  border-color: color-mix(in srgb, var(--fg-warn) 55%, var(--fg-border));
  background: color-mix(in srgb, var(--fg-warn) 10%, var(--fg-surface));
}
.bridge-msg-head {
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  font-size: 11px; color: var(--fg-muted);
}
.bridge-composer {
  display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
}
.bridge-input {
  flex: 1; min-width: 200px; padding: 9px 12px; border-radius: 10px;
  border: 1px solid var(--fg-border-strong); background: var(--fg-surface-soft);
  color: var(--fg-text); font-size: 12.5px; outline: none;
}
.bridge-input:focus { border-color: var(--fg-accent); }
.seg-pill {
  display: inline-flex; padding: 2px; border-radius: 9px;
  background: var(--fg-surface-2); border: 1px solid var(--fg-border);
}
.seg-btn {
  border: 0; background: transparent; color: var(--fg-muted);
  padding: 5px 9px; border-radius: 7px; font-size: 11.5px; font-weight: 600; cursor: pointer;
}
.seg-btn[aria-pressed="true"] { background: var(--fg-surface); color: var(--fg-text); box-shadow: 0 1px 3px rgba(0,0,0,0.16); }

/* ============================================================
   TAB 3: JOBS & DIFF INSPECTOR
   ============================================================ */
.jobs-layout { display: grid; grid-template-columns: 320px minmax(0, 1fr); gap: 12px; align-items: start; }
.jobs-list { display: grid; gap: 7px; max-height: calc(100vh - 300px); overflow-y: auto; padding-right: 2px; }
.job-card {
  width: 100%; text-align: left; padding: 10px 11px; border-radius: 10px;
  border: 1px solid var(--fg-border); background: var(--fg-surface-soft); color: var(--fg-text);
  display: grid; gap: 4px; cursor: pointer; transition: border-color 140ms ease, background 140ms ease;
}
.job-card:hover { border-color: var(--fg-border-strong); background: var(--fg-surface-2); }
.job-card[aria-pressed="true"] { border-color: var(--fg-accent); box-shadow: inset 2px 0 0 var(--fg-accent); background: var(--fg-surface-2); }
.filter-row { display: flex; gap: 5px; flex-wrap: wrap; }
.filter-btn {
  padding: 4px 9px; border-radius: 7px; border: 1px solid var(--fg-border);
  background: var(--fg-surface-soft); color: var(--fg-muted); font-size: 11.5px; font-weight: 600; cursor: pointer;
}
.filter-btn[aria-pressed="true"] {
  background: color-mix(in srgb, var(--fg-accent) 16%, transparent);
  border-color: color-mix(in srgb, var(--fg-accent) 45%, transparent); color: var(--fg-text);
}
.subtab-bar { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; }
.subtabs { display: flex; gap: 5px; flex-wrap: wrap; }
.subtab {
  padding: 5px 10px; border-radius: 8px; border: 1px solid transparent;
  background: transparent; color: var(--fg-muted); font-size: 12px; font-weight: 600; cursor: pointer;
}
.subtab[aria-selected="true"] { background: var(--fg-surface-2); border-color: var(--fg-border); color: var(--fg-text); }
.detail-box {
  padding: 13px 14px; border-radius: var(--fg-radius-sm);
  background: var(--fg-surface-soft); border: 1px solid var(--fg-border);
  max-height: 440px; overflow-y: auto; font-size: 12.5px; line-height: 1.55;
}
.detail-box pre { margin: 0; white-space: pre-wrap; word-break: break-word; font-family: var(--fg-mono); font-size: 11.5px; }

/* ============================================================
   TAB 4: HOST, MCP PROCESS & LIVE LOGS
   ============================================================ */
.proc-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; }
.proc-card {
  padding: 15px 16px; border-radius: var(--fg-radius);
  background: var(--fg-surface); border: 1px solid var(--fg-border); box-shadow: var(--fg-shadow);
  display: grid; gap: 11px;
}
.proc-metrics { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 8px; }
.proc-metric {
  padding: 8px 10px; border-radius: 9px; background: var(--fg-surface-soft); border: 1px solid var(--fg-border);
  display: grid; gap: 2px;
}
.proc-metric small { font-size: 10.5px; color: var(--fg-subtle); }
.proc-metric strong { font: 700 14px/1.2 var(--fg-mono); }
.log-console {
  padding: 11px 13px; border-radius: var(--fg-radius-sm);
  background: var(--fg-surface-soft); border: 1px solid var(--fg-border);
  font-family: var(--fg-mono); font-size: 11.5px; line-height: 1.55;
  max-height: 310px; overflow-y: auto; display: grid; gap: 4px;
}
.log-line { display: flex; gap: 9px; align-items: baseline; }
.log-ts { color: var(--fg-subtle); flex: none; }
.log-src {
  flex: none; padding: 0 5px; border-radius: 4px; font-size: 10px; font-weight: 650;
  background: var(--fg-surface-2); color: var(--fg-muted);
}
.log-line[data-level="error"] .log-msg { color: var(--fg-err); }
.log-line[data-level="warn"] .log-msg { color: var(--fg-warn); }
.log-msg { word-break: break-word; color: var(--fg-text); }
.lock-banner {
  display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
  padding: 10px 13px; border-radius: 10px; font-size: 12px;
  background: color-mix(in srgb, var(--fg-ok) 10%, var(--fg-surface-soft));
  border: 1px solid color-mix(in srgb, var(--fg-ok) 30%, var(--fg-border)); color: var(--fg-ok);
}
.lock-banner.is-busy {
  background: color-mix(in srgb, var(--fg-warn) 12%, var(--fg-surface-soft));
  border-color: color-mix(in srgb, var(--fg-warn) 38%, var(--fg-border)); color: var(--fg-warn);
}

@media (max-width: 980px) {
  .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .bento, .quota-grid, .proc-grid, .jobs-layout { grid-template-columns: 1fr; }
  .topo-stage { grid-template-columns: 1fr; gap: 10px; }
  .wire-mid-col, .wire-svg-layer, .port-dot { display: none; }
  .jobs-list { max-height: 280px; }
}
@media (max-width: 600px) {
  .g-shell { padding: 10px 11px 22px; }
  .proc-metrics { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
`;

// ── Client State ──────────────────────────────────────────────────────────
let state: LiveStatePayload | null = null;
let runtimeFull: RuntimeSnapshot | null = null;
let topology: TopologyPayload | null = null;

let activeTab: MainTab = "overview";
let chartMode: "calls" | "tokens" = "calls";
let selectedJobId: string | null = null;
let selectedJobDetail: { job: LiveJob; events: LiveEvent[] } | null = null;
let jobDetailTab: "steps" | "summary" | "diff" | "meta" = "steps";
let jobFilter: "all" | "running" | "completed" | "failed" = "all";
let jobSearch = "";

// Topology wiring UX state (Apple 2-click simplicity)
let agySearch = "";
let codexSearch = "";
let pairingAgyId: string | null = null;
let activeBindingId: string | null = null;
let showCreateCodex = false;
let composerSandbox: "read-only" | "workspace-write" = "read-only";
let logFilter: "all" | "stderr" | "lifecycle" = "all";

let sseStatus: "connecting" | "ok" | "reconnecting" = "connecting";
let eventSource: EventSource | null = null;
let overviewOrb: ParticleOrb | null = null;
let overviewOrbCanvas: HTMLCanvasElement | null = null;
let jobOrb: ParticleOrb | null = null;
let jobOrbCanvas: HTMLCanvasElement | null = null;
let wireRaf = 0;

function isNativeShell(): boolean {
  try {
    return new URLSearchParams(window.location.search).get("native") === "1";
  } catch {
    return false;
  }
}

function initTheme(): void {
  const saved = localStorage.getItem("gravdex-theme");
  const prefersLight = window.matchMedia?.("(prefers-color-scheme: light)").matches;
  const theme = saved === "light" || saved === "dark" ? saved : prefersLight ? "light" : "dark";
  document.documentElement.dataset.theme = theme;
  if (isNativeShell()) document.body.classList.add("is-native-shell");
}

function toggleTheme(): void {
  const next = document.documentElement.dataset.theme === "light" ? "dark" : "light";
  document.documentElement.dataset.theme = next;
  localStorage.setItem("gravdex-theme", next);
  render();
}

function fmtUptime(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m}m ${s % 60}s`;
  const h = Math.floor(m / 60);
  return `${h}h ${m % 60}m`;
}

function fmtRelativeTs(isoOrEpoch: string | number | undefined): string {
  if (!isoOrEpoch) return "—";
  let tsMs = 0;
  if (typeof isoOrEpoch === "number") {
    tsMs = isoOrEpoch > 1e12 ? isoOrEpoch : isoOrEpoch * 1000;
  } else {
    const parsed = Date.parse(isoOrEpoch);
    if (!Number.isNaN(parsed)) tsMs = parsed;
  }
  if (!tsMs) return "—";
  const diffSec = Math.max(0, Math.floor((Date.now() - tsMs) / 1000));
  if (diffSec < 45) return "刚刚";
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)} 分钟前`;
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)} 小时前`;
  return `${Math.floor(diffSec / 86400)} 天前`;
}

function fmtResetCountdown(resetsAt?: number | null): string {
  if (!resetsAt) return "—";
  const targetMs = resetsAt > 1e12 ? resetsAt : resetsAt * 1000;
  const diff = Math.max(0, Math.floor((targetMs - Date.now()) / 1000));
  if (diff <= 0) return "即将重置";
  const d = Math.floor(diff / 86400);
  const h = Math.floor((diff % 86400) / 3600);
  const m = Math.floor((diff % 3600) / 60);
  if (d > 0) return `${d}d ${h}h 后重置`;
  if (h > 0) return `${h}h ${m}m 后重置`;
  return `${m}m 后重置`;
}

function statusMeta(st: string): { cls: string; text: string } {
  switch (st) {
    case "running":
      return { cls: "st-warn", text: "运行中" };
    case "completed":
      return { cls: "st-ok", text: "已完成" };
    case "cancelled":
      return { cls: "st-muted", text: "已取消" };
    case "orphaned":
      return { cls: "st-err", text: "孤儿中断" };
    default:
      return { cls: "st-err", text: st === "failed" ? "失败" : st || "未知" };
  }
}

async function apiPost(path: string, body: Record<string, unknown> = {}): Promise<any> {
  const resp = await fetch(path, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Codex-Live": "1" },
    body: JSON.stringify(body),
  });
  const data = await resp.json().catch(() => ({}));
  if (!resp.ok) throw new Error(data.error || `HTTP ${resp.status}`);
  return data;
}

async function fetchState(): Promise<void> {
  const resp = await fetch("/api/state", { cache: "no-store" });
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  state = (await resp.json()) as LiveStatePayload;
  if (!selectedJobId && state.jobs.length > 0) {
    selectedJobId = state.jobs[0].job_id;
    void fetchJobDetail(selectedJobId);
  }
  if (!activeBindingId && (state.bindings?.length || 0) > 0) {
    activeBindingId = state.bindings![0].id;
  }
  render();
}

async function fetchTopology(force = false): Promise<void> {
  try {
    const data = force
      ? await apiPost("/api/topology/refresh", {})
      : await fetch("/api/topology", { cache: "no-store" }).then((r) => r.json());
    topology = data as TopologyPayload;
    if (!activeBindingId && topology.bindings.length > 0) {
      activeBindingId = topology.bindings[0].id;
    }
    if (activeBindingId && !topology.bindings.some((b) => b.id === activeBindingId)) {
      activeBindingId = topology.bindings[0]?.id ?? null;
    }
    render();
    scheduleWireDraw();
  } catch (err) {
    showToast(`刷新会话拓扑失败：${String(err)}`);
  }
}

async function fetchRuntime(): Promise<void> {
  try {
    const resp = await fetch("/api/runtime", { cache: "no-store" });
    if (!resp.ok) return;
    runtimeFull = (await resp.json()) as RuntimeSnapshot;
    render();
  } catch {
    // ignore transient poll error
  }
}

async function fetchJobDetail(jobId: string): Promise<void> {
  try {
    const resp = await fetch(`/api/jobs/${encodeURIComponent(jobId)}`, { cache: "no-store" });
    if (!resp.ok) return;
    const data = await resp.json();
    if (selectedJobId === jobId) {
      selectedJobDetail = data;
      render();
    }
  } catch {
    // ignore
  }
}

function connectSSE(): void {
  if (eventSource) {
    eventSource.close();
    eventSource = null;
  }
  sseStatus = "connecting";
  const es = new EventSource("/api/stream");
  eventSource = es;

  es.addEventListener("snapshot", (ev) => {
    try {
      state = JSON.parse((ev as MessageEvent).data) as LiveStatePayload;
      sseStatus = "ok";
      if (!selectedJobId && state.jobs.length > 0) {
        selectedJobId = state.jobs[0].job_id;
        void fetchJobDetail(selectedJobId);
      }
      if (!activeBindingId && (state.bindings?.length || 0) > 0) {
        activeBindingId = state.bindings![0].id;
      }
      render();
    } catch {
      // ignore
    }
  });

  es.addEventListener("runtime", (ev) => {
    try {
      const rt = JSON.parse((ev as MessageEvent).data) as RuntimeSnapshot;
      if (state) state.runtime = rt;
      if (runtimeFull) {
        runtimeFull = { ...runtimeFull, ...rt, logs: runtimeFull.logs };
      }
      sseStatus = "ok";
      render();
    } catch {
      // ignore
    }
  });

  es.addEventListener("job", (ev) => {
    try {
      const updated = JSON.parse((ev as MessageEvent).data) as LiveJob;
      sseStatus = "ok";
      if (state) {
        const idx = state.jobs.findIndex((j) => j.job_id === updated.job_id);
        if (idx >= 0) state.jobs[idx] = { ...state.jobs[idx], ...updated };
        else state.jobs.unshift(updated);
      }
      if (selectedJobId === updated.job_id) {
        if (selectedJobDetail) selectedJobDetail.job = { ...selectedJobDetail.job, ...updated };
        else void fetchJobDetail(updated.job_id);
      }
      render();
    } catch {
      // ignore
    }
  });

  es.addEventListener("event", (ev) => {
    try {
      const item = JSON.parse((ev as MessageEvent).data) as LiveEvent;
      if (selectedJobId && item.job_id === selectedJobId && selectedJobDetail) {
        selectedJobDetail.events.push(item);
        if (selectedJobDetail.events.length > 250) selectedJobDetail.events.shift();
        render();
      }
    } catch {
      // ignore
    }
  });

  es.addEventListener("topology", () => {
    void fetchState();
    if (activeTab === "topology" || topology) void fetchTopology(false);
  });

  es.addEventListener("bridge_message", (ev) => {
    try {
      const msg = JSON.parse((ev as MessageEvent).data) as BridgeMessage;
      if (topology) {
        topology.messages.push(msg);
        if (topology.messages.length > 150) topology.messages.shift();
      }
      render();
      scheduleWireDraw();
    } catch {
      // ignore
    }
  });

  es.onerror = () => {
    sseStatus = "reconnecting";
    render();
  };
}

function switchTab(tab: MainTab): void {
  activeTab = tab;
  if (tab === "topology" && !topology) void fetchTopology(false);
  if (tab === "runtime") void fetchRuntime();
  render();
  if (tab === "topology") scheduleWireDraw();
}

(window as unknown as Record<string, unknown>).__gravdexSwitchTab = switchTab;

// ── Mini Quota Ring SVG (Exact Codex Monitor 28px Ring) ───────────────────
function renderQuotaRing(remPct: number): string {
  const usedPct = Math.max(0, Math.min(100, 100 - remPct));
  const r = 11;
  const c = 2 * Math.PI * r;
  const dash = (remPct / 100) * c;
  const stroke = usedPct >= 90 ? "var(--fg-err)" : usedPct >= 70 ? "var(--fg-warn)" : "var(--fg-bar-1)";
  return `<svg class="quota-ring" viewBox="0 0 28 28" aria-hidden="true">
    <circle cx="14" cy="14" r="${r}" fill="none" stroke="var(--fg-border-strong)" stroke-width="2.6"/>
    <circle cx="14" cy="14" r="${r}" fill="none" stroke="${stroke}" stroke-width="2.6" stroke-linecap="round"
      stroke-dasharray="${dash.toFixed(1)} ${c.toFixed(1)}" transform="rotate(-90 14 14)"/>
  </svg>`;
}

function renderQuotaBox(label: string, win: QuotaWindow | null | undefined): string {
  if (!win) {
    return `<div class="quota-item"><div class="quota-body"><span class="quota-name">${escapeHtml(label)}</span><span class="quota-foot">暂无数据</span></div></div>`;
  }
  const rem = Math.max(0, Math.min(100, Math.round(win.remaining_percent)));
  const used = Math.max(0, Math.min(100, Math.round(win.used_percent)));
  const fillCls = used >= 90 ? "q-err" : used >= 70 ? "q-warn" : "q-ok";
  return `<div class="quota-item">
    ${renderQuotaRing(rem)}
    <div class="quota-body">
      <div class="quota-top">
        <span class="quota-name">${escapeHtml(label)}</span>
        <span class="quota-rem">剩余 ${rem}%</span>
      </div>
      <div class="quota-bar"><div class="quota-fill ${fillCls}" style="width:${rem}%"></div></div>
      <div class="quota-foot">
        <span>已用 ${used}%</span>
        <span>${escapeHtml(fmtResetCountdown(win.resets_at))}</span>
      </div>
    </div>
  </div>`;
}

// ── Tab 1: Overview (Codex Monitor Bento) ─────────────────────────────────
function renderOverviewTab(s: LiveStatePayload): string {
  const stats = s.telemetry.stats;
  const rt = s.runtime;
  const bindings = (s.bindings || []).filter((b) => b.enabled);
  const runningJobs = s.jobs.filter((j) => j.status === "running");
  const heroJob = runningJobs[0] || s.jobs[0] || null;
  const isRunning = heroJob?.status === "running";
  const heroSteps = (heroJob?.steps || []).slice(-4);
  const elapsedMs = heroJob
    ? isRunning && heroJob.started_at_ts
      ? Math.max(0, Date.now() - heroJob.started_at_ts * 1000)
      : heroJob.elapsed_ms || heroJob.duration_ms || 0
    : 0;

  const wireRibbon =
    bindings.length > 0
      ? `<div class="wire-ribbon">
          <div class="wire-ribbon-left">
            <span class="role-tag master">主控</span>
            <span class="wire-node-chip">${escapeHtml(bindings[0].agy_title)}</span>
            <span class="wire-arrow">━━━●━━━▶</span>
            <span class="role-tag worker">从属</span>
            <span class="wire-node-chip">${escapeHtml(bindings[0].codex_title)}</span>
            ${bindings.length > 1 ? `<span class="meta">等 ${bindings.length} 条连线</span>` : ""}
          </div>
          <button class="btn btn-sm" data-goto="topology">管理会话连线 →</button>
        </div>`
      : `<div class="wire-ribbon">
          <div class="wire-ribbon-left">
            <span>尚未建立 Antigravity ↔ Codex 会话连线，点两下即可绑定，告别手写 Session ID</span>
          </div>
          <button class="btn btn-sm btn-accent" data-goto="topology">去连线 →</button>
        </div>`;

  const heroTitle = !heroJob
    ? "待命中 · 随时准备协作"
    : isRunning
      ? `${heroJob.phase === "coding" ? "编写代码中" : heroJob.phase === "executing" ? "执行命令中" : "深度思考中"} (${formatDuration(elapsedMs)})`
      : heroJob.status === "completed"
        ? `最近任务已完成 (${formatDuration(elapsedMs)})`
        : `最近任务异常 (${statusMeta(heroJob.status).text})`;

  const phaseText = !heroJob
    ? "空闲"
    : isRunning
      ? heroJob.phase === "coding"
        ? "编辑文件"
        : heroJob.phase === "executing"
          ? "运行命令"
          : "深度推理"
      : heroJob.status === "completed"
        ? "已完成"
        : statusMeta(heroJob.status).text;

  const stepsHtml =
    heroSteps.length > 0
      ? `<div class="orb-step-list">${heroSteps
          .map((st, idx) => {
            const isAct = isRunning && idx === heroSteps.length - 1;
            return `<div class="orb-step-item ${isAct ? "is-active" : ""}">
              <span class="orb-step-icon">${isAct ? stepKindIcon(st.kind) : ICONS.check}</span>
              <span class="orb-step-label">${escapeHtml(st.label)}</span>
              <span class="mono" style="font-size:11px;color:var(--fg-subtle)">${escapeHtml(formatClockTime(st.ts))}</span>
            </div>`;
          })
          .join("")}</div>`
      : "";

  const quota = s.telemetry.quota;
  const planBadge = quota?.plan_type ? `${String(quota.plan_type).toUpperCase()} · 官方 RPC 实时同步` : "官方 RPC 实时同步";
  const days: TelemetryDay[] = stats.daily_7d || [];
  const maxVal = Math.max(1, ...days.map((d) => (chartMode === "calls" ? d.calls : d.tokens)));
  const todayStr = new Date().toISOString().slice(0, 10);

  const models = (stats.by_model || []).slice(0, 4);
  const maxModelCalls = Math.max(1, ...models.map((m) => m.calls));

  const mcpAliveText = rt
    ? `${rt.mcp_server.host_name} · PID ${rt.mcp_server.pid}`
    : `PID ${s.pid}`;
  const codexStateText = rt
    ? rt.codex_engine.state === "running"
      ? `运行中 · PID ${rt.codex_engine.pid}`
      : rt.codex_engine.state === "standby"
        ? "按需待命（健康）"
        : "异常退出"
    : "就绪";

  return `
    ${wireRibbon}
    <section class="section">
      <div class="orb-hero-top">
        <div class="orb-canvas-wrap"><canvas id="overview-orb"></canvas></div>
        <div class="orb-head-info">
          <div class="orb-title-row">
            <div class="orb-title-left">
              <span class="orb-title">${escapeHtml(heroTitle)}</span>
              <span class="phase-chip" data-ok="${!isRunning && heroJob?.status === "completed"}" data-err="${!isRunning && heroJob && heroJob.status !== "completed"}">${escapeHtml(phaseText)}</span>
            </div>
            <span class="mono" style="font-size:11.5px;color:var(--fg-muted)">${escapeHtml(heroJob?.model || s.telemetry.defaults.default_model || "gpt-6.2-astra")} · ${escapeHtml(heroJob?.reasoning_effort || s.telemetry.defaults.default_reasoning_effort || "low")}</span>
          </div>
          <div class="orb-sub">${escapeHtml(heroJob?.progress_note || heroJob?.prompt_preview || "所有进程心跳正常，可随时从 Antigravity 或连线画布派发任务")}</div>
        </div>
      </div>
      <div class="dot-progress">
        <div class="dot-pill" data-done="${!isRunning && heroJob?.status === "completed"}" data-idle="${!heroJob}" style="width:${isRunning ? Math.min(84, 24 + heroSteps.length * 12) : 100}%"></div>
        ${isRunning || !heroJob ? `<div class="dot-ticks">${Array.from({ length: 12 }, () => `<i class="dot-tick"></i>`).join("")}</div>` : ""}
      </div>
      ${stepsHtml}
      <div class="orb-hero-foot">
        <span>累计调用 ${stats.total_calls} · 今日 ${stats.today_calls} · 平均耗时 ${formatDuration(stats.avg_duration_ms)}</span>
        <div style="display:flex;gap:6px">
          ${isRunning && heroJob ? `<button class="btn btn-sm btn-danger" data-cancel-job="${escapeHtml(heroJob.job_id)}">中断任务</button>` : ""}
          ${heroJob ? `<button class="btn btn-sm" data-open-job="${escapeHtml(heroJob.job_id)}">查看详情与 Diff →</button>` : ""}
        </div>
      </div>
    </section>

    <section class="section">
      <div class="section-head">
        <div class="section-title">${ICONS.gauge}<h2>Codex 官方额度</h2></div>
        <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
          <span class="pill st-ok">${SHIELD_SVG} ${escapeHtml(planBadge)}</span>
          <button class="btn btn-sm" id="btn-ov-quota">刷新额度</button>
        </div>
      </div>
      <div class="quota-grid">
        ${renderQuotaBox("5 小时额度", quota?.primary)}
        ${renderQuotaBox("周额度 (7 天)", quota?.secondary)}
      </div>
    </section>

    <section class="kpi-grid">
      <div class="kpi-card">
        <div class="kpi-head"><h3>调用次数（今日 / 累计）</h3></div>
        <div class="kpi-value">${stats.today_calls} <span style="font-size:14px;color:var(--fg-muted);font-weight:500">/ ${stats.total_calls}</span></div>
        <div class="kpi-foot">成功 ${stats.success_count} · 失败 ${stats.failed_count}</div>
      </div>
      <div class="kpi-card">
        <div class="kpi-head"><h3>累计 Token</h3></div>
        <div class="kpi-value">${formatTokens(stats.total_tokens)}</div>
        ${renderTokenVial({
          input_tokens: stats.input_tokens,
          cached_input_tokens: stats.cached_input_tokens,
          output_tokens: stats.output_tokens,
          reasoning_output_tokens: stats.reasoning_output_tokens,
          total_tokens: stats.total_tokens,
        })}
        <div class="kpi-foot">缓存命中率 ${Math.round((stats.cache_hit_rate || 0) * 100)}%</div>
      </div>
      <div class="kpi-card">
        <div class="kpi-head"><h3>平均耗时</h3></div>
        <div class="kpi-value">${formatDuration(stats.avg_duration_ms)}</div>
        <div class="kpi-foot">P95 ${formatDuration(stats.p95_duration_ms || 0)}</div>
      </div>
      <div class="kpi-card is-clickable" data-goto="runtime" title="点击查看完整进程、写锁与实时日志">
        <div class="kpi-head"><h3>后台宿主与进程</h3><span class="tab-dot"></span></div>
        <div class="kpi-value" style="font-size:14.5px">${escapeHtml(mcpAliveText)}</div>
        <div class="kpi-foot">Codex: ${escapeHtml(codexStateText)}${rt?.mcp_server.rss_mb != null ? ` · ${rt.mcp_server.rss_mb} MB` : ""}</div>
      </div>
    </section>

    <section class="bento">
      <div class="section">
        <div class="section-head">
          <div class="section-title">${ICONS.chart}<h2>近 7 天趋势</h2></div>
          <div class="seg-pill">
            <button class="seg-btn" data-chart-mode="calls" aria-pressed="${chartMode === "calls"}">调用数</button>
            <button class="seg-btn" data-chart-mode="tokens" aria-pressed="${chartMode === "tokens"}">Token 量</button>
          </div>
        </div>
        <div class="chart-stage">
          <div class="chart-gridlines"><i></i><i></i><i></i></div>
          <div class="chart-bars">
            ${days
              .map((d) => {
                const v = chartMode === "calls" ? d.calls : d.tokens;
                const hPct = Math.max(v > 0 ? 8 : 3, Math.round((v / maxVal) * 100));
                const isToday = d.date === todayStr;
                return `<div class="chart-col ${isToday ? "is-today" : ""}">
                  <div class="chart-tooltip"><strong>${escapeHtml(d.date)}</strong><br/>调用 ${d.calls} 次 · ${formatTokens(d.tokens)}${d.failed ? `<br/>失败 ${d.failed}` : ""}</div>
                  <span class="chart-val mono">${chartMode === "calls" ? d.calls : formatTokens(d.tokens)}</span>
                  <div class="chart-bar-wrap"><div class="chart-bar" style="height:${hPct}%"></div></div>
                  <span class="chart-day">${escapeHtml(d.label)}</span>
                </div>`;
              })
              .join("")}
          </div>
        </div>
      </div>

      <div class="bento-col">
        <div class="section">
          <div class="section-head">
            <div class="section-title">${ICONS.layers}<h2>模型与推理分布</h2></div>
            <span class="meta">${models.length} 个模型</span>
          </div>
          ${
            models.length === 0
              ? `<div class="meta">暂无调用分布</div>`
              : models
                  .map((m) => {
                    const pct = Math.max(8, Math.round((m.calls / maxModelCalls) * 100));
                    const effs = Object.entries(m.efforts || {})
                      .map(([k, v]) => `${renderEffortPips(k)} <span class="mono">${v}</span>`)
                      .join(" ");
                    return `<div class="model-row">
                      <div style="display:flex;justify-content:space-between;align-items:center;gap:8px">
                        ${renderModelBadge(m.model)}
                        <span class="mono" style="font-size:11.5px;color:var(--fg-muted)">${m.calls} · ${formatTokens(m.total_tokens)}</span>
                      </div>
                      <div class="bar-track"><div class="bar-fill" style="width:${pct}%"></div></div>
                      <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center">${effs}</div>
                    </div>`;
                  })
                  .join("")
          }
        </div>

        <div class="section">
          <div class="section-head">
            <div class="section-title">${SHIELD_SVG}<h2>协议与运行态健康</h2></div>
            <span class="pill st-ok">官方直连 · 零风控</span>
          </div>
          <div class="health-list">
            <div class="health-row"><span class="health-key">托管宿主</span><span class="health-val mono">${escapeHtml(rt?.mcp_server.host_name || "Antigravity")} (PID ${rt?.mcp_server.pid || s.pid})</span></div>
            <div class="health-row"><span class="health-key">Codex 引擎</span><span class="health-val mono">${escapeHtml(codexStateText)}</span></div>
            <div class="health-row"><span class="health-key">活跃写锁</span><span class="health-val">${(rt?.active_writers?.length || 0) === 0 ? "无冲突 · 工作区空闲" : `${rt!.active_writers.length} 个写入锁运行中`}</span></div>
            <div class="health-row"><span class="health-key">通信协议</span><span class="health-val mono">codex app-server --stdio</span></div>
          </div>
        </div>
      </div>
    </section>
  `;
}

// ── Tab 2: Visual Session Wiring Canvas & Bidirectional Bridge ────────────
function renderTopologyTab(s: LiveStatePayload): string {
  const topo = topology;
  if (!topo) {
    return `<section class="section"><div class="meta">正在加载 Antigravity 与 Codex 会话列表…</div></section>`;
  }

  const agyQ = agySearch.trim().toLowerCase();
  const codexQ = codexSearch.trim().toLowerCase();

  const agyList = topo.agy_sessions.filter(
    (a) =>
      !agyQ ||
      a.title.toLowerCase().includes(agyQ) ||
      a.project_name.toLowerCase().includes(agyQ) ||
      a.id.toLowerCase().includes(agyQ),
  );
  const codexList = topo.codex_threads.filter(
    (c) =>
      !codexQ ||
      c.name.toLowerCase().includes(codexQ) ||
      c.project_name.toLowerCase().includes(codexQ) ||
      c.preview.toLowerCase().includes(codexQ) ||
      c.id.toLowerCase().includes(codexQ),
  );

  const selectedAgy = pairingAgyId ? topo.agy_sessions.find((a) => a.id === pairingAgyId) || null : null;
  const activeBinding =
    (activeBindingId ? topo.bindings.find((b) => b.id === activeBindingId) : null) || topo.bindings[0] || null;
  const activeMsgs = activeBinding
    ? topo.messages.filter(
        (m) => m.binding_id === activeBinding.id || m.codex_thread_id === activeBinding.codex_thread_id,
      )
    : topo.messages.slice(-20);

  const runningThreadIds = new Set(s.jobs.filter((j) => j.status === "running").map((j) => j.thread_id || ""));

  const guideHtml = selectedAgy
    ? `<div class="topo-guide" data-pairing="true">
        <span><strong>已选中主控「${escapeHtml(selectedAgy.title)}」</strong> — 现在点击右侧任意一个 Codex 会话即可瞬间连线（同项目已高亮推荐）</span>
        <button class="btn btn-sm" id="btn-cancel-pair">取消选择</button>
      </div>`
    : `<div class="topo-guide">
        <span><strong>两步极简连线：</strong>① 点左侧 Antigravity 会话 → ② 点右侧 Codex 会话即自动绑定，以后再也不用改 <code class="mono">GEMINI.md</code> 写会话 ID。</span>
        <button class="btn btn-sm" id="btn-refresh-topo">刷新两端列表</button>
      </div>`;

  const wireChipsHtml =
    topo.bindings.length > 0
      ? `<div class="wire-pill-list">
          ${topo.bindings
            .map((b) => {
              const isAct = activeBinding?.id === b.id;
              const isBusy = runningThreadIds.has(b.codex_thread_id);
              return `<span class="wire-chip" data-active="${isAct}" data-select-wire="${escapeHtml(b.id)}">
                <span class="tab-dot" data-state="${!b.enabled ? "warn" : isBusy ? "warn" : "ok"}"></span>
                <strong>${escapeHtml(b.agy_title)}</strong>
                <span style="color:var(--fg-accent)">→</span>
                <span>${escapeHtml(b.codex_title)}</span>
                <button class="wire-chip-del" title="断开连线" data-del-wire="${escapeHtml(b.id)}">×</button>
              </span>`;
            })
            .join("")}
        </div>`
      : "";

  const leftCards =
    agyList.length === 0
      ? `<div class="meta" style="padding:12px">暂无已发现的 Antigravity 会话（在 Antigravity 任意对话发一句消息会自动同步到这里）</div>`
      : agyList
          .map((a) => {
            const isSel = pairingAgyId === a.id || (!pairingAgyId && activeBinding?.agy_conversation_id === a.id);
            const isWired = Boolean(a.binding_id && !a.disabled);
            const isRun = a.run_state === "RUN_STATE_RUNNING";
            return `<div class="session-node" role="button" tabindex="0"
                data-agy-node="${escapeHtml(a.id)}"
                data-selected="${isSel}"
                data-wired="${isWired}"
                data-disabled="${a.disabled}">
              <div class="node-top">
                <span class="node-title">${escapeHtml(a.title)}</span>
                <span class="pill ${a.disabled ? "st-muted" : isRun ? "st-warn" : "st-ok"}" style="font-size:10px;padding:1px 6px">
                  ${a.disabled ? "已关闭 Codex" : isRun ? "运行中" : isWired ? "已连线" : "待连线"}
                </span>
              </div>
              <div class="node-meta">
                <span>${escapeHtml(a.project_name)}</span>
                <div style="display:flex;align-items:center;gap:6px">
                  <span>${escapeHtml(fmtRelativeTs(a.update_time))}</span>
                  <button class="btn btn-sm" style="padding:1px 6px;font-size:10px" data-toggle-agy="${escapeHtml(a.id)}" data-next-disabled="${!a.disabled}">
                    ${a.disabled ? "启用" : "停用"}
                  </button>
                </div>
              </div>
              <span class="port-dot right" data-port-agy="${escapeHtml(a.id)}"></span>
            </div>`;
          })
          .join("");

  const createBoxHtml = showCreateCodex
    ? `<div class="create-thread-box">
        <div style="font-size:11.5px;font-weight:650">新建 Codex 会话</div>
        <input id="new-codex-name" class="topo-search" placeholder="给新会话起个易懂的名字（如：新功能开发）" />
        <input id="new-codex-cwd" class="topo-search mono" placeholder="项目目录路径" value="${escapeHtml(selectedAgy?.workspace_path || activeBinding?.cwd || "")}" />
        <div class="create-thread-row">
          <button class="btn btn-sm btn-accent" id="btn-submit-new-codex">创建并就绪</button>
          <button class="btn btn-sm" id="btn-cancel-new-codex">取消</button>
        </div>
      </div>`
    : "";

  const rightCards =
    codexList.length === 0
      ? `<div class="meta" style="padding:12px">未读取到 Codex 会话，点击上方「刷新」拉取本机线程列表</div>`
      : codexList
          .map((c) => {
            const wiredBinding = topo.bindings.find((b) => b.codex_thread_id === c.id && b.enabled);
            const isWired = Boolean(wiredBinding);
            const isSel = !pairingAgyId && activeBinding?.codex_thread_id === c.id;
            const isRec = Boolean(
              selectedAgy && selectedAgy.workspace_path && c.cwd && selectedAgy.workspace_path === c.cwd,
            );
            return `<div class="session-node" role="button" tabindex="0"
                data-codex-node="${escapeHtml(c.id)}"
                data-selected="${isSel}"
                data-wired="${isWired}"
                data-recommended="${isRec}">
              <span class="port-dot left" data-port-codex="${escapeHtml(c.id)}"></span>
              <div class="node-top">
                <span class="node-title">${escapeHtml(c.name)}</span>
                ${
                  isRec
                    ? `<span class="pill st-info" style="font-size:10px;padding:1px 6px">同项目推荐</span>`
                    : isWired
                      ? `<span class="pill st-ok" style="font-size:10px;padding:1px 6px">已连线</span>`
                      : ""
                }
              </div>
              <div class="node-sub">${escapeHtml(c.preview || shortCwd(c.cwd) || c.id.slice(0, 8))}</div>
              <div class="node-meta">
                <span>${escapeHtml(c.project_name || "通用")}${c.branch ? ` · ${escapeHtml(c.branch)}` : ""}</span>
                <span class="mono">${escapeHtml(c.model || "default")} · ${escapeHtml(fmtRelativeTs(c.updated_at))}</span>
              </div>
            </div>`;
          })
          .join("");

  const feedHtml =
    activeMsgs.length === 0
      ? `<div class="meta" style="text-align:center;padding:20px 8px">
          ${activeBinding ? `连线「${escapeHtml(activeBinding.agy_title)} ⇄ ${escapeHtml(activeBinding.codex_title)}」已就绪，在 Antigravity 派活或直接从下方发一句话，双向记录会实时出现在这里。` : "建立任意一条会话连线后，即可查看与直接参与双方通信。"}
        </div>`
      : activeMsgs
          .slice(-40)
          .map((m) => {
            const fromCodex = m.direction === "codex_to_agy";
            const who =
              m.direction === "user_to_codex"
                ? "Gravdex 直发 → Codex"
                : fromCodex
                  ? "Codex → Antigravity"
                  : "Antigravity → Codex";
            const badge =
              m.status === "needs_input"
                ? `<span class="pill st-warn" style="font-size:10px;padding:1px 6px">等待确认</span>`
                : m.status === "failed"
                  ? `<span class="pill st-err" style="font-size:10px;padding:1px 6px">异常</span>`
                  : m.duration_ms
                    ? `<span class="mono">${formatDuration(m.duration_ms)}</span>`
                    : "";
            return `<div class="bridge-msg ${fromCodex ? "from-codex" : "from-agy"} ${m.status === "needs_input" ? "is-needs-input" : ""}">
              <div class="bridge-msg-head">
                <strong>${escapeHtml(who)}</strong>
                <div style="display:flex;gap:8px;align-items:center">
                  ${badge}
                  ${m.changed_files_count ? `<span>改 ${m.changed_files_count} 文件</span>` : ""}
                  <span class="mono">${escapeHtml(formatClockTime(m.ts))}</span>
                </div>
              </div>
              <div>${renderLightMarkdown(m.content || "")}</div>
            </div>`;
          })
          .join("");

  return `
    <section class="section">
      ${guideHtml}
      ${wireChipsHtml}
      <div class="topo-stage" id="topo-stage">
        <div class="topo-col">
          <div class="topo-col-head">
            <span class="topo-col-title"><span class="role-tag master">主控</span> Antigravity 会话</span>
            <span class="meta">${agyList.length}</span>
          </div>
          <input id="agy-search" class="topo-search" placeholder="搜索 Antigravity 会话或项目…" value="${escapeHtml(agySearch)}" />
          <div class="topo-list" id="agy-list">${leftCards}</div>
        </div>

        <div class="wire-mid-col">
          ${topo.bindings.length === 0 ? `<div class="wire-empty-badge">点左再点右<br/>建立神经连线</div>` : ""}
        </div>

        <div class="topo-col">
          <div class="topo-col-head">
            <span class="topo-col-title"><span class="role-tag worker">从属</span> Codex 会话</span>
            <div style="display:flex;gap:5px">
              <button class="btn btn-sm" id="btn-toggle-new-codex">+ 新建</button>
            </div>
          </div>
          ${createBoxHtml}
          <input id="codex-search" class="topo-search" placeholder="搜索 Codex 会话或分支…" value="${escapeHtml(codexSearch)}" />
          <div class="topo-list" id="codex-list">${rightCards}</div>
        </div>

        <svg class="wire-svg-layer" id="wire-svg" aria-hidden="true">
          <defs>
            <linearGradient id="wire-grad-idle" x1="0%" y1="0%" x2="100%" y2="0%">
              <stop offset="0%" stop-color="#3b82f6"/>
              <stop offset="100%" stop-color="#38bdf8"/>
            </linearGradient>
            <linearGradient id="wire-grad-live" x1="0%" y1="0%" x2="100%" y2="0%">
              <stop offset="0%" stop-color="#38bdf8"/>
              <stop offset="100%" stop-color="#10b981"/>
            </linearGradient>
          </defs>
          <g id="wire-svg-group"></g>
        </svg>
      </div>
    </section>

    <section class="section">
      <div class="section-head">
        <div class="section-title">
          ${ICONS.activity}
          <h2>双向对话信道${activeBinding ? ` · ${escapeHtml(activeBinding.agy_title)} ⇄ ${escapeHtml(activeBinding.codex_title)}` : ""}</h2>
        </div>
        ${
          activeBinding
            ? `<div style="display:flex;gap:6px;flex-wrap:wrap">
                <button class="btn btn-sm" data-copy-text="${escapeHtml(activeBinding.codex_thread_id)}">复制 Codex ID</button>
                <button class="btn btn-sm btn-danger" data-del-wire="${escapeHtml(activeBinding.id)}">断开此连线</button>
              </div>`
            : ""
        }
      </div>
      <div class="bridge-feed" id="bridge-feed">${feedHtml}</div>
      ${
        activeBinding
          ? `<form class="bridge-composer" id="bridge-form">
              <input id="bridge-input" class="bridge-input" placeholder="直接给已连线的「${escapeHtml(activeBinding.codex_title)}」发指令或追问…" autocomplete="off" />
              <div class="seg-pill">
                <button type="button" class="seg-btn" data-comp-sandbox="read-only" aria-pressed="${composerSandbox === "read-only"}">只读询问</button>
                <button type="button" class="seg-btn" data-comp-sandbox="workspace-write" aria-pressed="${composerSandbox === "workspace-write"}">编码执行</button>
              </div>
              <button type="submit" class="btn btn-accent">发送</button>
            </form>`
          : ""
      }
    </section>
  `;
}

// Compute crisp dynamic cubic Bezier wires from live DOM port coordinates
function drawWires(): void {
  const stage = document.getElementById("topo-stage");
  const group = document.getElementById("wire-svg-group");
  if (!stage || !group || !topology) return;

  const stageRect = stage.getBoundingClientRect();
  if (stageRect.width < 680) {
    group.innerHTML = "";
    return;
  }

  const runningThreads = new Set(
    (state?.jobs || []).filter((j) => j.status === "running").map((j) => j.thread_id || ""),
  );

  const parts: string[] = [];
  for (const b of topology.bindings) {
    if (!b.enabled) continue;
    const leftPort = stage.querySelector<HTMLElement>(`[data-port-agy="${CSS.escape(b.agy_conversation_id)}"]`);
    const rightPort = stage.querySelector<HTMLElement>(`[data-port-codex="${CSS.escape(b.codex_thread_id)}"]`);
    if (!leftPort || !rightPort) continue;

    const lRect = leftPort.getBoundingClientRect();
    const rRect = rightPort.getBoundingClientRect();
    const x1 = lRect.left + lRect.width / 2 - stageRect.left;
    const y1 = lRect.top + lRect.height / 2 - stageRect.top;
    const x2 = rRect.left + rRect.width / 2 - stageRect.left;
    const y2 = rRect.top + rRect.height / 2 - stageRect.top;

    // Skip lines whose endpoints scrolled outside the column viewport
    if (y1 < 54 || y1 > stageRect.height - 8 || y2 < 54 || y2 > stageRect.height - 8) continue;

    const dx = Math.max(48, Math.abs(x2 - x1) * 0.48);
    const d = `M ${x1.toFixed(1)} ${y1.toFixed(1)} C ${(x1 + dx).toFixed(1)} ${y1.toFixed(1)}, ${(x2 - dx).toFixed(1)} ${y2.toFixed(1)}, ${x2.toFixed(1)} ${y2.toFixed(1)}`;
    const isBusy = runningThreads.has(b.codex_thread_id);
    const isActive = activeBindingId === b.id;
    const grad = isBusy ? "url(#wire-grad-live)" : "url(#wire-grad-idle)";
    const pathId = `wp-${b.id}`;

    parts.push(`
      <path class="wire-path-glow" d="${d}" stroke="${grad}" opacity="${isActive || isBusy ? 0.32 : 0.14}"/>
      <path id="${pathId}" class="wire-path" d="${d}" stroke="${grad}" stroke-width="${isActive || isBusy ? 2.8 : 2}" opacity="${isActive || isBusy ? 1 : 0.65}"/>
      <circle r="${isBusy ? 4.2 : 3.2}" fill="${isBusy ? "#10b981" : "#38bdf8"}">
        <animateMotion dur="${isBusy ? "1.35s" : "2.8s"}" repeatCount="indefinite"><mpath href="#${pathId}"/></animateMotion>
      </circle>
    `);
  }
  group.innerHTML = parts.join("");
}

function scheduleWireDraw(): void {
  if (wireRaf) cancelAnimationFrame(wireRaf);
  wireRaf = requestAnimationFrame(() => {
    wireRaf = 0;
    drawWires();
  });
}

// ── Tab 3: Jobs & Diff Inspector ──────────────────────────────────────────
function renderJobsTab(s: LiveStatePayload): string {
  const q = jobSearch.trim().toLowerCase();
  const filtered = s.jobs.filter((j) => {
    if (jobFilter === "running" && j.status !== "running") return false;
    if (jobFilter === "completed" && j.status !== "completed") return false;
    if (jobFilter === "failed" && (j.status === "running" || j.status === "completed")) return false;
    if (!q) return true;
    return [j.job_id, j.cwd, j.model, j.prompt_preview, j.progress_note, j.thread_id]
      .filter(Boolean)
      .join(" ")
      .toLowerCase()
      .includes(q);
  });

  const activeJob =
    (selectedJobId && selectedJobDetail?.job.job_id === selectedJobId ? selectedJobDetail.job : null) ||
    filtered.find((j) => j.job_id === selectedJobId) ||
    filtered[0] ||
    null;
  if (activeJob && activeJob.job_id !== selectedJobId) {
    selectedJobId = activeJob.job_id;
    void fetchJobDetail(activeJob.job_id);
  }

  const events =
    selectedJobDetail && activeJob && selectedJobDetail.job.job_id === activeJob.job_id
      ? selectedJobDetail.events
      : (activeJob?.steps || []).map((st) => ({ ts: st.ts, ts_ms: 0, job_id: activeJob?.job_id || "", kind: st.kind, label: st.label }));

  const railHtml =
    filtered.length === 0
      ? `<div class="meta" style="padding:14px;text-align:center">暂无匹配的任务记录</div>`
      : filtered
          .map((j) => {
            const st = statusMeta(j.status);
            const dur = j.status === "running" && j.started_at_ts ? Date.now() - j.started_at_ts * 1000 : j.elapsed_ms || j.duration_ms || 0;
            return `<button class="job-card" data-job-id="${escapeHtml(j.job_id)}" aria-pressed="${activeJob?.job_id === j.job_id}">
              <div class="node-top">
                <span class="node-title">${escapeHtml(shortCwd(j.cwd || "") || j.job_id)}</span>
                <span class="pill ${st.cls}" style="font-size:10px;padding:1px 6px">${st.text}</span>
              </div>
              <div class="node-sub">${escapeHtml(j.progress_note || j.prompt_preview || "—")}</div>
              <div class="node-meta mono">
                <span>${escapeHtml(j.model || "—")}${j.reasoning_effort ? `/${escapeHtml(j.reasoning_effort)}` : ""}</span>
                <span>${formatDuration(dur)}</span>
              </div>
            </button>`;
          })
          .join("");

  let bodyHtml = `<div class="meta">选择一个任务查看步骤、摘要与代码 Diff</div>`;
  if (activeJob) {
    const res = activeJob.result || activeJob;
    const summaryText = res.text || activeJob.summary_preview || activeJob.error || activeJob.progress_note || "暂无交付摘要";
    const diffStat = res.diff_stat || activeJob.diff_stat || "";
    const changed = res.changed_files || activeJob.changed_files || [];
    const tokens = res.token_usage || activeJob.token_usage;
    const isRun = activeJob.status === "running";
    const st = statusMeta(activeJob.status);
    const dur = isRun && activeJob.started_at_ts ? Date.now() - activeJob.started_at_ts * 1000 : activeJob.elapsed_ms || activeJob.duration_ms || 0;

    let tabPanel = "";
    if (jobDetailTab === "steps") {
      tabPanel =
        events.length === 0
          ? `<div class="detail-box"><div class="meta">暂无细粒度步骤事件</div></div>`
          : `<div class="detail-box"><div class="orb-step-list">${events
              .slice(-80)
              .map(
                (ev) => `<div class="orb-step-item">
                  <span class="orb-step-icon">${stepKindIcon(ev.kind)}</span>
                  <span class="orb-step-label">${escapeHtml(ev.label)}</span>
                  <span class="mono" style="font-size:11px;color:var(--fg-subtle)">${escapeHtml(formatClockTime(ev.ts))}</span>
                </div>`,
              )
              .join("")}</div></div>`;
    } else if (jobDetailTab === "summary") {
      tabPanel = `<div class="detail-box">${renderLightMarkdown(summaryText)}</div>`;
    } else if (jobDetailTab === "diff") {
      tabPanel = `<div class="detail-box">
        ${changed.length ? `<div style="margin-bottom:10px">${renderFileChips(changed)}</div>` : ""}
        ${diffStat ? renderColorizedDiff(diffStat) : `<div class="meta">${changed.length ? `共改动 ${changed.length} 个文件` : "本次任务无文件改动"}</div>`}
      </div>`;
    } else {
      tabPanel = `<div class="detail-box">
        ${tokens ? `<div style="margin-bottom:12px">${renderTokenBreakdown(tokens)}</div>` : ""}
        <div class="health-list">
          <div class="health-row"><span class="health-key">Job ID</span><span class="health-val mono">${escapeHtml(activeJob.job_id)}</span></div>
          <div class="health-row"><span class="health-key">Codex Thread</span><span class="health-val mono">${escapeHtml(activeJob.thread_id || "—")}</span></div>
          <div class="health-row"><span class="health-key">工作目录</span><span class="health-val mono">${escapeHtml(activeJob.cwd || "—")}</span></div>
          <div class="health-row"><span class="health-key">权限模式</span><span class="health-val mono">${escapeHtml(activeJob.sandbox || "—")}</span></div>
          <div class="health-row"><span class="health-key">速度档位</span><span class="health-val mono">${escapeHtml(activeJob.service_tier || s.telemetry.defaults.service_tier || "—")}</span></div>
        </div>
      </div>`;
    }

    bodyHtml = `
      <div class="orb-hero-top">
        <div class="orb-canvas-wrap"><canvas id="job-orb"></canvas></div>
        <div class="orb-head-info">
          <div class="orb-title-row">
            <div class="orb-title-left">
              <span class="orb-title">${escapeHtml(shortCwd(activeJob.cwd || "") || activeJob.job_id)}</span>
              <span class="pill ${st.cls}">${st.text}</span>
              ${renderModelBadge(activeJob.model || "unknown")}
              ${activeJob.reasoning_effort ? renderEffortPips(activeJob.reasoning_effort) : ""}
            </div>
            <span class="mono" style="font-size:15px;font-weight:700">${formatDuration(dur)}</span>
          </div>
          <div class="orb-sub">${escapeHtml(activeJob.prompt_preview || activeJob.progress_note || "")}</div>
        </div>
      </div>
      ${
        tokens
          ? `<div style="display:flex;align-items:center;gap:10px">${renderTokenVial(tokens)}<span class="mono" style="font-size:11.5px;color:var(--fg-muted)">${formatTokens(tokens.total_tokens)} · 缓存 ${cacheHitRate(tokens)}%</span></div>`
          : ""
      }
      <div class="subtab-bar">
        <div class="subtabs">
          <button class="subtab" data-jtab="steps" aria-selected="${jobDetailTab === "steps"}">实时步骤 (${events.length})</button>
          <button class="subtab" data-jtab="summary" aria-selected="${jobDetailTab === "summary"}">交付摘要</button>
          <button class="subtab" data-jtab="diff" aria-selected="${jobDetailTab === "diff"}">文件 Diff (${changed.length})</button>
          <button class="subtab" data-jtab="meta" aria-selected="${jobDetailTab === "meta"}">Token 与元数据</button>
        </div>
        <div style="display:flex;gap:6px">
          ${isRun ? `<button class="btn btn-sm btn-danger" data-cancel-job="${escapeHtml(activeJob.job_id)}">中断任务</button>` : ""}
          <button class="btn btn-sm" data-copy-text="${escapeHtml(summaryText)}">复制摘要</button>
        </div>
      </div>
      ${tabPanel}
    `;
  }

  return `
    <div class="jobs-layout">
      <section class="section">
        <div class="section-head">
          <h2>任务流 (${filtered.length})</h2>
          <button class="btn btn-sm" id="btn-refresh-jobs">刷新</button>
        </div>
        <input id="job-search" class="topo-search" placeholder="搜索项目、模型或任务内容…" value="${escapeHtml(jobSearch)}" />
        <div class="filter-row">
          ${(["all", "running", "completed", "failed"] as const)
            .map((k) => {
              const label = k === "all" ? "全部" : k === "running" ? "运行中" : k === "completed" ? "已完成" : "异常";
              return `<button class="filter-btn" data-jfilter="${k}" aria-pressed="${jobFilter === k}">${label}</button>`;
            })
            .join("")}
        </div>
        <div class="jobs-list">${railHtml}</div>
      </section>
      <section class="section">${bodyHtml}</section>
    </div>
  `;
}

// ── Tab 4: Host, MCP Process & Live Diagnostic Logs ───────────────────────
function renderRuntimeTab(s: LiveStatePayload): string {
  const rt = runtimeFull || s.runtime;
  if (!rt) {
    return `<section class="section"><div class="meta">正在采集本机宿主与进程遥测…</div></section>`;
  }
  const mcp = rt.mcp_server;
  const cx = rt.codex_engine;
  const writers = rt.active_writers || [];
  const threads = rt.threads || s.threads || [];
  const logs = (runtimeFull?.logs || rt.logs || []).filter((l) => {
    if (logFilter === "stderr") return l.source === "codex_stderr";
    if (logFilter === "lifecycle") return l.source !== "codex_stderr";
    return true;
  });

  const cxPill =
    cx.state === "running"
      ? `<span class="pill st-ok">● 运行中</span>`
      : cx.state === "standby"
        ? `<span class="pill st-info">● 按需待命</span>`
        : `<span class="pill st-err">● 异常退出 (${cx.last_exit_code ?? "?"})</span>`;

  return `
    <section class="proc-grid">
      <div class="proc-card">
        <div class="section-head">
          <div class="section-title"><span class="role-tag master">MCP 桥接</span><h2>MCP Server 进程</h2></div>
          <span class="pill st-ok">● 存活健康</span>
        </div>
        <div class="proc-metrics">
          <div class="proc-metric"><small>宿主环境</small><strong>${escapeHtml(mcp.host_name)}</strong></div>
          <div class="proc-metric"><small>进程 PID</small><strong>${mcp.pid}</strong></div>
          <div class="proc-metric"><small>已运行</small><strong>${fmtUptime(mcp.uptime_sec)}</strong></div>
          <div class="proc-metric"><small>常驻内存 RSS</small><strong>${mcp.rss_mb != null ? `${mcp.rss_mb} MB` : "—"}</strong></div>
          <div class="proc-metric"><small>CPU 占用</small><strong>${mcp.cpu_percent != null ? `${mcp.cpu_percent}%` : "—"}</strong></div>
          <div class="proc-metric"><small>SSE 直连数</small><strong>${mcp.sse_clients}</strong></div>
        </div>
        <div class="health-list">
          <div class="health-row"><span class="health-key">启动时间</span><span class="health-val mono">${escapeHtml(mcp.started_at_iso)}</span></div>
          <div class="health-row"><span class="health-key">控制总线</span><span class="health-val mono">${escapeHtml(mcp.live_url || s.live_url)}</span></div>
          <div class="health-row"><span class="health-key">运行模式</span><span class="health-val mono">${mcp.mode === "mcp_stdio" ? "Antigravity Stdio 托管" : "独立 --live 控制台"} · Python ${escapeHtml(mcp.python_version)}</span></div>
        </div>
      </div>

      <div class="proc-card">
        <div class="section-head">
          <div class="section-title"><span class="role-tag worker">Codex 引擎</span><h2>codex app-server</h2></div>
          ${cxPill}
        </div>
        <div class="proc-metrics">
          <div class="proc-metric"><small>引擎 PID</small><strong>${cx.pid ?? "按需拉起"}</strong></div>
          <div class="proc-metric"><small>引擎运行时长</small><strong>${cx.alive ? fmtUptime(cx.uptime_sec) : "—"}</strong></div>
          <div class="proc-metric"><small>内存 RSS</small><strong>${cx.rss_mb != null ? `${cx.rss_mb} MB` : "—"}</strong></div>
          <div class="proc-metric"><small>默认模型</small><strong style="font-size:12px">${escapeHtml(cx.default_model || "—")}</strong></div>
          <div class="proc-metric"><small>思考 / 档位</small><strong style="font-size:12px">${escapeHtml(cx.default_reasoning_effort || "—")} / ${escapeHtml(cx.service_tier || "std")}</strong></div>
          <div class="proc-metric"><small>常驻会话</small><strong>${cx.thread_count}</strong></div>
        </div>
        <div class="health-list">
          <div class="health-row"><span class="health-key">官方二进制</span><span class="health-val mono">${escapeHtml(cx.codex_exe || "—")}</span></div>
          <div class="health-row"><span class="health-key">订阅认证</span><span class="health-val">${cx.auth_mode === "chatgpt_official" ? `ChatGPT 官方会话${cx.plan_type ? ` (${cx.plan_type.toUpperCase()})` : ""}` : "API Key"}</span></div>
        </div>
        <div style="display:flex;justify-content:flex-end;gap:8px">
          <button class="btn btn-sm" id="btn-rt-refresh">立即体检</button>
          <button class="btn btn-sm btn-danger" id="btn-rt-reset">重启 Codex 引擎</button>
        </div>
      </div>
    </section>

    <section class="section">
      <div class="section-head">
        <div class="section-title">${SHIELD_SVG}<h2>工作区写锁与常驻会话</h2></div>
        <span class="meta">${threads.length} 个常驻内存会话</span>
      </div>
      ${
        writers.length === 0
          ? `<div class="lock-banner"><span>● 当前无活跃工作区写锁 — 所有仓库安全空闲，随时可安全写入</span></div>`
          : writers
              .map(
                (w) => `<div class="lock-banner is-busy">
                  <span>● 写入锁占用中：<code class="mono">${escapeHtml(w.cwd)}</code> (job <code class="mono">${escapeHtml(w.owner_id)}</code> · 已运行 ${fmtUptime(w.elapsed_sec)})</span>
                  <button class="btn btn-sm btn-danger" data-cancel-job="${escapeHtml(w.owner_id)}">中断释放锁</button>
                </div>`,
              )
              .join("")
      }
      ${
        threads.length > 0
          ? `<div style="display:grid;gap:7px">
              ${threads
                .map(
                  (th) => `<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap;padding:8px 11px;border-radius:9px;background:var(--fg-surface-soft);border:1px solid var(--fg-border);font-size:12px">
                    <div><strong class="mono">${escapeHtml(th.thread_id.slice(0, 12))}…</strong> · ${escapeHtml(shortCwd(th.cwd || ""))} <span class="meta">(${escapeHtml(th.model || "—")} · ${th.turn_count || 0} 轮)</span></div>
                    <div style="display:flex;gap:6px">
                      <button class="btn btn-sm" data-copy-text="${escapeHtml(th.thread_id)}">复制 ID</button>
                      <button class="btn btn-sm" data-close-thread="${escapeHtml(th.thread_id)}">释放会话</button>
                    </div>
                  </div>`,
                )
                .join("")}
            </div>`
          : ""
      }
    </section>

    <section class="section">
      <div class="section-head">
        <div class="section-title">${ICONS.terminal}<h2>实时运行日志（stderr & 生命周期）</h2></div>
        <div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center">
          <div class="seg-pill">
            <button class="seg-btn" data-lfilter="all" aria-pressed="${logFilter === "all"}">全部</button>
            <button class="seg-btn" data-lfilter="stderr" aria-pressed="${logFilter === "stderr"}">stderr</button>
            <button class="seg-btn" data-lfilter="lifecycle" aria-pressed="${logFilter === "lifecycle"}">生命周期</button>
          </div>
          <button class="btn btn-sm" id="btn-copy-logs">复制</button>
          <button class="btn btn-sm" id="btn-clear-logs">清空</button>
        </div>
      </div>
      <div class="log-console" id="log-console">
        ${
          logs.length === 0
            ? `<div class="meta">暂无诊断日志，运行干净无报错。</div>`
            : logs
                .slice(-100)
                .map(
                  (l) => `<div class="log-line" data-level="${escapeHtml(l.level)}">
                    <span class="log-ts">${escapeHtml(formatClockTime(l.ts))}</span>
                    <span class="log-src">${escapeHtml(l.source)}</span>
                    <span class="log-msg">${escapeHtml(l.message)}</span>
                  </div>`,
                )
                .join("")
        }
      </div>
    </section>
  `;
}

// ── Main Render ───────────────────────────────────────────────────────────
function syncOrb(canvasId: string, which: "overview" | "job", targetJob: LiveJob | null): void {
  const canvas = document.getElementById(canvasId) as HTMLCanvasElement | null;
  if (!canvas) {
    if (which === "overview") {
      overviewOrb?.destroy();
      overviewOrb = null;
      overviewOrbCanvas = null;
    } else {
      jobOrb?.destroy();
      jobOrb = null;
      jobOrbCanvas = null;
    }
    return;
  }
  if (which === "overview") {
    if (overviewOrbCanvas !== canvas) {
      overviewOrb?.destroy();
      overviewOrb = new ParticleOrb(canvas, 42, 26);
      overviewOrbCanvas = canvas;
    }
    const isRun = targetJob?.status === "running";
    overviewOrb?.setState(resolveOrbPhase(Boolean(isRun), targetJob?.status, targetJob?.steps as CallStep[] | undefined));
  } else {
    if (jobOrbCanvas !== canvas) {
      jobOrb?.destroy();
      jobOrb = new ParticleOrb(canvas, 42, 26);
      jobOrbCanvas = canvas;
    }
    const isRun = targetJob?.status === "running";
    jobOrb?.setState(resolveOrbPhase(Boolean(isRun), targetJob?.status, targetJob?.steps as CallStep[] | undefined));
  }
}

function render(): void {
  const root = document.getElementById("app");
  if (!root) return;
  const s = state;
  if (!s) {
    root.innerHTML = `<div class="g-shell"><div class="section"><div class="meta">正在连接 Gravdex 本地控制总线 (127.0.0.1:18923)…</div></div></div>`;
    return;
  }

  const runningCount = s.jobs.filter((j) => j.status === "running").length;
  const wireCount = (s.bindings || []).filter((b) => b.enabled).length;
  const hostName = s.runtime?.mcp_server.host_name || "Antigravity";
  const sseText =
    sseStatus === "ok"
      ? `${hostName} · 实时直连`
      : sseStatus === "reconnecting"
        ? "重连中…"
        : "连接中…";
  const isLight = document.documentElement.dataset.theme === "light";

  // Preserve active input focus across live SSE updates
  const activeEl = document.activeElement as HTMLInputElement | null;
  const focusId = activeEl?.id || "";
  const focusPos = activeEl && "selectionStart" in activeEl ? activeEl.selectionStart : null;
  const focusVal = activeEl && "value" in activeEl ? activeEl.value : null;

  root.innerHTML = `
    <div class="g-shell">
      <header class="g-topbar">
        <div class="g-topbar-row">
          <div class="g-brand">
            ${GRAVDEX_MARK_SVG}
            <h1>Gravdex</h1>
            <span class="pill st-ok">${SHIELD_SVG} 官方本地协议</span>
            ${runningCount > 0 ? `<span class="pill st-warn">● ${runningCount} 运行中</span>` : ""}
            <span class="sse-pill" data-live="${sseStatus}">● ${escapeHtml(sseText)}</span>
          </div>
          <div class="g-actions">
            <button class="btn btn-sm" id="btn-quota">刷新额度</button>
            <button class="btn btn-sm" id="btn-reset">重载 Codex</button>
            <button class="btn btn-sm" id="btn-theme">${isLight ? "暗色" : "亮色"}</button>
          </div>
        </div>
        <nav class="g-tabs-bar" aria-label="主导航">
          <div class="g-tabs" role="tablist">
            <button class="g-tab" role="tab" data-tab="overview" aria-selected="${activeTab === "overview"}">概览</button>
            <button class="g-tab" role="tab" data-tab="topology" aria-selected="${activeTab === "topology"}">
              连线协作 ${wireCount > 0 ? `<span class="tab-badge">${wireCount}</span>` : ""}
            </button>
            <button class="g-tab" role="tab" data-tab="jobs" aria-selected="${activeTab === "jobs"}">
              任务与历史 ${runningCount > 0 ? `<span class="tab-badge">${runningCount}</span>` : ""}
            </button>
            <button class="g-tab" role="tab" data-tab="runtime" aria-selected="${activeTab === "runtime"}">
              宿主与进程 <span class="tab-dot" data-state="${s.runtime?.codex_engine.state === "exited" ? "err" : "ok"}"></span>
            </button>
          </div>
          <span class="tab-hint mono">v${escapeHtml(s.version)} · PID ${s.pid}</span>
        </nav>
      </header>

      <main class="g-pane" ${activeTab !== "overview" ? "hidden" : ""}>${activeTab === "overview" ? renderOverviewTab(s) : ""}</main>
      <main class="g-pane" ${activeTab !== "topology" ? "hidden" : ""}>${activeTab === "topology" ? renderTopologyTab(s) : ""}</main>
      <main class="g-pane" ${activeTab !== "jobs" ? "hidden" : ""}>${activeTab === "jobs" ? renderJobsTab(s) : ""}</main>
      <main class="g-pane" ${activeTab !== "runtime" ? "hidden" : ""}>${activeTab === "runtime" ? renderRuntimeTab(s) : ""}</main>
    </div>
  `;

  // Restore typing focus seamlessly
  if (focusId) {
    const el = document.getElementById(focusId) as HTMLInputElement | null;
    if (el && typeof el.focus === "function") {
      if (focusVal !== null && el.value !== focusVal) el.value = focusVal;
      el.focus();
      if (focusPos !== null && typeof el.setSelectionRange === "function") {
        el.setSelectionRange(focusPos, focusPos);
      }
    }
  }

  bindEvents(s);

  if (activeTab === "overview") {
    const heroJob = s.jobs.find((j) => j.status === "running") || s.jobs[0] || null;
    syncOrb("overview-orb", "overview", heroJob);
  } else if (activeTab === "jobs") {
    const activeJob =
      (selectedJobId && selectedJobDetail?.job.job_id === selectedJobId ? selectedJobDetail.job : null) ||
      s.jobs.find((j) => j.job_id === selectedJobId) ||
      s.jobs[0] ||
      null;
    syncOrb("job-orb", "job", activeJob);
  } else if (activeTab === "topology") {
    scheduleWireDraw();
    document.getElementById("agy-list")?.addEventListener("scroll", scheduleWireDraw, { passive: true });
    document.getElementById("codex-list")?.addEventListener("scroll", scheduleWireDraw, { passive: true });
  }
}

function bindEvents(s: LiveStatePayload): void {
  document.getElementById("btn-theme")?.addEventListener("click", toggleTheme);

  const doRefreshQuota = async () => {
    try {
      await apiPost("/api/quota/refresh");
      showToast("官方配额已刷新");
    } catch (err) {
      showToast(`刷新失败：${String(err)}`);
    }
  };
  document.getElementById("btn-quota")?.addEventListener("click", doRefreshQuota);
  document.getElementById("btn-ov-quota")?.addEventListener("click", doRefreshQuota);

  const doResetCodex = async () => {
    try {
      await apiPost("/api/threads/reset");
      showToast("Codex 引擎已热重载");
      if (activeTab === "runtime") void fetchRuntime();
    } catch (err) {
      showToast(`重载失败：${String(err)}`);
    }
  };
  document.getElementById("btn-reset")?.addEventListener("click", doResetCodex);
  document.getElementById("btn-rt-reset")?.addEventListener("click", doResetCodex);

  document.querySelectorAll<HTMLElement>("[data-tab]").forEach((el) => {
    el.addEventListener("click", () => switchTab(el.dataset.tab as MainTab));
  });
  document.querySelectorAll<HTMLElement>("[data-goto]").forEach((el) => {
    el.addEventListener("click", () => switchTab(el.dataset.goto as MainTab));
  });

  document.querySelectorAll<HTMLElement>("[data-chart-mode]").forEach((el) => {
    el.addEventListener("click", () => {
      chartMode = el.dataset.chartMode === "tokens" ? "tokens" : "calls";
      render();
    });
  });

  document.querySelectorAll<HTMLElement>("[data-open-job]").forEach((el) => {
    el.addEventListener("click", () => {
      selectedJobId = el.dataset.openJob || null;
      jobDetailTab = "summary";
      if (selectedJobId) void fetchJobDetail(selectedJobId);
      switchTab("jobs");
    });
  });

  document.querySelectorAll<HTMLElement>("[data-cancel-job]").forEach((el) => {
    el.addEventListener("click", async () => {
      const jid = el.dataset.cancelJob;
      if (!jid) return;
      try {
        await apiPost(`/api/jobs/${encodeURIComponent(jid)}/cancel`);
        showToast("已发送中断信号");
      } catch (err) {
        showToast(`中断失败：${String(err)}`);
      }
    });
  });

  document.querySelectorAll<HTMLElement>("[data-copy-text]").forEach((el) => {
    el.addEventListener("click", () => void copyWithFeedback(el.dataset.copyText || "", "已复制"));
  });

  // ── Topology Tab Events ──
  document.getElementById("btn-refresh-topo")?.addEventListener("click", () => void fetchTopology(true));
  document.getElementById("btn-cancel-pair")?.addEventListener("click", () => {
    pairingAgyId = null;
    render();
  });
  document.getElementById("agy-search")?.addEventListener("input", (ev) => {
    agySearch = (ev.target as HTMLInputElement).value;
    render();
  });
  document.getElementById("codex-search")?.addEventListener("input", (ev) => {
    codexSearch = (ev.target as HTMLInputElement).value;
    render();
  });

  document.querySelectorAll<HTMLElement>("[data-toggle-agy]").forEach((el) => {
    el.addEventListener("click", async (ev) => {
      ev.stopPropagation();
      const cid = el.dataset.toggleAgy;
      const nextDis = el.dataset.nextDisabled === "true";
      if (!cid) return;
      try {
        await apiPost("/api/bindings/toggle-agy", { agy_conversation_id: cid, disabled: nextDis });
        showToast(nextDis ? "已暂停此会话的 Codex 协作" : "已重新开启 Codex 协作");
        void fetchTopology(false);
      } catch (err) {
        showToast(`操作失败：${String(err)}`);
      }
    });
  });

  document.querySelectorAll<HTMLElement>("[data-agy-node]").forEach((el) => {
    el.addEventListener("click", () => {
      const cid = el.dataset.agyNode || null;
      if (!cid) return;
      if (pairingAgyId === cid) {
        pairingAgyId = null;
      } else {
        pairingAgyId = cid;
        const wire = topology?.bindings.find((b) => b.agy_conversation_id === cid);
        if (wire) activeBindingId = wire.id;
      }
      render();
    });
  });

  document.querySelectorAll<HTMLElement>("[data-codex-node]").forEach((el) => {
    el.addEventListener("click", async () => {
      const tid = el.dataset.codexNode;
      if (!tid || !topology) return;
      if (!pairingAgyId) {
        const wire = topology.bindings.find((b) => b.codex_thread_id === tid);
        if (wire) {
          activeBindingId = wire.id;
          render();
        } else {
          showToast("请先点选左侧一个 Antigravity 会话，再点此处即可连线");
        }
        return;
      }
      const agy = topology.agy_sessions.find((a) => a.id === pairingAgyId);
      const cx = topology.codex_threads.find((c) => c.id === tid);
      if (!agy || !cx) return;
      try {
        const res = await apiPost("/api/bindings", {
          agy_conversation_id: agy.id,
          agy_title: agy.title,
          codex_thread_id: cx.id,
          codex_title: cx.name,
          cwd: agy.workspace_path || cx.cwd,
          model: cx.model || s.telemetry.defaults.default_model || null,
          reasoning_effort: cx.reasoning_effort || s.telemetry.defaults.default_reasoning_effort || null,
          enabled: true,
        });
        pairingAgyId = null;
        activeBindingId = res.binding?.id || null;
        showToast(`已连线：${agy.title} ⇄ ${cx.name}`);
        await fetchTopology(false);
      } catch (err) {
        showToast(`连线失败：${String(err)}`);
      }
    });
  });

  document.querySelectorAll<HTMLElement>("[data-select-wire]").forEach((el) => {
    el.addEventListener("click", () => {
      activeBindingId = el.dataset.selectWire || null;
      pairingAgyId = null;
      render();
    });
  });

  document.querySelectorAll<HTMLElement>("[data-del-wire]").forEach((el) => {
    el.addEventListener("click", async (ev) => {
      ev.stopPropagation();
      const bid = el.dataset.delWire;
      if (!bid) return;
      try {
        await apiPost(`/api/bindings/${encodeURIComponent(bid)}/delete`);
        if (activeBindingId === bid) activeBindingId = null;
        showToast("连线已断开");
        await fetchTopology(false);
      } catch (err) {
        showToast(`断开失败：${String(err)}`);
      }
    });
  });

  document.getElementById("btn-toggle-new-codex")?.addEventListener("click", () => {
    showCreateCodex = !showCreateCodex;
    render();
  });
  document.getElementById("btn-cancel-new-codex")?.addEventListener("click", () => {
    showCreateCodex = false;
    render();
  });
  document.getElementById("btn-submit-new-codex")?.addEventListener("click", async () => {
    const nameEl = document.getElementById("new-codex-name") as HTMLInputElement | null;
    const cwdEl = document.getElementById("new-codex-cwd") as HTMLInputElement | null;
    try {
      const res = await apiPost("/api/codex/threads/create", {
        name: nameEl?.value.trim() || "",
        cwd: cwdEl?.value.trim() || "",
      });
      showCreateCodex = false;
      showToast(`已创建 Codex 会话「${res.thread?.name || "新会话"}」`);
      await fetchTopology(true);
    } catch (err) {
      showToast(`创建失败：${String(err)}`);
    }
  });

  document.querySelectorAll<HTMLElement>("[data-comp-sandbox]").forEach((el) => {
    el.addEventListener("click", () => {
      composerSandbox = el.dataset.compSandbox === "workspace-write" ? "workspace-write" : "read-only";
      render();
    });
  });

  document.getElementById("bridge-form")?.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const input = document.getElementById("bridge-input") as HTMLInputElement | null;
    const prompt = input?.value.trim() || "";
    const bid = activeBindingId || topology?.bindings[0]?.id;
    if (!prompt || !bid) return;
    if (input) input.value = "";
    try {
      await apiPost(`/api/bindings/${encodeURIComponent(bid)}/send`, { prompt, sandbox: composerSandbox });
      showToast("已发送到已连线的 Codex 会话");
    } catch (err) {
      showToast(`发送失败：${String(err)}`);
    }
  });

  // ── Jobs Tab Events ──
  document.getElementById("btn-refresh-jobs")?.addEventListener("click", () => void fetchState());
  document.getElementById("job-search")?.addEventListener("input", (ev) => {
    jobSearch = (ev.target as HTMLInputElement).value;
    render();
  });
  document.querySelectorAll<HTMLElement>("[data-jfilter]").forEach((el) => {
    el.addEventListener("click", () => {
      jobFilter = (el.dataset.jfilter as typeof jobFilter) || "all";
      render();
    });
  });
  document.querySelectorAll<HTMLElement>("[data-job-id]").forEach((el) => {
    el.addEventListener("click", () => {
      const jid = el.dataset.jobId;
      if (!jid) return;
      selectedJobId = jid;
      void fetchJobDetail(jid);
      render();
    });
  });
  document.querySelectorAll<HTMLElement>("[data-jtab]").forEach((el) => {
    el.addEventListener("click", () => {
      jobDetailTab = (el.dataset.jtab as typeof jobDetailTab) || "steps";
      render();
    });
  });

  // ── Runtime Tab Events ──
  document.getElementById("btn-rt-refresh")?.addEventListener("click", () => void fetchRuntime());
  document.querySelectorAll<HTMLElement>("[data-close-thread]").forEach((el) => {
    el.addEventListener("click", async () => {
      const tid = el.dataset.closeThread;
      if (!tid) return;
      try {
        await apiPost("/api/threads/close", { thread_id: tid });
        showToast("已释放常驻会话");
        void fetchRuntime();
      } catch (err) {
        showToast(`释放失败：${String(err)}`);
      }
    });
  });
  document.querySelectorAll<HTMLElement>("[data-lfilter]").forEach((el) => {
    el.addEventListener("click", () => {
      logFilter = (el.dataset.lfilter as typeof logFilter) || "all";
      render();
    });
  });
  document.getElementById("btn-copy-logs")?.addEventListener("click", () => {
    const lines = (runtimeFull?.logs || s.runtime?.logs || [])
      .map((l) => `[${l.ts}] [${l.source}] ${l.message}`)
      .join("\n");
    void copyWithFeedback(lines || "(无日志)", "已复制运行日志");
  });
  document.getElementById("btn-clear-logs")?.addEventListener("click", async () => {
    try {
      await apiPost("/api/logs/clear");
      void fetchRuntime();
      showToast("诊断日志已清空");
    } catch (err) {
      showToast(`清空失败：${String(err)}`);
    }
  });
}

function boot(): void {
  const style = document.createElement("style");
  style.textContent = GRAVDEX_CSS;
  document.head.appendChild(style);
  document.title = "Gravdex · Antigravity × Codex Control Plane";

  initTheme();
  render();
  void fetchState();
  void fetchTopology(false);
  connectSSE();

  window.addEventListener("resize", scheduleWireDraw, { passive: true });
  window.addEventListener("keydown", (ev) => {
    if (ev.metaKey || ev.ctrlKey) {
      if (ev.key === "1") { ev.preventDefault(); switchTab("overview"); }
      else if (ev.key === "2") { ev.preventDefault(); switchTab("topology"); }
      else if (ev.key === "3") { ev.preventDefault(); switchTab("jobs"); }
      else if (ev.key === "4") { ev.preventDefault(); switchTab("runtime"); }
    }
  });

  // Live 1s elapsed-time ticker while any job is running
  window.setInterval(() => {
    if (state?.jobs.some((j) => j.status === "running")) {
      render();
    }
  }, 1000);
}

boot();
