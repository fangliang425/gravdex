import { App } from "@modelcontextprotocol/ext-apps";
import { onLangChange, t, toggleLang } from "./i18n.js";
import { ICONS, stepKindIcon } from "./icons.js";
import { renderLightMarkdown } from "./markdown.js";
import { ParticleOrb, resolveOrbPhase } from "./particle-orb.js";
import {
  applyThemeFromContext,
  bindThemeLifecycle,
  cacheHitRate,
  CODEX_MARK_SVG,
  copyWithFeedback,
  escapeHtml,
  extractStructuredPayload,
  formatClockTime,
  formatDuration,
  formatTokens,
  FROSTED_BASE_CSS,
  openFileInAuxPane,
  renderColorizedDiff,
  renderEffortPips,
  renderFileChips,
  renderLangButton,
  renderModelBadge,
  renderTokenBreakdown,
  renderTokenVial,
  shortCwd,
  showToast,
  type CodexCallPayload,
} from "./shared.js";

const CARD_CSS = `
${FROSTED_BASE_CSS}
body { background: transparent; padding: 2px; }
.card-shell { overflow: hidden; }
.card-body { display: grid; gap: 10px; padding: 12px 14px; }
.card-top { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 6px 12px; }
.brand-mark { display: inline-flex; align-items: center; gap: 6px; font-weight: 700; letter-spacing: .04em; font-size: 12.5px; }
.card-right { font-size: 11.5px; color: var(--fg-muted); }
.live-hero { display: flex; align-items: center; gap: 10px; }
.live-orb-wrap { width: 32px; height: 32px; flex: none; display: grid; place-items: center; }
.live-hero-text { flex: 1; min-width: 0; display: grid; gap: 2px; }
.live-note { font-size: 12.5px; font-weight: 560; color: var(--fg-text); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.prompt-line { color: var(--fg-muted); font-size: 11.5px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.live-steps { display: grid; gap: 3px; }
.live-step-row {
  display: flex; align-items: center; gap: 7px; padding: 4px 8px; border-radius: 7px;
  font-size: 11.5px; color: var(--fg-muted);
}
.live-step-row.is-active { background: var(--fg-surface-2); color: var(--fg-text); font-weight: 550; }
.live-step-icon { width: 14px; height: 14px; flex: none; display: grid; place-items: center; }
.live-step-label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.live-actions { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; }
.vial-row { display: flex; align-items: center; flex-wrap: wrap; gap: 6px 10px; }
.vial-row .vial-track { flex: 1 1 90px; }
.vial-total { font-size: 11.5px; font-weight: 600; color: var(--fg-text); }
.card-details { border-top: 1px solid var(--fg-border); padding-top: 8px; }
.card-details > summary { cursor: pointer; font-weight: 600; font-size: 12px; color: var(--fg-muted); user-select: none; }
.detail-head { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 6px; margin: 8px 0; }
.card-meta { margin: 0 0 8px; display: grid; grid-template-columns: max-content minmax(0, 1fr); gap: 5px 12px; font-size: 12px; }
.card-meta dt { color: var(--fg-subtle); }
.card-meta dd { margin: 0; overflow-wrap: anywhere; }
.err-box {
  padding: 8px 10px; border-radius: var(--fg-radius-sm);
  color: var(--fg-err);
  background: color-mix(in srgb, var(--fg-err) 10%, transparent);
  border: 1px solid color-mix(in srgb, var(--fg-err) 22%, transparent);
  font-size: 12px; overflow-wrap: anywhere;
}
.pill-tier {
  background: color-mix(in srgb, var(--fg-accent) 14%, transparent);
  color: var(--fg-accent);
  border: 1px solid color-mix(in srgb, var(--fg-accent) 28%, transparent);
}
`;

const root = document.getElementById("app") as HTMLDivElement;
const style = document.createElement("style");
style.textContent = CARD_CSS;
document.head.append(style);

interface CallInput {
  model?: string;
  reasoning_effort?: string;
  sandbox?: string;
  cwd?: string;
  prompt?: string;
}

type CardState =
  | { kind: "idle" }
  | { kind: "loading"; args: CallInput }
  | { kind: "payload"; data: CodexCallPayload; isError: boolean; fallbackText: string }
  | { kind: "cancelled"; reason?: string };

let state: CardState = { kind: "idle" };
let lastInputArgs: CallInput = {};
let resultCwd = "";
let resultThreadId = "";
let activeJobId = "";
let liveUrl = "";
let lastOutputText = "";
let activeTabIndex = 0;
let detailsOpen = false;
let activeTimer: number | undefined;
let livePollTimer: number | undefined;
let livePollInFlight = false;
let elapsedOrigin = 0;
let orb: ParticleOrb | null = null;

function stopTimers(): void {
  window.clearInterval(activeTimer);
  activeTimer = undefined;
}

function stopLivePoll(): void {
  window.clearInterval(livePollTimer);
  livePollTimer = undefined;
  livePollInFlight = false;
}

function statusLabel(status: "RUNNING" | "COMPLETED" | "FAILED" | "CANCELLED"): string {
  if (status === "RUNNING") return t("cardRunning");
  if (status === "COMPLETED") return t("cardCompleted");
  if (status === "FAILED") return t("cardFailed");
  return t("cardCancelled");
}

function startTimer(elapsed = 0): void {
  stopTimers();
  const clock = document.getElementById("live-elapsed");
  if (!clock) return;
  elapsedOrigin = performance.now() - elapsed;
  activeTimer = window.setInterval(() => {
    const el = document.getElementById("live-elapsed");
    if (el) el.textContent = formatDuration(performance.now() - elapsedOrigin);
  }, 200);
}

function renderCard(
  data: CodexCallPayload,
  status: "RUNNING" | "COMPLETED" | "FAILED" | "CANCELLED",
  body: string,
  elapsedHtml: string,
): void {
  orb?.destroy();
  orb = null;
  const isRunning = status === "RUNNING";
  const statusClass = isRunning ? "pill-run" : status === "COMPLETED" ? "pill-ok" : "pill-err";
  const cwd = data.cwd || lastInputArgs.cwd || "";
  const tierHtml = data.service_tier
    ? `<span class="pill pill-tier">${escapeHtml(String(data.service_tier))}</span>`
    : "";
  root.innerHTML = `
    <div class="fg-shell card-shell ${isRunning ? "fg-live-glow" : ""}">
      <div class="card-body">
        <div class="card-top">
          <div class="controls">
            <span class="brand-mark">${CODEX_MARK_SVG} CODEX</span>
            <span class="pill ${statusClass}"><span class="dot ${isRunning ? "dot-pulse" : ""}"></span>${escapeHtml(statusLabel(status))}</span>
            ${renderModelBadge(data.model || lastInputArgs.model)}
            ${renderEffortPips(data.reasoning_effort || lastInputArgs.reasoning_effort)}
            ${tierHtml}
            ${data.sandbox ? `<span class="pill pill-mono">${escapeHtml(data.sandbox)}</span>` : ""}
          </div>
          <div class="controls card-right mono tabular">
            ${cwd ? `<span title="${escapeHtml(cwd)}">${escapeHtml(shortCwd(cwd))}</span>` : ""}
            <span>${elapsedHtml}</span>
            ${renderLangButton()}
          </div>
        </div>
        ${body}
      </div>
    </div>`;

  const canvas = document.getElementById("card-orb") as HTMLCanvasElement | null;
  if (canvas) {
    try {
      orb = new ParticleOrb(canvas, 30, 22);
      const phase = resolveOrbPhase(isRunning, data.status || status.toLowerCase(), data.steps || []);
      orb.setState(phase);
    } catch {
      orb = null;
    }
  }
}

function renderDetails(data: CodexCallPayload, output: string): string {
  const count = data.changed_files?.length ?? 0;
  const tabLabels = [t("tabSummary"), t("tabDiff"), t("tabMeta")];
  return `
    <details class="card-details" id="card-details" ${detailsOpen ? "open" : ""}>
      <summary>${escapeHtml(t("details"))}${count ? ` · ${escapeHtml(t("filesChanged", { n: count }))}` : ""}</summary>
      <div class="detail-head">
        <div class="segmented" role="tablist" aria-label="${escapeHtml(t("details"))}">
          ${tabLabels
            .map(
              (label, i) => `<button type="button" class="seg-btn" role="tab"
            id="tab-${i}" data-tab-idx="${i}" aria-controls="detail-${i}" aria-selected="${i === activeTabIndex}" tabindex="${i === activeTabIndex ? 0 : -1}">${escapeHtml(label)}</button>`,
            )
            .join("")}
        </div>
        ${output ? `<button type="button" class="btn btn-subtle" id="copy-summary">${escapeHtml(t("copySummary"))}</button>` : ""}
      </div>
      <div id="detail-0" role="tabpanel" aria-labelledby="tab-0" tabindex="0" ${activeTabIndex !== 0 ? "hidden" : ""}>
        ${output ? renderLightMarkdown(output) : `<span class="muted">${escapeHtml(t("noOutput"))}</span>`}
      </div>
      <div id="detail-1" role="tabpanel" aria-labelledby="tab-1" tabindex="0" ${activeTabIndex !== 1 ? "hidden" : ""}>
        ${
          data.diff_stat?.trim()
            ? renderColorizedDiff(data.diff_stat)
            : `<span class="muted">${escapeHtml(count ? t("noDiff") : t("noFileChanges"))}</span>`
        }
      </div>
      <div id="detail-2" role="tabpanel" aria-labelledby="tab-2" tabindex="0" ${activeTabIndex !== 2 ? "hidden" : ""}>
        <dl class="card-meta">
          <dt>${escapeHtml(t("metaProtocol"))}</dt><dd class="mono">${escapeHtml(t("metaProtocolVal"))}</dd>
          <dt>${escapeHtml(t("metaThread"))}</dt><dd class="controls"><span class="mono">${escapeHtml(resultThreadId || "—")}</span>
            ${resultThreadId ? `<button type="button" class="btn" id="copy-thread">${escapeHtml(t("copyThread"))}</button>` : ""}</dd>
          <dt>${escapeHtml(t("metaCwd"))}</dt><dd class="mono">${escapeHtml(resultCwd || "—")}</dd>
          <dt>${escapeHtml(t("metaTurn"))}</dt><dd class="mono">${escapeHtml(data.turn_id || "—")}</dd>
          ${data.job_id ? `<dt>Job ID</dt><dd class="mono">${escapeHtml(data.job_id)}</dd>` : ""}
        </dl>
        <div class="tokens">${renderTokenBreakdown(data.token_usage)}</div>
      </div>
    </details>`;
}

function renderLoading(args: CallInput): void {
  stopLivePoll();
  state = { kind: "loading", args };
  lastInputArgs = args;
  const prompt = escapeHtml(args.prompt);
  renderCard(
    args,
    "RUNNING",
    `<div class="live-hero">
      <div class="live-orb-wrap"><canvas id="card-orb" aria-hidden="true"></canvas></div>
      <div class="live-hero-text">
        <div class="live-note">${escapeHtml(t("orbConnecting"))}</div>
        ${prompt ? `<div class="prompt-line" title="${prompt}">${prompt}</div>` : ""}
      </div>
    </div>`,
    '<span id="live-elapsed">0ms</span>',
  );
  startTimer(0);
}

function startLivePoll(jobId: string): void {
  stopLivePoll();
  if (!jobId) return;
  livePollTimer = window.setInterval(async () => {
    if (document.hidden || livePollInFlight || !activeJobId) return;
    livePollInFlight = true;
    try {
      const res = await app.callServerTool({ name: "codex_task_status", arguments: { job_id: activeJobId } });
      const next = extractStructuredPayload<CodexCallPayload>(res);
      if (next) {
        renderPayload(next, Boolean(res.isError), "");
      }
    } catch {
      // Transient polling errors are ignored; next tick retries.
    } finally {
      livePollInFlight = false;
    }
  }, 1500);
}

function renderPayload(rawData: CodexCallPayload, isError: boolean, fallbackText: string): void {
  state = { kind: "payload", data: rawData, isError, fallbackText };
  stopTimers();
  const data: CodexCallPayload = { ...rawData, ...(rawData.result || {}) };
  const rawStatus = (data.status || "").toLowerCase();
  const status: "RUNNING" | "COMPLETED" | "FAILED" | "CANCELLED" =
    rawStatus === "cancelled"
      ? "CANCELLED"
      : isError || rawStatus === "failed" || rawStatus === "interrupted" || rawStatus === "orphaned"
        ? "FAILED"
        : rawStatus === "running"
          ? "RUNNING"
          : "COMPLETED";

  resultCwd = data.cwd || lastInputArgs.cwd || "";
  resultThreadId = data.thread_id || "";
  activeJobId = status === "RUNNING" ? (data.job_id || rawData.job_id || "") : "";
  liveUrl = data.live_url || rawData.live_url || liveUrl;

  const output = data.text || data.summary_preview || data.error || fallbackText || "";
  lastOutputText = output;
  const elapsedMs = data.duration_ms ?? data.elapsed_ms ?? 0;
  const elapsed = formatDuration(elapsedMs);
  const usage = data.token_usage;
  const steps = data.steps || [];

  let liveBody = "";
  if (status === "RUNNING") {
    const shown = steps.slice(-5);
    const stepsHtml = shown.length
      ? `<div class="live-steps">${shown
          .map((s, idx) => {
            const isActive = idx === shown.length - 1;
            return `<div class="live-step-row ${isActive ? "is-active" : ""}">
              <span class="live-step-icon">${isActive ? stepKindIcon(s.kind) : ICONS.check}</span>
              <span class="live-step-label" title="${escapeHtml(s.label)}">${escapeHtml(s.label)}</span>
              <span class="mono subtle" style="font-size:10.5px;">${escapeHtml(formatClockTime(s.ts))}</span>
            </div>`;
          })
          .join("")}</div>`
      : "";
    const actionsHtml = `<div class="live-actions">
      <span class="mono subtle" style="font-size:11px;">${data.job_id ? `Job ${escapeHtml(data.job_id)} · Auto-updating` : "Live"}</span>
      <div class="controls">
        ${liveUrl ? `<button type="button" class="btn btn-subtle" id="open-live-app">Live Console ↗</button>` : ""}
        ${activeJobId ? `<button type="button" class="btn btn-danger" id="cancel-job">${escapeHtml(t("cancel"))}</button>` : ""}
      </div>
    </div>`;
    liveBody = `
      <div class="live-hero">
        <div class="live-orb-wrap"><canvas id="card-orb" aria-hidden="true"></canvas></div>
        <div class="live-hero-text">
          <div class="live-note" title="${escapeHtml(data.progress_note || "")}">${escapeHtml(data.progress_note || "Running…")}</div>
          ${data.prompt_preview ? `<div class="prompt-line" title="${escapeHtml(data.prompt_preview)}">${escapeHtml(data.prompt_preview)}</div>` : ""}
        </div>
      </div>
      ${stepsHtml}
      ${actionsHtml}`;
  } else {
    stopLivePoll();
  }

  const body =
    status === "RUNNING"
      ? liveBody
      : `
    ${
      usage
        ? `<div class="vial-row">
      ${renderTokenVial(usage)}
      <span class="mono tabular vial-total">${formatTokens(usage.total_tokens)}</span>
      <span class="pill">${escapeHtml(t("cacheHitShort", { rate: cacheHitRate(usage).toFixed(0) }))}</span>
    </div>`
        : ""
    }
    ${renderFileChips(data.changed_files)}
    ${data.error ? `<div class="err-box">${escapeHtml(data.error)}</div>` : ""}
    ${renderDetails(data, output)}`;

  renderCard(data, status, body, status === "RUNNING" ? `<span id="live-elapsed">${elapsed}</span>` : elapsed);
  if (status === "RUNNING") {
    startTimer(elapsedMs);
    if (activeJobId && !livePollTimer) {
      startLivePoll(activeJobId);
    }
  }
}

function renderResult(result: Parameters<NonNullable<App["ontoolresult"]>>[0]): void {
  const payload = extractStructuredPayload<CodexCallPayload>(result) || {};
  const firstText = result.content?.find((block) => block.type === "text");
  renderPayload(payload, Boolean(result.isError), firstText?.text || "");
}

function rerenderState(): void {
  if (state.kind === "loading") {
    const elapsed = performance.now() - elapsedOrigin;
    renderLoading(state.args);
    startTimer(elapsed);
  } else if (state.kind === "payload") {
    renderPayload(state.data, state.isError, state.fallbackText);
  } else if (state.kind === "cancelled") {
    renderCard({}, "CANCELLED", state.reason ? `<div class="err-box">${escapeHtml(state.reason)}</div>` : "", "");
  }
}

const app = new App({ name: "Codex Live Task Card", version: "3.0.0" }, {});

root.addEventListener("toggle", (event) => {
  const target = event.target as HTMLDetailsElement;
  if (target.id === "card-details") detailsOpen = target.open;
}, true);

root.addEventListener("click", async (event) => {
  const button = (event.target as HTMLElement).closest("button");
  if (!button) return;
  if (button.hasAttribute("data-toggle-lang")) {
    toggleLang();
    return;
  }
  if (button.dataset.file) {
    void openFileInAuxPane(app, resultCwd, button.dataset.file);
    return;
  }
  if (button.id === "copy-thread") {
    void copyWithFeedback(resultThreadId, "Thread ID");
    return;
  }
  if (button.id === "copy-summary") {
    void copyWithFeedback(lastOutputText, t("tabSummary"));
    return;
  }
  if (button.id === "open-live-app") {
    try {
      await app.callServerTool({ name: "codex_open_live_app", arguments: { open_browser: true } });
      showToast("Codex Live Command Center opened");
    } catch {
      if (liveUrl) void copyWithFeedback(liveUrl, "Live URL");
    }
    return;
  }
  if (button.id === "cancel-job" && activeJobId) {
    button.disabled = true;
    button.textContent = t("cancelling");
    try {
      const res = await app.callServerTool({ name: "codex_cancel_task", arguments: { job_id: activeJobId } });
      const next = extractStructuredPayload<CodexCallPayload>(res);
      if (next) renderPayload(next, false, "");
      showToast(t("cancelledToast"));
    } catch {
      button.disabled = false;
      button.textContent = t("cancel");
    }
    return;
  }
  if (button.getAttribute("role") === "tab") {
    activeTabIndex = Number(button.dataset.tabIdx || 0);
    root.querySelectorAll<HTMLButtonElement>('[role="tab"]').forEach((tab, idx) => {
      const selected = idx === activeTabIndex;
      tab.setAttribute("aria-selected", String(selected));
      tab.tabIndex = selected ? 0 : -1;
      const panel = document.getElementById(`detail-${idx}`);
      if (panel) panel.hidden = !selected;
    });
  }
});

onLangChange(() => rerenderState());

app.ontoolinput = ({ arguments: args }) => renderLoading(args || {});
app.ontoolresult = renderResult;
app.ontoolcancelled = ({ reason }) => {
  stopLivePoll();
  stopTimers();
  state = { kind: "cancelled", reason };
  renderCard({}, "CANCELLED", reason ? `<div class="err-box">${escapeHtml(reason)}</div>` : "", "");
};
bindThemeLifecycle(app);

await app.connect();
applyThemeFromContext(app.getHostContext());
