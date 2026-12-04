// Gravdex v4.0 — Pure SwiftUI ViewModel, 4-Tab Frosted Graphite Main Window & Menu Bar Popover

import AppKit
import SwiftUI
import UserNotifications

// MARK: - Reactive MainActor ViewModel

@MainActor
final class GravdexViewModel: ObservableObject {
    @Published var activeTab: MainTab = .overview
    @Published var appearanceMode: String = UserDefaults.standard.string(forKey: GravdexMeta.themePrefKey) ?? "dark"
    @Published var stats = TelemetryStats()
    @Published var jobs: [JobRecord] = []
    @Published var quota: QuotaPayload? = nil
    @Published var runtime = RuntimeSnapshot()
    @Published var agySessions: [AgySession] = []
    @Published var codexThreads: [CodexThreadInfo] = []
    @Published var bindings: [SessionBinding] = []
    @Published var bridgeMessages: [BridgeMessage] = []
    @Published var activeBindingId: String? = nil
    @Published var selectedJobId: String? = nil
    @Published var loadingTopology = false
    @Published var toastMessage: String? = nil
    @Published var serverBindError: String? = nil

    // UI interaction states (stored in ViewModel for state persistence across tabs & zero macro plugin dependency)
    @Published var chartMode: String = "calls"
    @Published var hoveredChartDate: String? = nil
    @Published var jobSearch: String = ""
    @Published var jobFilter: String = "all"
    @Published var jobDetailTab: String = "steps"
    @Published var logFilter: String = "all"
    @Published var agySearch: String = ""
    @Published var codexSearch: String = ""
    @Published var pairingAgyId: String? = nil
    @Published var portPoints: [String: CGPoint] = [:]
    @Published var showNewCodexSheet: Bool = false
    @Published var newCodexName: String = ""
    @Published var newCodexCwd: String = ""
    @Published var composerText: String = ""
    @Published var composerSandbox: String = "read-only"
    @Published var notifyEnabled: Bool = UserDefaults.standard.bool(forKey: GravdexMeta.notifyPrefKey)
    @Published var launchAtLogin: Bool = FileManager.default.fileExists(atPath: GravdexMeta.launchAgentURL.path)

    var onMenuBarNeedsUpdate: (() -> Void)?
    var onOpenMainWindow: ((MainTab?) -> Void)?
    var onQuitRequested: (() -> Void)?

    nonisolated private let engine = CodexEngine.shared
    private var timer: Timer?
    private var toastTask: DispatchWorkItem?
    private var tickCounter = 0

    var runningJobs: [JobRecord] { jobs.filter { $0.status == "running" } }
    var runningThreadIds: Set<String> { Set(runningJobs.compactMap { $0.thread_id }) }
    var activeWires: [SessionBinding] { bindings.filter { $0.enabled } }

    func startObserving() {
        engine.onStateChanged = { [weak self] in
            DispatchQueue.main.async { self?.refreshLocalState() }
        }
        refreshLocalState()
        refreshTopology(force: false)
        // Warm official quota asynchronously without blocking launch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let q = self?.engine.refreshQuota(force: false)
            DispatchQueue.main.async {
                if let q = q { self?.quota = q }
                self?.onMenuBarNeedsUpdate?()
            }
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.tickCounter += 1
                if !self.runningJobs.isEmpty || self.tickCounter % 5 == 0 {
                    self.refreshLocalState()
                }
            }
        }
    }

    func stopObserving() {
        timer?.invalidate()
        timer = nil
    }

    func refreshLocalState() {
        let (st, mergedJobs) = engine.listMergedJobs(limit: 60)
        self.stats = st
        self.jobs = mergedJobs
        if self.selectedJobId == nil, let first = mergedJobs.first {
            self.selectedJobId = first.job_id
        }
        if let q = engine.getCachedQuota() {
            self.quota = q
        }
        self.runtime = engine.buildRuntimeSnapshot()
        let doc = engine.bindingStore.loadDocument()
        self.bindings = doc.bindings
        if self.activeBindingId == nil, let first = doc.bindings.first {
            self.activeBindingId = first.id
        }
        self.agySessions = engine.bindingStore.listAgySessions()
        self.bridgeMessages = engine.bindingStore.listMessages(limit: 100)
        self.onMenuBarNeedsUpdate?()
    }

    func refreshTopology(force: Bool) {
        loadingTopology = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let threads = self.engine.listCodexThreads(limit: 50, force: force)
            DispatchQueue.main.async {
                self.codexThreads = threads
                self.agySessions = self.engine.bindingStore.listAgySessions()
                self.bindings = self.engine.bindingStore.loadDocument().bindings
                self.bridgeMessages = self.engine.bindingStore.listMessages(limit: 100)
                self.loadingTopology = false
                if force { self.showToast("已刷新 Antigravity 与 Codex 会话列表") }
            }
        }
    }

    func refreshQuotaForce() {
        showToast("正在同步官方配额…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let q = self.engine.refreshQuota(force: true)
            DispatchQueue.main.async {
                self.quota = q
                self.onMenuBarNeedsUpdate?()
                self.showToast(q.available ? "官方配额已刷新" : "刷新失败：\(q.reason ?? "请稍后重试")")
            }
        }
    }

    func resetCodexEngine() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.engine.manageThreads(action: "reset")
                DispatchQueue.main.async {
                    self.refreshLocalState()
                    self.showToast("Codex 引擎已热重载")
                }
            } catch {
                DispatchQueue.main.async { self.showToast("重载失败：\(error.localizedDescription)") }
            }
        }
    }

    func closePersistentThread(_ tid: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = try? self?.engine.manageThreads(action: "close", threadId: tid)
            DispatchQueue.main.async {
                self?.refreshLocalState()
                self?.showToast("已释放内存会话")
            }
        }
    }

    func cancelJob(_ jobId: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try self?.engine.cancelTask(jobId: jobId)
                DispatchQueue.main.async {
                    self?.refreshLocalState()
                    self?.showToast("已中断任务并释放工作区锁")
                }
            } catch {
                DispatchQueue.main.async { self?.showToast("中断失败：\(error.localizedDescription)") }
            }
        }
    }

    func connectWire(agy: AgySession, codex: CodexThreadInfo) {
        let cwd = !agy.workspace_path.isEmpty ? agy.workspace_path : codex.cwd
        let wire = engine.bindingStore.upsertBinding(
            agyId: agy.id, agyTitle: agy.title,
            codexId: codex.id, codexTitle: codex.name,
            cwd: cwd,
            model: codex.model.isEmpty ? runtime.defaultModel : codex.model,
            effort: codex.reasoning_effort.isEmpty ? runtime.defaultEffort : codex.reasoning_effort,
            enabled: true
        )
        activeBindingId = wire.id
        refreshLocalState()
        showToast("已建立连线：\(agy.title) ⇄ \(codex.name)")
    }

    func deleteBinding(_ id: String) {
        engine.bindingStore.deleteBinding(id: id)
        if activeBindingId == id { activeBindingId = nil }
        refreshLocalState()
        showToast("已断开连线")
    }

    func toggleAgyDisabled(_ agyId: String, disabled: Bool) {
        engine.bindingStore.setConversationDisabled(agyId: agyId, disabled: disabled)
        refreshLocalState()
        showToast(disabled ? "已关闭该会话的 Codex 协作" : "已重新开启 Codex 协作")
    }

    func createCodexThread(name: String, cwd: String) {
        showToast("正在创建 Codex 会话…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let th = try self.engine.createCodexThread(cwd: cwd, name: name)
                DispatchQueue.main.async {
                    self.refreshTopology(force: true)
                    self.showToast("已创建 Codex 会话「\(th.name)」")
                }
            } catch {
                DispatchQueue.main.async { self.showToast("创建失败：\(error.localizedDescription)") }
            }
        }
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.engine.sendDirectMessage(bindingId: bindingId, prompt: prompt, sandbox: sandbox)
                DispatchQueue.main.async {
                    self.refreshLocalState()
                    self.showToast("消息已发送到 Codex")
                }
            } catch {
                DispatchQueue.main.async { self.showToast("发送失败：\(error.localizedDescription)") }
            }
        }
    }

    func clearLogs() {
        engine.clearDiagLogs()
        refreshLocalState()
        showToast("运行日志已清空")
    }

    func toggleAppearance() {
        appearanceMode = (appearanceMode == "light") ? "dark" : "light"
        UserDefaults.standard.set(appearanceMode, forKey: GravdexMeta.themePrefKey)
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        let task = DispatchWorkItem { [weak self] in self?.toastMessage = nil }
        toastTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: task)
    }
}

// MARK: - Root Standalone Window View (Frosted Graphite 4-Tab Interface)

struct GravdexRootView: View {
    @ObservedObject var vm: GravdexViewModel
    @Environment(\.colorScheme) private var sysScheme

    private var isDark: Bool {
        if vm.appearanceMode == "light" { return false }
        if vm.appearanceMode == "dark" { return true }
        return sysScheme == .dark
    }
    private var palette: GravdexPalette { GravdexPalette(isDark: isDark) }

    var body: some View {
        ZStack(alignment: .bottom) {
            palette.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                ScrollView {
                    VStack(spacing: 13) {
                        if let bindErr = vm.serverBindError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(palette.warn)
                                Text(bindErr).font(.system(size: 12)).foregroundColor(palette.text)
                                Spacer()
                            }
                            .padding(11)
                            .background(RoundedRectangle(cornerRadius: 11).fill(palette.warn.opacity(0.14)))
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.warn.opacity(0.45), lineWidth: 1))
                        }

                        switch vm.activeTab {
                        case .overview: overviewView
                        case .topology: TopologyStudioView(vm: vm, palette: palette)
                        case .jobs: jobsView
                        case .runtime: runtimeView
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 1200)
                    .frame(maxWidth: .infinity)
                }
            }

            if let toast = vm.toastMessage {
                Text(toast)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.84)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                    .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(isDark ? .dark : .light)
        .animation(.easeOut(duration: 0.2), value: vm.toastMessage)
    }

    // MARK: - Unified Frosted Graphite Topbar & Tabs

    private var topBar: some View {
        VStack(spacing: 0) {
            // Room for macOS traffic lights when fullSizeContentView is enabled
            HStack(spacing: 10) {
                Spacer().frame(width: 66)
                GravdexLogoMark(size: 24)
                Text("Gravdex")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(palette.text)
                StatusPill(text: "官方本地协议", color: palette.ok)
                if !vm.runningJobs.isEmpty {
                    StatusPill(text: "\(vm.runningJobs.count) 运行中", color: palette.warn, dot: true)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: "纯 Swift 单进程 · MCP 就绪", color: palette.ok, dot: true)
                } else {
                    StatusPill(text: "MCP 端口未监听", color: palette.err, dot: true)
                }

                Spacer()

                Button("刷新额度") { vm.refreshQuotaForce() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("重载 Codex") { vm.resetCodexEngine() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button {
                    vm.toggleAppearance()
                } label: {
                    Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("切换深浅主题")
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)

            Divider().background(palette.border)

            HStack(spacing: 22) {
                ForEach(MainTab.allCases) { tab in
                    let selected = vm.activeTab == tab
                    Button {
                        vm.activeTab = tab
                        if tab == .topology && vm.codexThreads.isEmpty {
                            vm.refreshTopology(force: false)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: selected ? .bold : .medium))
                                .foregroundColor(selected ? palette.text : palette.muted)
                            if tab == .topology && !vm.activeWires.isEmpty {
                                Text("\(vm.activeWires.count)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(palette.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(palette.accent.opacity(0.16)))
                            }
                            if tab == .jobs && !vm.runningJobs.isEmpty {
                                Text("\(vm.runningJobs.count)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(palette.warn)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(palette.warn.opacity(0.16)))
                            }
                            if tab == .runtime {
                                Circle()
                                    .fill(vm.runtime.codexState == "exited" ? palette.err : palette.ok)
                                    .frame(width: 6.5, height: 6.5)
                            }
                        }
                        .padding(.vertical, 9)
                        .overlay(alignment: .bottom) {
                            if selected {
                                Capsule().fill(palette.accent).frame(height: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("v\(GravdexMeta.version) · PID \(vm.runtime.appPid) · \(String(format: "%.1f", vm.runtime.appRssMb)) MB")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
            .padding(.horizontal, 20)
        }
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1)
        }
    }

    // MARK: - Tab 1: Overview (Exact Codex Monitor Aesthetic)

    private var overviewView: some View {
        let heroJob = vm.runningJobs.first ?? vm.jobs.first
        let isRunning = heroJob?.status == "running"
        let phase = heroJob?.orbPhase ?? .idle

        return VStack(spacing: 13) {
            // 1. Active Wire Ribbon
            HStack(spacing: 10) {
                if let wire = vm.activeWires.first {
                    StatusPill(text: "主控", color: palette.accent)
                    Text(wire.agy_title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Text("━━━●━━━▶")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.accent)
                    StatusPill(text: "从属", color: palette.ok)
                    Text(wire.codex_title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    if vm.activeWires.count > 1 {
                        Text("等 \(vm.activeWires.count) 条连线").font(.system(size: 11.5)).foregroundColor(palette.muted)
                    }
                    Spacer()
                    Button("管理连线 →") { vm.activeTab = .topology }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundColor(palette.accent)
                    Text("尚未建立 Antigravity ↔ Codex 会话连线，点两下即可绑定，告别手写 Session ID")
                        .font(.system(size: 12.5))
                        .foregroundColor(palette.muted)
                    Spacer()
                    Button("去连线 →") { vm.activeTab = .topology }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13)
                    .fill(LinearGradient(colors: [palette.accent.opacity(0.10), palette.ok.opacity(0.07)], startPoint: .leading, endPoint: .trailing))
            )
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(palette.accent.opacity(0.28), lineWidth: 1))

            // 2. Hero Live Task Card (3D Particle Orb + Dotted Progress + Live Steps)
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 13) {
                    ParticleOrbView(phase: phase, size: 44, palette: palette)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(heroHeadline(job: heroJob))
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(palette.text)
                            StatusPill(
                                text: heroPhaseLabel(job: heroJob),
                                color: isRunning ? palette.accent : (heroJob?.status == "completed" ? palette.ok : (heroJob == nil ? palette.muted : palette.err))
                            )
                            Spacer()
                            Text("\(heroJob?.model ?? vm.runtime.defaultModel) · \(heroJob?.reasoning_effort ?? vm.runtime.defaultEffort) · \(vm.runtime.serviceTier)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(palette.muted)
                        }
                        Text(heroJob?.progress_note ?? "全进程心跳正常，Antigravity 与 Codex 随时待命协作")
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                            .lineLimit(1)
                    }
                }

                DottedProgressBar(
                    progress: isRunning ? min(0.84, 0.24 + Double((heroJob?.steps.count ?? 0)) * 0.1) : 1.0,
                    isCompleted: !isRunning && heroJob?.status == "completed",
                    isIdle: heroJob == nil,
                    palette: palette
                )

                if let steps = heroJob?.steps.suffix(4), !steps.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { idx, st in
                            let isLastActive = isRunning && idx == steps.count - 1
                            HStack(spacing: 8) {
                                Image(systemName: isLastActive ? "sparkles" : "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(isLastActive ? palette.accent : palette.ok)
                                    .frame(width: 15)
                                Text(st.label)
                                    .font(.system(size: 12, weight: isLastActive ? .semibold : .regular))
                                    .foregroundColor(isLastActive ? palette.text : palette.muted)
                                    .lineLimit(1)
                                Spacer()
                                Text(GravdexFmt.clockTime(st.ts))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(palette.subtle)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8).fill(isLastActive ? palette.surfaceElevated : Color.clear))
                        }
                    }
                }

                Divider().background(palette.border)
                HStack {
                    Text("累计调用 \(vm.stats.totalCalls) · 今日 \(vm.stats.todayCalls) · 平均耗时 \(GravdexFmt.duration(vm.stats.avgDurationMs))")
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.subtle)
                    Spacer()
                    if isRunning, let jid = heroJob?.job_id {
                        Button("中断任务") { vm.cancelJob(jid) }
                            .buttonStyle(.bordered)
                            .tint(palette.err)
                            .controlSize(.small)
                    }
                    if let jid = heroJob?.job_id {
                        Button("查看详情与 Diff →") {
                            vm.selectedJobId = jid
                            vm.activeTab = .jobs
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // 3. Official Codex Quota Card (Dual 28px Ring Gauges)
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Label("Codex 官方额度", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Spacer()
                    let planLabel = (vm.quota?.plan_type?.uppercased() ?? "PRO") + " · 官方 RPC 实时同步"
                    StatusPill(text: planLabel, color: palette.ok)
                    Button("刷新额度") { vm.refreshQuotaForce() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                HStack(spacing: 12) {
                    quotaCard(title: "5 小时额度", win: vm.quota?.primary)
                    quotaCard(title: "周额度 (7 天)", win: vm.quota?.secondary)
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // 4. 4-Column KPI Grid
            HStack(spacing: 11) {
                kpiCard(title: "调用次数（今日 / 累计）", icon: "bolt.fill") {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(vm.stats.todayCalls)")
                            .font(.system(size: 21, weight: .bold, design: .monospaced))
                            .foregroundColor(palette.text)
                        Text("/ \(vm.stats.totalCalls)")
                            .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.muted)
                    }
                    Text("成功 \(vm.stats.successCount) · 失败 \(vm.stats.failedCount)")
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: "累计 Token", icon: "cpu") {
                    Text(GravdexFmt.tokens(vm.stats.totalTokens))
                        .font(.system(size: 21, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                    TokenVialBar(
                        inputTokens: vm.stats.inputTokens,
                        cachedTokens: vm.stats.cachedInputTokens,
                        outputTokens: vm.stats.outputTokens,
                        palette: palette
                    )
                    Text("缓存命中率 \(Int(round(vm.stats.cacheHitRate * 100)))%")
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: "平均耗时", icon: "clock") {
                    Text(GravdexFmt.duration(vm.stats.avgDurationMs))
                        .font(.system(size: 21, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                    Text("P95 \(GravdexFmt.duration(vm.stats.p95DurationMs))")
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: "宿主与进程（点击详查）", icon: "waveform.path.ecg") {
                    Text("Gravdex · PID \(vm.runtime.appPid)")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                    let cxText = vm.runtime.codexState == "running" ? "Codex 运行中" : (vm.runtime.codexState == "exited" ? "Codex 异常" : "Codex 按需待命")
                    Text("\(cxText) · \(String(format: "%.1f", vm.runtime.appRssMb)) MB")
                        .font(.system(size: 11))
                        .foregroundColor(palette.ok)
                }
                .contentShape(Rectangle())
                .onTapGesture { vm.activeTab = .runtime }
            }

            // 5. 7:5 Bento Grid (7-Day Chart + Model Dist + Protocol Health)
            HStack(alignment: .top, spacing: 12) {
                TrendBarChartView(days: vm.stats.daily7d, mode: $vm.chartMode, hoveredDate: $vm.hoveredChartDate, palette: palette)
                    .frame(maxWidth: .infinity)

                VStack(spacing: 12) {
                    // Model & Effort Distribution
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("模型与推理分布", systemImage: "square.stack.3d.up.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.text)
                            Spacer()
                            Text("\(vm.stats.byModel.count) 个模型")
                                .font(.system(size: 11))
                                .foregroundColor(palette.subtle)
                        }
                        let maxCalls = max(1, vm.stats.byModel.map { $0.calls }.max() ?? 1)
                        if vm.stats.byModel.isEmpty {
                            Text("暂无调用统计").font(.system(size: 12)).foregroundColor(palette.subtle)
                        } else {
                            ForEach(vm.stats.byModel.prefix(3)) { bucket in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(bucket.model)
                                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                            .foregroundColor(palette.text)
                                        Spacer()
                                        Text("\(bucket.calls) · \(GravdexFmt.tokens(bucket.totalTokens))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(palette.muted)
                                    }
                                    GeometryReader { g in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(palette.surfaceElevated)
                                            Capsule().fill(palette.accent)
                                                .frame(width: max(8, g.size.width * CGFloat(bucket.calls) / CGFloat(maxCalls)))
                                        }
                                    }
                                    .frame(height: 6)
                                    HStack(spacing: 6) {
                                        ForEach(bucket.efforts.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                                            HStack(spacing: 3) {
                                                EffortSignalBars(effort: k, palette: palette)
                                                Text("\(v)").font(.system(size: 10.5, design: .monospaced)).foregroundColor(palette.subtle)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

                    // Protocol & Native Health
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("官方协议与环境健康", systemImage: "checkmark.shield.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.text)
                            Spacer()
                            StatusPill(text: "官方直连 · 零风控", color: palette.ok)
                        }
                        healthRow("运行时架构", "100% 纯 Swift 原生单进程")
                        healthRow("MCP 端点", vm.runtime.mcpEndpoint)
                        healthRow("底层协议", "codex app-server --stdio")
                        healthRow("工作区写锁", vm.runtime.activeWriters.isEmpty ? "无冲突 · 畅通" : "\(vm.runtime.activeWriters.count) 个锁定中")
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
                }
                .frame(width: 420)
            }
        }
    }

    // MARK: - Tab 3: Jobs & Diff Inspector

    private var jobsView: some View {
        let q = vm.jobSearch.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = vm.jobs.filter { j in
            if vm.jobFilter == "running" && j.status != "running" { return false }
            if vm.jobFilter == "completed" && j.status != "completed" { return false }
            if vm.jobFilter == "failed" && (j.status == "running" || j.status == "completed") { return false }
            guard !q.isEmpty else { return true }
            return j.job_id.lowercased().contains(q)
                || j.cwd.lowercased().contains(q)
                || j.model.lowercased().contains(q)
                || j.prompt_preview.lowercased().contains(q)
                || j.progress_note.lowercased().contains(q)
        }
        let activeJob = filtered.first(where: { $0.job_id == vm.selectedJobId }) ?? filtered.first

        return HStack(alignment: .top, spacing: 12) {
            // Left Job Rail
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("任务流 (\(filtered.count))")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(palette.text)
                    Spacer()
                    Button("刷新") { vm.refreshLocalState() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                TextField("搜索项目、模型或任务内容…", text: $vm.jobSearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceSoft))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

                HStack(spacing: 5) {
                    ForEach([("all", "全部"), ("running", "运行中"), ("completed", "已完成"), ("failed", "异常")], id: \.0) { k, label in
                        Button(label) { vm.jobFilter = k }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(vm.jobFilter == k ? palette.text : palette.muted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7).fill(vm.jobFilter == k ? palette.accent.opacity(0.18) : palette.surfaceSoft))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(vm.jobFilter == k ? palette.accent.opacity(0.5) : palette.border, lineWidth: 1))
                    }
                }

                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(filtered) { j in
                            let sel = activeJob?.job_id == j.job_id
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(GravdexFmt.shortPath(j.cwd))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(palette.text)
                                        .lineLimit(1)
                                    Spacer()
                                    StatusPill(
                                        text: j.status == "running" ? "运行中" : (j.status == "completed" ? "已完成" : j.status),
                                        color: j.status == "running" ? palette.warn : (j.status == "completed" ? palette.ok : palette.err)
                                    )
                                }
                                Text(j.progress_note.isEmpty ? j.prompt_preview : j.progress_note)
                                    .font(.system(size: 11))
                                    .foregroundColor(palette.muted)
                                    .lineLimit(1)
                                HStack {
                                    Text("\(j.model)\(j.reasoning_effort.isEmpty ? "" : "/\(j.reasoning_effort)")")
                                    Spacer()
                                    Text(GravdexFmt.duration(j.elapsed_ms))
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(palette.subtle)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(sel ? palette.surfaceElevated : palette.surfaceSoft))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(sel ? palette.accent : palette.border, lineWidth: sel ? 1.6 : 1))
                            .contentShape(Rectangle())
                            .onTapGesture { vm.selectedJobId = j.job_id }
                        }
                    }
                }
                .frame(height: 520)
            }
            .padding(14)
            .frame(width: 320)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // Right Inspector Stage
            VStack(alignment: .leading, spacing: 12) {
                if let job = activeJob {
                    HStack(spacing: 13) {
                        ParticleOrbView(phase: job.orbPhase, size: 44, palette: palette)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(GravdexFmt.shortPath(job.cwd))
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(palette.text)
                                StatusPill(
                                    text: job.status == "running" ? "运行中" : (job.status == "completed" ? "已完成" : job.status),
                                    color: job.status == "running" ? palette.warn : (job.status == "completed" ? palette.ok : palette.err)
                                )
                                EffortSignalBars(effort: job.reasoning_effort, palette: palette)
                                Spacer()
                                Text(GravdexFmt.duration(job.elapsed_ms))
                                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                                    .foregroundColor(palette.text)
                            }
                            Text(job.prompt_preview)
                                .font(.system(size: 11.5))
                                .foregroundColor(palette.muted)
                                .lineLimit(2)
                        }
                    }

                    if let tok = job.token_usage {
                        HStack(spacing: 10) {
                            TokenVialBar(inputTokens: tok.input_tokens, cachedTokens: tok.cached_input_tokens, outputTokens: tok.output_tokens, palette: palette)
                            Text("\(GravdexFmt.tokens(tok.total_tokens)) tok · 缓存命中 \(tok.cacheHitPercent)%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(palette.muted)
                                .fixedSize()
                        }
                    }

                    HStack {
                        ForEach([
                            ("steps", "实时步骤 (\(job.steps.count))"),
                            ("summary", "交付摘要"),
                            ("diff", "文件 Diff (\(job.changed_files.count))"),
                            ("meta", "元数据"),
                        ], id: \.0) { k, label in
                            Button(label) { vm.jobDetailTab = k }
                                .buttonStyle(.plain)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(vm.jobDetailTab == k ? palette.text : palette.muted)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 8).fill(vm.jobDetailTab == k ? palette.surfaceElevated : Color.clear))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(vm.jobDetailTab == k ? palette.border : Color.clear, lineWidth: 1))
                        }
                        Spacer()
                        if job.status == "running" {
                            Button("中断任务") { vm.cancelJob(job.job_id) }
                                .buttonStyle(.bordered)
                                .tint(palette.err)
                                .controlSize(.small)
                        }
                        Button("复制摘要") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(job.summary_text.isEmpty ? job.progress_note : job.summary_text, forType: .string)
                            vm.showToast("已复制摘要")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if vm.jobDetailTab == "steps" {
                                if job.steps.isEmpty {
                                    Text("暂无细粒度步骤记录").font(.system(size: 12)).foregroundColor(palette.subtle)
                                } else {
                                    ForEach(job.steps) { st in
                                        HStack(spacing: 8) {
                                            Image(systemName: st.kind == "fileChange" ? "doc.text.fill" : (st.kind == "commandExecution" ? "terminal.fill" : "sparkles"))
                                                .font(.system(size: 11))
                                                .foregroundColor(palette.accent)
                                                .frame(width: 15)
                                            Text(st.label).font(.system(size: 12)).foregroundColor(palette.text).textSelection(.enabled)
                                            Spacer()
                                            Text(GravdexFmt.clockTime(st.ts)).font(.system(size: 11, design: .monospaced)).foregroundColor(palette.subtle)
                                        }
                                        .padding(.vertical, 3)
                                    }
                                }
                            } else if vm.jobDetailTab == "summary" {
                                Text(job.summary_text.isEmpty ? (job.error ?? job.progress_note) : job.summary_text)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(palette.text)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if vm.jobDetailTab == "diff" {
                                if !job.changed_files.isEmpty {
                                    ForEach(job.changed_files) { cf in
                                        HStack(spacing: 8) {
                                            Text(cf.status)
                                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                                .foregroundColor(cf.status == "A" ? palette.ok : (cf.status == "D" ? palette.err : palette.accent))
                                                .frame(width: 22)
                                            Text(cf.path).font(.system(size: 12, design: .monospaced)).foregroundColor(palette.text)
                                        }
                                    }
                                    Divider().background(palette.border)
                                }
                                Text(job.diff_stat.isEmpty ? (job.changed_files.isEmpty ? "本次任务无文件改动" : "共改动 \(job.changed_files.count) 个文件") : job.diff_stat)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(palette.muted)
                                    .textSelection(.enabled)
                            } else {
                                healthRow("Job ID", job.job_id)
                                healthRow("Codex Thread", job.thread_id ?? "—")
                                healthRow("工作目录", job.cwd)
                                healthRow("权限模式", job.sandbox)
                                healthRow("模型 / 思考", "\(job.model) / \(job.reasoning_effort)")
                                if let tok = job.token_usage {
                                    healthRow("输入 / 缓存 / 输出", "\(tok.input_tokens) / \(tok.cached_input_tokens) / \(tok.output_tokens)")
                                }
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 410)
                    .background(RoundedRectangle(cornerRadius: 11).fill(palette.surfaceSoft))
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.border, lineWidth: 1))
                } else {
                    Text("暂无任务记录").font(.system(size: 13)).foregroundColor(palette.subtle).padding(24)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
        }
    }

    // MARK: - Tab 4: Host, MCP Process & Live Diagnostic Logs

    private var runtimeView: some View {
        let rt = vm.runtime
        let filteredLogs = rt.logs.filter { l in
            if vm.logFilter == "stderr" { return l.source == "codex_stderr" }
            if vm.logFilter == "lifecycle" { return l.source != "codex_stderr" }
            return true
        }

        return VStack(spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                // Card 1: Pure Swift Gravdex Unified Process
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        StatusPill(text: "纯 Swift 单进程", color: palette.accent)
                        Text("Gravdex 内置 MCP 服务端")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(palette.text)
                        Spacer()
                        StatusPill(text: rt.mcpListening ? "运行健康" : "未监听", color: rt.mcpListening ? palette.ok : palette.err, dot: true)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        metricBox("进程 PID", "\(rt.appPid)")
                        metricBox("已运行", GravdexFmt.uptime(rt.appUptimeSec))
                        metricBox("内存 RSS", String(format: "%.1f MB", rt.appRssMb))
                    }
                    healthRow("MCP 端点", rt.mcpEndpoint)
                    healthRow("已处理 MCP 请求", "\(rt.mcpRequestsServed) 次")
                    healthRow("生命周期", "随 Gravdex.app 启动与退出（退出前弹窗警告）")
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

                // Card 2: Official codex app-server Child Engine
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        StatusPill(text: "Codex 引擎", color: palette.ok)
                        Text("codex app-server")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(palette.text)
                        Spacer()
                        StatusPill(
                            text: rt.codexState == "running" ? "运行中" : (rt.codexState == "exited" ? "异常退出" : "按需待命"),
                            color: rt.codexState == "running" ? palette.ok : (rt.codexState == "exited" ? palette.err : palette.accent),
                            dot: true
                        )
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        metricBox("引擎 PID", rt.codexPid.map(String.init) ?? "按需拉起")
                        metricBox("引擎时长", rt.codexPid != nil ? GravdexFmt.uptime(rt.codexUptimeSec) : "—")
                        metricBox("内存 RSS", rt.codexRssMb.map { String(format: "%.1f MB", $0) } ?? "—")
                    }
                    healthRow("默认配置", "\(rt.defaultModel) / \(rt.defaultEffort) / \(rt.serviceTier)")
                    healthRow("官方二进制", rt.codexExe)
                    HStack {
                        Spacer()
                        Button("立即体检") { vm.refreshLocalState() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("重启 Codex 引擎") { vm.resetCodexEngine() }
                            .buttonStyle(.bordered)
                            .tint(palette.err)
                            .controlSize(.small)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
            }

            // Active Write Locks & In-Memory Threads
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("工作区写锁与常驻会话", systemImage: "lock.shield.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Spacer()
                    Text("\(rt.persistentThreads.count) 个常驻内存会话").font(.system(size: 11.5)).foregroundColor(palette.subtle)
                }
                if rt.activeWriters.isEmpty {
                    HStack(spacing: 8) {
                        Circle().fill(palette.ok).frame(width: 7, height: 7)
                        Text("当前无活跃工作区写锁 — 所有仓库安全空闲，随时可写入")
                            .font(.system(size: 12))
                            .foregroundColor(palette.ok)
                        Spacer()
                    }
                    .padding(11)
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.ok.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.ok.opacity(0.30), lineWidth: 1))
                } else {
                    ForEach(rt.activeWriters) { w in
                        HStack {
                            Circle().fill(palette.warn).frame(width: 7, height: 7)
                            Text("写入锁占用：\(w.cwd) (job \(w.ownerId) · 已运行 \(GravdexFmt.uptime(w.elapsedSec)))")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(palette.warn)
                            Spacer()
                            Button("中断释放锁") { vm.cancelJob(w.ownerId) }
                                .buttonStyle(.bordered)
                                .tint(palette.err)
                                .controlSize(.small)
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.warn.opacity(0.12)))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.warn.opacity(0.38), lineWidth: 1))
                    }
                }

                ForEach(rt.persistentThreads) { th in
                    HStack {
                        Text(String(th.threadId.prefix(12)) + "…")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(palette.text)
                        Text("· \(GravdexFmt.shortPath(th.cwd)) (\(th.model) · \(th.turnCount) 轮)")
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                        Spacer()
                        Button("复制 ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(th.threadId, forType: .string)
                            vm.showToast("已复制 Thread ID")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        Button("释放") { vm.closePersistentThread(th.threadId) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 9).fill(palette.surfaceSoft))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.border, lineWidth: 1))
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // Live Diagnostic Log Terminal
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("实时运行日志（stderr & 生命周期）", systemImage: "terminal.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Spacer()
                    Picker("", selection: $vm.logFilter) {
                        Text("全部").tag("all")
                        Text("stderr").tag("stderr")
                        Text("生命周期").tag("lifecycle")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 196)
                    Button("复制") {
                        let txt = filteredLogs.map { "[\($0.ts)] [\($0.source)] \($0.message)" }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(txt, forType: .string)
                        vm.showToast("已复制日志")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("清空") { vm.clearLogs() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if filteredLogs.isEmpty {
                            Text("暂无诊断日志，运行干净无报错。").font(.system(size: 12)).foregroundColor(palette.subtle)
                        } else {
                            ForEach(filteredLogs.suffix(120)) { entry in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(GravdexFmt.clockTime(entry.ts))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(palette.subtle)
                                    Text(entry.source)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundColor(palette.muted)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(palette.surfaceElevated))
                                    Text(entry.message)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(entry.level == "error" ? palette.err : (entry.level == "warn" ? palette.warn : palette.text))
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 220)
                .background(RoundedRectangle(cornerRadius: 11).fill(palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.border, lineWidth: 1))
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
        }
    }

    // MARK: - Small Reusable View Builders

    private func heroHeadline(job: JobRecord?) -> String {
        guard let j = job else { return "待命中 · 随时准备协作" }
        if j.status == "running" {
            let p = j.orbPhase == .coding ? "编写代码中" : (j.orbPhase == .executing ? "执行命令中" : "深度思考中")
            return "\(p) (\(GravdexFmt.duration(j.elapsed_ms)))"
        }
        return j.status == "completed" ? "最近任务已完成 (\(GravdexFmt.duration(j.elapsed_ms)))" : "最近任务异常 (\(j.status))"
    }

    private func heroPhaseLabel(job: JobRecord?) -> String {
        guard let j = job else { return "空闲" }
        if j.status == "running" {
            return j.orbPhase == .coding ? "编辑文件" : (j.orbPhase == .executing ? "运行命令" : "深度思考")
        }
        return j.status == "completed" ? "已完成" : j.status
    }

    private func quotaCard(title: String, win: QuotaWindow?) -> some View {
        let rem = win?.remaining_percent ?? 0
        let used = win?.used_percent ?? 0
        let fillCol = used >= 90 ? palette.err : (used >= 70 ? palette.warn : palette.accent)
        return HStack(spacing: 13) {
            QuotaRingGauge(remainingPercent: win != nil ? rem : 0, size: 30, palette: palette)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.muted)
                    Spacer()
                    Text(win != nil ? "剩余 \(rem)%" : "暂无数据")
                        .font(.system(size: 15.5, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.surface)
                        if win != nil {
                            Capsule().fill(fillCol).frame(width: max(4, g.size.width * CGFloat(rem) / 100.0))
                        }
                    }
                }
                .frame(height: 6)
                .overlay(Capsule().stroke(palette.border, lineWidth: 1))
                HStack {
                    Text(win != nil ? "已用 \(used)%" : "—")
                    Spacer()
                    Text(GravdexFmt.resetCountdown(win?.resets_at))
                }
                .font(.system(size: 10.5))
                .foregroundColor(palette.subtle)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 11).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.border, lineWidth: 1))
    }

    private func kpiCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.muted)
                Spacer()
                Image(systemName: icon).font(.system(size: 11.5)).foregroundColor(palette.subtle)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
    }

    private func metricBox(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 10.5)).foregroundColor(palette.subtle)
            Text(value).font(.system(size: 13.5, weight: .bold, design: .monospaced)).foregroundColor(palette.text).lineLimit(1)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.border, lineWidth: 1))
    }

    private func healthRow(_ key: String, _ val: String) -> some View {
        HStack {
            Text(key).font(.system(size: 11.5)).foregroundColor(palette.subtle)
            Spacer()
            Text(val).font(.system(size: 11.5, design: .monospaced)).foregroundColor(palette.text).lineLimit(1).truncationMode(.middle)
        }
    }
}

// MARK: - Apple Frosted Glass Menu Bar Popover (SwiftUI + .ultraThinMaterial)

struct MenuBarPopoverView: View {
    @ObservedObject var vm: GravdexViewModel
    @Environment(\.colorScheme) private var scheme

    private var palette: GravdexPalette { GravdexPalette(isDark: scheme == .dark) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. Brand & Live Status Header
            HStack(spacing: 8) {
                GravdexLogoMark(size: 22)
                Text("Gravdex")
                    .font(.system(size: 14.5, weight: .bold))
                Spacer()
                if !vm.runningJobs.isEmpty {
                    StatusPill(text: "\(vm.runningJobs.count) 运行中", color: palette.warn, dot: true)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: "MCP 运行健康", color: palette.ok, dot: true)
                } else {
                    StatusPill(text: "端口异常", color: palette.err, dot: true)
                }
            }

            // 2. Active Session Wire Card
            HStack(spacing: 8) {
                if let wire = vm.activeWires.first {
                    Text("▲ \(wire.agy_title)  →  ⬢ \(wire.codex_title)")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                } else {
                    Text("尚未建立会话连线")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("连线画布") { vm.onOpenMainWindow?(.topology) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            // 3. Dual Process Heartbeat Row
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MCP 服务（纯 Swift）").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                    Text("PID \(vm.runtime.appPid) · \(String(format: "%.0f", vm.runtime.appRssMb)) MB")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("已运行 \(GravdexFmt.uptime(vm.runtime.appUptimeSec))")
                        .font(.system(size: 10.5)).foregroundColor(.secondary)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Codex 引擎").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                    Text(vm.runtime.codexState == "running" ? "运行中 · \(vm.runtime.defaultModel)" : "待命 · \(vm.runtime.defaultModel)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                    Text("\(vm.runtime.defaultEffort) · \(vm.runtime.serviceTier)")
                        .font(.system(size: 10.5)).foregroundColor(.secondary)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))
            }

            // 4. Dual Official Quota Mini-Rings
            HStack(spacing: 8) {
                miniQuota("5 小时额度", vm.quota?.primary)
                miniQuota("周额度 (7 天)", vm.quota?.secondary)
            }

            // 5. Running Job Interrupt Strip (only when busy)
            if let active = vm.runningJobs.first {
                HStack(spacing: 8) {
                    ParticleOrbView(phase: active.orbPhase, size: 22, palette: palette)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(GravdexFmt.projectName(active.cwd)) · \(GravdexFmt.duration(active.elapsed_ms))")
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Text(active.progress_note).font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("中断") { vm.cancelJob(active.job_id) }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.mini)
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.35), lineWidth: 1))
            }

            // 6. Primary Open Window Button
            Button {
                vm.onOpenMainWindow?(.overview)
            } label: {
                Text("打开 Gravdex 主控制台")
                    .font(.system(size: 12.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)

            // 7. Quick Controls
            HStack(spacing: 6) {
                Button("刷新额度") { vm.refreshQuotaForce() }.frame(maxWidth: .infinity)
                Button("重载 Codex") { vm.resetCodexEngine() }.frame(maxWidth: .infinity)
                Button("退出 Gravdex") { vm.onQuitRequested?() }
                    .tint(.red)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            // 8. Optional Quiet Toggles
            HStack(spacing: 14) {
                Toggle("完成通知", isOn: $vm.notifyEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onChange(of: vm.notifyEnabled) { on in
                        UserDefaults.standard.set(on, forKey: GravdexMeta.notifyPrefKey)
                        if on {
                            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                        }
                    }
                Toggle("开机自启", isOn: $vm.launchAtLogin)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onChange(of: vm.launchAtLogin) { on in
                        setLaunchAtLogin(on)
                    }
                Spacer()
            }
        }
        .padding(14)
        .frame(width: 356)
    }

    private func miniQuota(_ title: String, _ win: QuotaWindow?) -> some View {
        HStack(spacing: 9) {
            QuotaRingGauge(remainingPercent: win?.remaining_percent ?? 0, size: 28, palette: palette)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 10)).foregroundColor(.secondary)
                Text(win != nil ? "剩余 \(win!.remaining_percent)%" : "—")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                Text(GravdexFmt.resetCountdown(win?.resets_at))
                    .font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let url = GravdexMeta.launchAgentURL
        if enabled {
            let bin = Bundle.main.executablePath ?? "/Applications/Gravdex.app/Contents/MacOS/Gravdex"
            let plist: [String: Any] = [
                "Label": GravdexMeta.launchAgentLabel,
                "ProgramArguments": [bin],
                "RunAtLoad": true,
                "KeepAlive": false,
            ]
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: url)
            }
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
