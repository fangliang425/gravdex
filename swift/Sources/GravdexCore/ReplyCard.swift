/// A static MCP App. Each instance only receives the result of its own tool call.
/// Never embed conversation data in the page or load content by a caller-provided ID.
enum ReplyCard {
    static let tools: Set<String> = ["codex_ask", "codex_run_task", "codex_wait_task", "codex_task_status"]
    static let uri = "ui://gravdex/codex-reply.html"
    static let mime = "text/html;profile=mcp-app"
    static let html = #"""
    <!doctype html>
    <html lang="zh"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
    <title>Gravdex</title>
    <style>
    :root{color-scheme:light dark;font:14px/1.65 -apple-system,BlinkMacSystemFont,system-ui,sans-serif}
    *{box-sizing:border-box}body{margin:0;color:var(--color-text-primary,CanvasText)}
    article{border-radius:16px;padding:14px 17px;background:color-mix(in srgb,currentColor 3%,transparent);border:1px solid color-mix(in srgb,currentColor 12%,transparent)}
    article+article{margin-top:10px}
    article[data-state=sent]{background:color-mix(in srgb,#8070e9 7%,transparent);border-color:color-mix(in srgb,#8070e9 28%,transparent)}
    article[data-state=sent] svg{background:#6455b6}
    header{display:flex;align-items:center;gap:8px;line-height:24px}
    svg{background:#23675d;color:white;border-radius:8px;padding:4px;width:24px;height:24px}
    small{font-size:12px;opacity:.7}b{font-weight:600}
    output{display:block;white-space:pre-wrap;overflow-wrap:anywhere;margin-top:10px;max-height:666px;overflow:auto;user-select:text}
    body.paired article[data-state=sent] output{max-height:178px}
    body.paired article:not([data-state=sent]) output{max-height:440px}
    output:empty{display:none}article[data-state=error] svg{background:#ae4436}
    </style></head><body>
    <article hidden aria-label="Codex"><header>
    <svg aria-hidden="true" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="m3 4 4 4-4 4m5 0h5"/></svg>
    <b>Codex</b><small></small></header><output dir="auto" aria-live="polite"></output></article>
    <script>
    const article = document.querySelector("article"), state = document.querySelector("small"), body = document.querySelector("output");
    const zh = navigator.language.startsWith("zh");
    const words = zh ? {sent:"发给 Codex",waiting:"正在回复…",reply:"原文",failed:"未完成",empty:"未返回正文",cancelled:"已取消"}
                     : {sent:"Sent to Codex",waiting:"Replying…",reply:"Original reply",failed:"Failed",empty:"No reply text",cancelled:"Cancelled"};
    let ready = false, finished = false;
    function post(method, params, id) {
      window.parent.postMessage({jsonrpc:"2.0",method,params,...(id === undefined ? {} : {id})},"*");
    }
    function resize() {
      post("ui/notifications/size-changed",{height:Math.max(1,Math.ceil(document.body.getBoundingClientRect().height))});
    }
    function question(card, prompt) {
      card.dataset.state = "sent";
      card.setAttribute("aria-label","Antigravity");
      card.querySelector("b").textContent = "Antigravity";
      card.querySelector("path").setAttribute("d","M2 7 14 2 9 14 7 9 2 7Zm5 2 7-7");
      card.querySelector("small").textContent = words.sent;
      card.querySelector("output").textContent = prompt;
    }
    function display(result) {
      if (finished) return;
      finished = true;
      article.hidden = false;
      const data = result.structuredContent || {};
      const failed = result.isError || ["failed","interrupted","orphaned"].includes(data.status);
      const cancelled = data.status === "cancelled";
      if (!failed && !cancelled && typeof data.sent_prompt === "string") {
        question(article, data.sent_prompt);
        resize();
        if (data.receipt_view) post("tools/call",{name:"gravdex_receipt_view",arguments:{view:data.receipt_view}},2);
        return;
      }
      if (typeof data.reply_to_prompt === "string") {
        const sent = article.cloneNode(true);
        document.body.classList.add("paired");
        question(sent, data.reply_to_prompt);
        article.before(sent);
      }
      const waiting = data.status === "running";
      const text = (result.content || []).filter(x => x.type === "text").map(x => x.text).join("\n");
      const reply = failed ? data.error || text : waiting ? data.progress_note : data.text ?? data.result?.text ?? data.summary_text ?? text;
      article.dataset.state = failed ? "error" : "reply";
      state.textContent = failed ? words.failed : cancelled ? words.cancelled : waiting ? words.waiting : reply ? words.reply : words.empty;
      body.textContent = typeof reply === "string" ? reply : "";
      resize();
    }
    addEventListener("message", e => {
      if (e.source !== window.parent || e.data?.jsonrpc !== "2.0") return;
      const m = e.data;
      if (!ready && m.id === 1 && m.result) {
        ready = true;
        if (["light","dark"].includes(m.result.hostContext?.theme)) document.documentElement.style.colorScheme = m.result.hostContext.theme;
        post("ui/notifications/initialized",{});
        new ResizeObserver(resize).observe(document.body);
      } else if (ready && m.id === 2 && article.dataset.state === "sent" && m.result?.structuredContent?.retired === true) {
        article.hidden = true;
        resize();
      } else if (ready && m.method === "ui/notifications/tool-result") display(m.params);
      else if (ready && m.method === "ui/notifications/tool-cancelled") display({structuredContent:{status:"cancelled"}});
      else if (m.method === "ui/resource-teardown") window.parent.postMessage({jsonrpc:"2.0",id:m.id,result:{}},"*");
    });
    post("ui/initialize",{protocolVersion:"2026-01-26",appInfo:{name:"Gravdex",version:"\#(GravdexMeta.version)"},appCapabilities:{}},1);
    </script></body></html>
    """#
}
