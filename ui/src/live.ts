import { ICONS, stepKindIcon } from "./icons.js";
import { renderLightMarkdown } from "./markdown.js";
import { ParticleOrb, resolveOrbPhase } from "./particle-orb.js";
import {
  cacheHitRate,
  CODEX_MARK_SVG,
  copyWithFeedback,
  escapeHtml,
  formatClockTime,
  formatDuration,
  formatTokens,
  FROSTED_BASE_CSS,
  renderColorizedDiff,
  renderEffortPips,
  renderModelBadge,
  renderTokenBreakdown,
  renderTokenVial,
  shortCwd,
  showToast,
  type CallStep,
  type CodexCallPayload,
  type QuotaWindow,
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
  sandbox?: string;
  cwd?: string;
  turn_count?: number;
}

interface LiveStatePayload {
  app: string;
  version: string;
  pid: number;
  live_url: string;
  server_time_ms: number;
  telemetry: TelemetrySnapshot;
  jobs: LiveJob[];
  threads: ThreadItem[];
}

const LIVE_CSS = `
${FROSTED_BASE_CSS}
:root {
  --live-bg: #070b12;
  --live-card: rgba(16, 22, 33, 0.86);
  --live-card-2: rgba(22, 31, 46, 0.92);
  --live-inset: rgba(9, 13, 21, 0.88);
  --live-border: rgba(148, 173, 198, 0.14);
  --live-border-strong: rgba(148, 173, 198, 0.28);
  --live-glow: rgba(45, 212, 191, 0.16);
}
[data-theme="light"] {
  --live-bg: #f3f6fb;
  --live-card: rgba(255, 255, 255, 0.92);
  --live-card-2: rgba(246, 249, 253, 0.96);
  --live-inset: rgba(240, 244, 250, 0.9);
  --live-border: rgba(15, 23, 42, 0.1);
  --live-border-strong: rgba(15, 23, 42, 0.2);
  --live-glow: rgba(13, 148, 136, 0.12);
}
* { box-sizing: border-box; }
html, body {
  margin: 0; padding: 0; min-height: 100vh;
  background: radial-gradient(1200px 600px at 15% -10%, var(--live-glow), transparent 60%), var(--live-bg);
  color: var(--fg-text);
  font-variant-numeric: tabular-nums;
}
.live-shell {
  max-width: 1440px; margin: 0 auto; padding: 16px 20px 28px;
  display: grid; gap: 14px;
}
.live-topbar {
  display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap;
  padding: 12px 16px; border-radius: 14px;
  background: var(--live-card); border: 1px solid var(--live-border);
  backdrop-filter: blur(18px);
}
.live-brand { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
.live-brand h1 { margin: 0; font-size: 15px; font-weight: 700; letter-spacing: -0.015em; }
.live-brand small { color: var(--fg-muted); font-size: 11.5px; }
.sse-pill {
  display: inline-flex; align-items: center; gap: 6px; padding: 3px 9px; border-radius: 999px;
  font-size: 11px; font-weight: 600; border: 1px solid var(--live-border);
  background: var(--live-inset); color: var(--fg-muted); white-space: nowrap; flex-shrink: 0;
}
.sse-pill[data-live="ok"] { color: var(--fg-ok); border-color: color-mix(in srgb, var(--fg-ok) 35%, transparent); }
.sse-pill[data-live="reconnecting"] { color: var(--fg-warn); border-color: color-mix(in srgb, var(--fg-warn) 35%, transparent); }
.quota-strip { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
.quota-chip {
  display: inline-flex; align-items: center; gap: 7px; padding: 4px 10px; border-radius: 999px;
  background: var(--live-inset); border: 1px solid var(--live-border); font-size: 11.5px;
}
.quota-bar { width: 44px; height: 5px; border-radius: 99px; background: var(--fg-surface-2); overflow: hidden; }
.quota-bar > i { display: block; height: 100%; border-radius: 99px; background: var(--fg-ok); }
.quota-bar > i[data-low="warn"] { background: var(--fg-warn); }
.quota-bar > i[data-low="danger"] { background: var(--fg-err); }

.live-kpis { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 10px; }
.live-kpi {
  padding: 12px 14px; border-radius: 12px; background: var(--live-card);
  border: 1px solid var(--live-border); display: grid; gap: 4px;
}
.live-kpi small { font-size: 11.5px; color: var(--fg-muted); }
.live-kpi strong { font-size: 20px; font-weight: 700; letter-spacing: -0.02em; }
.live-kpi span { font-size: 11px; color: var(--fg-subtle); }

.live-main { display: grid; grid-template-columns: 340px minmax(0, 1fr); gap: 14px; align-items: start; }
.live-panel {
  border-radius: 14px; background: var(--live-card); border: 1px solid var(--live-border);
  padding: 14px; display: grid; gap: 12px; min-width: 0;
}
.live-panel-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; }
.live-panel-head h2 { margin: 0; font-size: 13.5px; font-weight: 650; }
.live-search {
  width: 100%; padding: 7px 10px; border-radius: 8px;
  border: 1px solid var(--live-border); background: var(--live-inset); color: var(--fg-text);
  font-size: 12.5px; outline: none;
}
.live-search:focus { border-color: var(--fg-info); }
.filter-row { display: flex; gap: 5px; flex-wrap: wrap; }
.filter-btn {
  padding: 4px 9px; border-radius: 7px; border: 1px solid var(--live-border);
  background: var(--live-inset); color: var(--fg-muted); font-size: 11.5px; font-weight: 600; cursor: pointer;
}
.filter-btn[aria-pressed="true"] {
  background: color-mix(in srgb, var(--fg-info) 16%, transparent);
  border-color: color-mix(in srgb, var(--fg-info) 45%, transparent);
  color: var(--fg-text);
}
.jobs-list { display: grid; gap: 8px; max-height: calc(100vh - 330px); overflow-y: auto; padding-right: 2px; }
.job-card {
  width: 100%; text-align: left; padding: 10px 11px; border-radius: 10px;
  border: 1px solid var(--live-border); background: var(--live-inset); color: var(--fg-text);
  display: grid; gap: 5px; cursor: pointer; transition: border-color 140ms ease, background 140ms ease;
}
.job-card:hover { border-color: var(--live-border-strong); background: var(--live-card-2); }
.job-card[aria-pressed="true"] {
  border-color: var(--fg-info);
  box-shadow: inset 2px 0 0 var(--fg-info);
  background: var(--live-card-2);
}
.job-card[data-running="true"] {
  border-color: color-mix(in srgb, var(--fg-ok) 45%, transparent);
}
.job-card-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
.job-card-title { font-size: 12.5px; font-weight: 650; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.job-card-note { font-size: 11.5px; color: var(--fg-muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.job-card-meta { display: flex; align-items: center; justify-content: space-between; gap: 6px; font-size: 11px; color: var(--fg-subtle); }

.stage-hero {
  display: flex; align-items: center; justify-content: space-between; gap: 14px; flex-wrap: wrap;
  padding: 14px 16px; border-radius: 12px; background: var(--live-inset); border: 1px solid var(--live-border);
}
.stage-hero-left { display: flex; align-items: center; gap: 14px; min-width: 0; flex: 1; }
.stage-orb { width: 52px; height: 52px; flex: none; display: grid; place-items: center; }
.stage-title-block { display: grid; gap: 5px; min-width: 0; }
.stage-title-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.stage-title { font-size: 16px; font-weight: 700; }
.stage-sub { font-size: 12px; color: var(--fg-muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.stage-clock { font-size: 22px; font-weight: 700; letter-spacing: -0.02em; }

.stage-tabs { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; }
.event-stream {
  display: grid; gap: 6px; max-height: 420px; overflow-y: auto; padding: 10px;
  border-radius: 10px; background: var(--live-inset); border: 1px solid var(--live-border);
}
.event-row {
  display: grid; grid-template-columns: 18px minmax(0, 1fr) auto; align-items: center; gap: 8px;
  padding: 7px 9px; border-radius: 8px; font-size: 12.5px; color: var(--fg-muted);
  border: 1px solid transparent;
}
.event-row.is-latest {
  background: var(--live-card-2); color: var(--fg-text);
  border-color: color-mix(in srgb, var(--fg-info) 30%, transparent);
  font-weight: 560;
}
.event-label { overflow-wrap: anywhere; }
.event-time { font-size: 11px; color: var(--fg-subtle); }
.summary-box {
  padding: 14px 16px; border-radius: 10px; background: var(--live-inset);
  border: 1px solid var(--live-border); font-size: 13px; line-height: 1.65;
  max-height: 460px; overflow-y: auto;
}
.threads-bar {
  display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
  padding-top: 8px; border-top: 1px solid var(--live-border); font-size: 11.5px; color: var(--fg-muted);
}
.thread-chip {
  display: inline-flex; align-items: center; gap: 6px; padding: 3px 9px; border-radius: 999px;
  background: var(--live-inset); border: 1px solid var(--live-border); cursor: pointer;
  color: var(--fg-text); font-size: 11px;
}
.empty-stage {
  padding: 46px 20px; text-align: center; display: grid; justify-items: center; gap: 10px;
  color: var(--fg-muted);
}
.pill-tier {
  background: color-mix(in srgb, var(--fg-accent) 16%, transparent);
  color: var(--fg-accent);
  border: 1px solid color-mix(in srgb, var(--fg-accent) 30%, transparent);
}
@media (max-width: 980px) {
  .live-main { grid-template-columns: 1fr; }
  .live-kpis { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .jobs-list { max-height: 260px; }
}
`;

const styleEl = document.createElement("style");
styleEl.textContent = LIVE_CSS;
document.head.append(styleEl);

const root = document.getElementById("app") as HTMLDivElement;

let stateData: LiveStatePayload | null = null;
let selectedJobId = "";
let selectedEvents: LiveEvent[] = [];
let activeFilter: "all" | "running" | "completed" | "failed" = "all";
let searchQuery = "";
let stageTab: "stream" | "summary" | "diff" | "meta" = "stream";
let sseStatus: "connecting" | "ok" | "reconnecting" = "connecting";
let darkMode = window.localStorage.getItem("codex-live-theme") !== "light";
let stageOrb: ParticleOrb | null = null;
let lastStageSig = "";

function applyTheme(): void {
  document.documentElement.dataset.theme = darkMode ? "dark" : "light";
}

function statusPillHtml(status: string): string {
  const s = (status || "").toLowerCase();
  if (s === "running") {
    return `<span class="pill pill-run"><span class="dot dot-pulse"></span>运行中</span>`;
  }
  if (s === "completed") {
    return `<span class="pill pill-ok"><span class="dot"></span>已完成</span>`;
  }
  if (s === "cancelled") {
    return `<span class="pill pill-err"><span class="dot"></span>已取消</span>`;
  }
  return `<span class="pill pill-err"><span class="dot"></span>${escapeHtml(s || "失败")}</span>`;
}

function quotaChipHtml(label: string, win: QuotaWindow | null | undefined): string {
  if (!win) return "";
  const rem = Math.max(0, Math.min(100, win.remaining_percent));
  const low = rem <= 15 ? "danger" : rem <= 35 ? "warn" : "ok";
  return `<span class="quota-chip">
    <span>${escapeHtml(label)}</span>
    <span class="quota-bar"><i style="width:${rem}%" data-low="${low}"></i></span>
    <strong class="mono">${rem}%</strong>
  </span>`;
}

function liveElapsedMs(job: LiveJob): number {
  if (job.status === "running" && typeof job.started_at_ts === "number") {
    return Math.max(0, Math.round((Date.now() / 1000 - job.started_at_ts) * 1000));
  }
  return job.result?.duration_ms ?? job.duration_ms ?? job.elapsed_ms ?? 0;
}

function filteredJobs(): LiveJob[] {
  const list = stateData?.jobs || [];
  const q = searchQuery.trim().toLowerCase();
  return list.filter((job) => {
    const s = (job.status || "").toLowerCase();
    if (activeFilter === "running" && s !== "running") return false;
    if (activeFilter === "completed" && s !== "completed") return false;
    if (activeFilter === "failed" && !["failed", "cancelled", "interrupted", "orphaned"].includes(s)) return false;
    if (!q) return true;
    return [job.job_id, job.cwd, job.model, job.prompt_preview, job.progress_note, job.thread_id]
      .some((field) => String(field || "").toLowerCase().includes(q));
  });
}

function pickDefaultJob(): void {
  const jobs = stateData?.jobs || [];
  if (!jobs.length) {
    selectedJobId = "";
    return;
  }
  const existing = jobs.find((j) => j.job_id === selectedJobId);
  if (existing) return;
  const running = jobs.find((j) => j.status === "running");
  selectedJobId = (running || jobs[0]).job_id;
}

async function fetchJobDetail(jobId: string): Promise<void> {
  if (!jobId) {
    selectedEvents = [];
    return;
  }
  try {
    const res = await fetch(`/api/jobs/${encodeURIComponent(jobId)}`, { cache: "no-store" });
    if (!res.ok) return;
    const data = (await res.json()) as { job: LiveJob; events: LiveEvent[] };
    if (jobId === selectedJobId) {
      selectedEvents = data.events || [];
      if (stateData && data.job) {
        const idx = stateData.jobs.findIndex((j) => j.job_id === jobId);
        if (idx >= 0) stateData.jobs[idx] = data.job;
      }
      renderStage(true);
    }
  } catch {
    // ignore transient fetch errors
  }
}

async function postMutation(path: string, successMsg: string): Promise<void> {
  try {
    const res = await fetch(path, {
      method: "POST",
      headers: { "X-Codex-Live": "1", "Content-Type": "application/json" },
      body: "{}",
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      showToast(data.error || `请求失败 (${res.status})`);
      return;
    }
    showToast(successMsg);
    await refreshState();
  } catch (err) {
    showToast(err instanceof Error ? err.message : "操作失败");
  }
}

async function refreshState(): Promise<void> {
  try {
    const res = await fetch("/api/state", { cache: "no-store" });
    if (!res.ok) return;
    stateData = (await res.json()) as LiveStatePayload;
    pickDefaultJob();
    renderAll();
    if (selectedJobId) void fetchJobDetail(selectedJobId);
  } catch {
    // ignore
  }
}

function renderTopAndList(): void {
  if (!stateData) return;
  const tel = stateData.telemetry;
  const defaults = tel?.defaults || {};
  const quota = tel?.quota;
  const runningCount = stateData.jobs.filter((j) => j.status === "running").length;

  const sseEl = document.getElementById("sse-pill");
  if (sseEl) {
    sseEl.setAttribute("data-live", sseStatus);
    sseEl.innerHTML = `<span class="dot ${sseStatus === "ok" ? "dot-pulse" : ""}"></span>${
      sseStatus === "ok" ? "SSE 实时直连" : sseStatus === "reconnecting" ? "重连中…" : "连接中…"
    }`;
  }

  const defaultsEl = document.getElementById("top-defaults");
  if (defaultsEl) {
    defaultsEl.innerHTML = [
      renderModelBadge(defaults.default_model || "codex"),
      renderEffortPips(defaults.default_reasoning_effort || undefined),
      defaults.service_tier ? `<span class="pill pill-tier">${escapeHtml(defaults.service_tier)}</span>` : "",
      quota?.available ? quotaChipHtml("5h", quota.primary) : "",
      quota?.available ? quotaChipHtml("周配额", quota.secondary) : "",
    ]
      .filter(Boolean)
      .join("");
  }

  const kpisEl = document.getElementById("live-kpis");
  if (kpisEl) {
    const stats = tel?.stats;
    kpisEl.innerHTML = `
      <div class="live-kpi">
        <small>活跃任务</small>
        <strong class="mono" style="color:${runningCount ? "var(--fg-ok)" : "var(--fg-text)"}">${runningCount}</strong>
        <span>共 ${stateData.jobs.length} 条持久化任务</span>
      </div>
      <div class="live-kpi">
        <small>今日 / 累计调用</small>
        <strong class="mono">${stats?.today_calls ?? 0} / ${stats?.total_calls ?? 0}</strong>
        <span>成功 ${stats?.success_count ?? 0} · 失败 ${stats?.failed_count ?? 0}</span>
      </div>
      <div class="live-kpi">
        <small>累计 Token 消耗</small>
        <strong class="mono">${formatTokens(stats?.total_tokens ?? 0)}</strong>
        <span>缓存命中率 ${(stats?.cache_hit_rate ?? 0).toFixed(1)}%</span>
      </div>
      <div class="live-kpi">
        <small>平均耗时 / P95</small>
        <strong class="mono">${formatDuration(stats?.avg_duration_ms ?? 0)}</strong>
        <span>P95 ${formatDuration(stats?.p95_duration_ms ?? 0)}</span>
      </div>`;
  }

  const listEl = document.getElementById("jobs-list");
  if (listEl) {
    const jobs = filteredJobs();
    if (!jobs.length) {
      listEl.innerHTML = `<div class="empty-stage" style="padding:24px 8px;">暂无匹配的 Codex 任务</div>`;
    } else {
      listEl.innerHTML = jobs
        .map((job) => {
          const isRun = job.status === "running";
          const filesCount = job.changed_files?.length ?? job.result?.changed_files?.length ?? 0;
          return `<button type="button" class="job-card" data-job-id="${escapeHtml(job.job_id)}"
            data-running="${isRun}" aria-pressed="${job.job_id === selectedJobId}">
            <div class="job-card-top">
              <span class="job-card-title">${escapeHtml(shortCwd(job.cwd || "") || job.job_id)}</span>
              ${statusPillHtml(job.status)}
            </div>
            <div class="job-card-note">${escapeHtml(job.progress_note || job.prompt_preview || "—")}</div>
            <div class="job-card-meta mono">
              <span>${escapeHtml(job.model || "codex")}${job.reasoning_effort ? `/${escapeHtml(job.reasoning_effort)}` : ""}</span>
              <span>${filesCount ? `${filesCount} 文件 · ` : ""}<em data-job-clock="${escapeHtml(job.job_id)}" style="font-style:normal;">${formatDuration(liveElapsedMs(job))}</em></span>
            </div>
          </button>`;
        })
        .join("");
    }
  }

  const threadsEl = document.getElementById("threads-bar");
  if (threadsEl) {
    const threads = stateData.threads || [];
    threadsEl.innerHTML = `<span>活跃会话 (${threads.length}):</span>` + (
      threads.length
        ? threads
            .map(
              (th) => `<button type="button" class="thread-chip mono" data-copy-thread="${escapeHtml(th.thread_id)}">
                ${ICONS.copy}
                <span>${escapeHtml(th.thread_id.slice(0, 12))}…</span>
                <small>${escapeHtml(th.model || "")} · ${th.turn_count ?? 0} 轮</small>
              </button>`,
            )
            .join("")
        : `<span>无常驻会话（派发任务后自动挂载）</span>`
    );
  }
}

function renderStage(force = false): void {
  const stageEl = document.getElementById("live-stage");
  if (!stageEl) return;
  const job = stateData?.jobs.find((j) => j.job_id === selectedJobId) || null;
  if (!job) {
    if (!force && lastStageSig === "empty") return;
    lastStageSig = "empty";
    stageOrb?.destroy();
    stageOrb = null;
    stageEl.innerHTML = `<div class="empty-stage">
      <div class="stage-orb"><canvas id="stage-orb-canvas" aria-hidden="true"></canvas></div>
      <strong style="font-size:15px;color:var(--fg-text);">Codex 实时指挥台已就绪</strong>
      <span>在 Antigravity 中派发任意 Codex 任务，此处将通过 SSE 毫秒级直播每条命令、文件改动、推理阶段与最终 Diff。</span>
    </div>`;
    const c = document.getElementById("stage-orb-canvas") as HTMLCanvasElement | null;
    if (c) {
      stageOrb = new ParticleOrb(c, 48, 30);
      stageOrb.setState("idle");
    }
    return;
  }

  const merged: CodexCallPayload = { ...job, ...(job.result || {}) };
  const isRun = job.status === "running";
  const events: CallStep[] = selectedEvents.length
    ? selectedEvents.map((e) => ({ ts: e.ts, kind: e.kind, label: e.label }))
    : (job.steps || []);
  const sig = JSON.stringify([
    job.job_id,
    job.status,
    job.progress_note,
    job.error,
    stageTab,
    events.length,
    events[events.length - 1]?.label || "",
    merged.changed_files?.length || 0,
    merged.token_usage?.total_tokens || 0,
  ]);
  if (!force && sig === lastStageSig) return;
  lastStageSig = sig;

  stageOrb?.destroy();
  stageOrb = null;

  const phase = resolveOrbPhase(isRun, job.status, events);
  const outputText = merged.text || merged.summary_preview || merged.error || "";
  const files = merged.changed_files || [];
  const usage = merged.token_usage;

  let tabBody = "";
  if (stageTab === "stream") {
    tabBody = events.length
      ? `<div class="event-stream" id="event-stream">${events
          .map((ev, idx) => {
            const latest = idx === events.length - 1;
            return `<div class="event-row ${latest && isRun ? "is-latest" : ""}">
              <span>${latest && isRun ? stepKindIcon(ev.kind) : ICONS.check}</span>
              <span class="event-label">${escapeHtml(ev.label)}</span>
              <span class="event-time mono">${escapeHtml(formatClockTime(ev.ts))}</span>
            </div>`;
          })
          .join("")}</div>`
      : `<div class="event-stream"><div class="event-row"><span>${ICONS.clock}</span><span>等待 Codex 事件流…</span><span></span></div></div>`;
  } else if (stageTab === "summary") {
    tabBody = `<div class="summary-box">${
      outputText ? renderLightMarkdown(outputText) : `<span class="muted">任务完成后将在此展示完整交付摘要。</span>`
    }</div>`;
  } else if (stageTab === "diff") {
    tabBody = `<div class="summary-box">${
      merged.diff_stat?.trim()
        ? renderColorizedDiff(merged.diff_stat)
        : `<span class="muted">${files.length ? `共变更 ${files.length} 个文件（无 diff_stat）` : "暂无文件变更"}</span>`
    }</div>`;
  } else {
    tabBody = `<div class="summary-box">
      <div style="display:grid;gap:8px;">
        <div class="mono" style="font-size:12px;">Job ID: ${escapeHtml(job.job_id)}</div>
        <div class="mono" style="font-size:12px;">Thread ID: ${escapeHtml(merged.thread_id || "—")}</div>
        <div class="mono" style="font-size:12px;">CWD: ${escapeHtml(merged.cwd || "—")}</div>
        <div class="mono" style="font-size:12px;">Wait CLI: ${escapeHtml(job.wait_command || "—")}</div>
        ${usage ? `<div style="margin-top:6px;">${renderTokenVial(usage)}${renderTokenBreakdown(usage)}</div>` : ""}
      </div>
    </div>`;
  }

  stageEl.innerHTML = `
    <div class="stage-hero ${isRun ? "fg-live-glow" : ""}">
      <div class="stage-hero-left">
        <div class="stage-orb"><canvas id="stage-orb-canvas" aria-hidden="true"></canvas></div>
        <div class="stage-title-block">
          <div class="stage-title-row">
            <span class="stage-title">${escapeHtml(shortCwd(merged.cwd || "") || job.job_id)}</span>
            ${statusPillHtml(job.status)}
            ${renderModelBadge(merged.model || job.model)}
            ${renderEffortPips(merged.reasoning_effort || job.reasoning_effort)}
            ${job.service_tier ? `<span class="pill pill-tier">${escapeHtml(job.service_tier)}</span>` : ""}
            ${merged.sandbox ? `<span class="pill pill-mono">${escapeHtml(merged.sandbox)}</span>` : ""}
          </div>
          <div class="stage-sub" title="${escapeHtml(job.progress_note || "")}">${escapeHtml(job.progress_note || job.prompt_preview || "")}</div>
        </div>
      </div>
      <div style="display:grid;justify-items:end;gap:6px;">
        <div class="stage-clock mono" id="stage-clock">${formatDuration(liveElapsedMs(job))}</div>
        <div class="controls">
          ${merged.thread_id ? `<button type="button" class="btn btn-subtle" data-copy-thread="${escapeHtml(merged.thread_id)}">复制 Thread</button>` : ""}
          ${isRun ? `<button type="button" class="btn btn-danger" id="stage-cancel-btn">中断取消</button>` : ""}
        </div>
      </div>
    </div>
    ${
      usage
        ? `<div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap;">
            <div style="flex:1 1 160px;">${renderTokenVial(usage)}</div>
            <span class="mono" style="font-size:12px;font-weight:650;">${formatTokens(usage.total_tokens)} tok</span>
            <span class="pill">缓存命中 ${cacheHitRate(usage).toFixed(0)}%</span>
          </div>`
        : ""
    }
    ${job.error ? `<div class="sb-err" style="padding:10px 12px;border-radius:9px;background:color-mix(in srgb,var(--fg-err) 12%,transparent);color:var(--fg-err);font-size:12.5px;">${escapeHtml(job.error)}</div>` : ""}
    <div class="stage-tabs">
      <div class="segmented" role="tablist">
        ${([
          ["stream", `实时步骤 (${events.length})`],
          ["summary", "交付摘要"],
          ["diff", `文件 Diff (${files.length})`],
          ["meta", "元数据与 Token"],
        ] as const)
          .map(
            ([k, label]) =>
              `<button type="button" class="seg-btn" data-stage-tab="${k}" aria-selected="${stageTab === k}">${escapeHtml(label)}</button>`,
          )
          .join("")}
      </div>
      ${outputText ? `<button type="button" class="btn btn-subtle" id="copy-stage-summary">复制摘要</button>` : ""}
    </div>
    ${tabBody}`;

  const canvas = document.getElementById("stage-orb-canvas") as HTMLCanvasElement | null;
  if (canvas) {
    try {
      stageOrb = new ParticleOrb(canvas, 48, 30);
      stageOrb.setState(phase);
    } catch {
      stageOrb = null;
    }
  }
  const streamBox = document.getElementById("event-stream");
  if (streamBox && isRun) {
    streamBox.scrollTop = streamBox.scrollHeight;
  }
}

function renderAll(): void {
  renderTopAndList();
  renderStage();
}

function mountShell(): void {
  applyTheme();
  root.innerHTML = `
    <div class="live-shell">
      <header class="live-topbar">
        <div class="live-brand">
          <span class="brand-mark" style="display:inline-flex;align-items:center;gap:7px;">${CODEX_MARK_SVG}</span>
          <div>
            <h1>Codex Live Command Center <small class="mono">v3.0</small></h1>
            <small>零轮询实时执行监控 · 本地 127.0.0.1 独占</small>
          </div>
          <span class="sse-pill" id="sse-pill" data-live="connecting">连接中…</span>
        </div>
        <div class="quota-strip" id="top-defaults"></div>
        <div class="controls">
          <button type="button" class="btn btn-subtle" id="btn-quota">刷新配额</button>
          <button type="button" class="btn btn-subtle" id="btn-reset-threads">重载 Codex</button>
          <button type="button" class="btn btn-subtle" id="btn-theme">${darkMode ? "亮色" : "暗色"}</button>
        </div>
      </header>
      <section class="live-kpis" id="live-kpis"></section>
      <section class="live-main">
        <aside class="live-panel">
          <div class="live-panel-head">
            <h2>任务流</h2>
            <button type="button" class="btn btn-subtle" id="btn-refresh">刷新</button>
          </div>
          <input class="live-search" id="jobs-search" placeholder="搜索项目、模型、Job ID 或内容…" value="${escapeHtml(searchQuery)}" />
          <div class="filter-row">
            ${([
              ["all", "全部"],
              ["running", "运行中"],
              ["completed", "已完成"],
              ["failed", "异常/取消"],
            ] as const)
              .map(
                ([k, label]) =>
                  `<button type="button" class="filter-btn" data-filter="${k}" aria-pressed="${activeFilter === k}">${label}</button>`,
              )
              .join("")}
          </div>
          <div class="jobs-list" id="jobs-list"></div>
        </aside>
        <main class="live-panel">
          <div id="live-stage"></div>
          <div class="threads-bar" id="threads-bar"></div>
        </main>
      </section>
    </div>`;
}

function connectSSE(): void {
  const es = new EventSource("/api/stream");
  es.onopen = () => {
    sseStatus = "ok";
    renderTopAndList();
  };
  es.onerror = () => {
    sseStatus = "reconnecting";
    renderTopAndList();
  };
  es.addEventListener("snapshot", (ev) => {
    try {
      stateData = JSON.parse((ev as MessageEvent).data) as LiveStatePayload;
      sseStatus = "ok";
      pickDefaultJob();
      renderAll();
      if (selectedJobId) void fetchJobDetail(selectedJobId);
    } catch {
      // ignore
    }
  });
  es.addEventListener("job_update", (ev) => {
    try {
      const updated = JSON.parse((ev as MessageEvent).data) as LiveJob;
      if (!stateData) return;
      const idx = stateData.jobs.findIndex((j) => j.job_id === updated.job_id);
      if (idx >= 0) stateData.jobs[idx] = updated;
      else stateData.jobs.unshift(updated);
      if (updated.status === "running" && (!selectedJobId || stateData.jobs.every((j) => j.job_id !== selectedJobId || j.status !== "running"))) {
        selectedJobId = updated.job_id;
        selectedEvents = [];
      }
      renderAll();
    } catch {
      // ignore
    }
  });
  es.addEventListener("job_event", (ev) => {
    try {
      const item = JSON.parse((ev as MessageEvent).data) as LiveEvent;
      if (item.job_id === selectedJobId) {
        selectedEvents = [...selectedEvents.slice(-249), item];
        renderStage();
      }
    } catch {
      // ignore
    }
  });
}

root.addEventListener("click", (event) => {
  const btn = (event.target as HTMLElement).closest("button");
  if (!btn) return;
  if (btn.id === "btn-refresh") {
    void refreshState();
    return;
  }
  if (btn.id === "btn-quota") {
    void postMutation("/api/quota/refresh", "已刷新 5h 与周订阅配额");
    return;
  }
  if (btn.id === "btn-reset-threads") {
    void postMutation("/api/threads/reset", "已重载本地 Codex app-server");
    return;
  }
  if (btn.id === "btn-theme") {
    darkMode = !darkMode;
    window.localStorage.setItem("codex-live-theme", darkMode ? "dark" : "light");
    applyTheme();
    btn.textContent = darkMode ? "亮色" : "暗色";
    stageOrb?.redraw();
    return;
  }
  if (btn.dataset.filter) {
    activeFilter = btn.dataset.filter as typeof activeFilter;
    root.querySelectorAll<HTMLButtonElement>("[data-filter]").forEach((el) => {
      el.setAttribute("aria-pressed", String(el.dataset.filter === activeFilter));
    });
    renderTopAndList();
    return;
  }
  if (btn.dataset.jobId) {
    selectedJobId = btn.dataset.jobId;
    selectedEvents = [];
    renderAll();
    void fetchJobDetail(selectedJobId);
    return;
  }
  if (btn.dataset.stageTab) {
    stageTab = btn.dataset.stageTab as typeof stageTab;
    renderStage(true);
    return;
  }
  if (btn.dataset.copyThread) {
    void copyWithFeedback(btn.dataset.copyThread, "Thread ID");
    return;
  }
  if (btn.id === "stage-cancel-btn" && selectedJobId) {
    btn.setAttribute("disabled", "true");
    void postMutation(`/api/jobs/${encodeURIComponent(selectedJobId)}/cancel`, "已发送中断取消指令");
    return;
  }
  if (btn.id === "copy-stage-summary") {
    const job = stateData?.jobs.find((j) => j.job_id === selectedJobId);
    const txt = job?.result?.text || job?.text || job?.error || "";
    if (txt) void copyWithFeedback(txt, "摘要");
  }
});

root.addEventListener("input", (event) => {
  const input = event.target as HTMLInputElement;
  if (input.id === "jobs-search") {
    searchQuery = input.value;
    renderTopAndList();
  }
});

window.setInterval(() => {
  if (!stateData || document.hidden) return;
  for (const job of stateData.jobs) {
    if (job.status !== "running") continue;
    const text = formatDuration(liveElapsedMs(job));
    const cardClock = document.querySelector(`[data-job-clock="${CSS.escape(job.job_id)}"]`);
    if (cardClock) cardClock.textContent = text;
    if (job.job_id === selectedJobId) {
      const stageClock = document.getElementById("stage-clock");
      if (stageClock) stageClock.textContent = text;
    }
  }
}, 250);

mountShell();
connectSSE();
void refreshState();
