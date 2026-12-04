// Gravdex v4.0 — Pure SwiftUI ViewModel, 4-Tab Frosted Graphite Main Window & Menu Bar Popover

import AppKit
import SwiftUI
import UserNotifications

// MARK: - Reactive MainActor ViewModel

struct UIStateSnapshot {
    let stats: TelemetryStats
    let jobs: [JobRecord]
    let quota: QuotaPayload?
    let sampledProcess: Bool
    let runtime: RuntimeSnapshot
    let bindings: [SessionBinding]
    let sessions: [AgySession]
    let messages: [BridgeMessage]
    var syncedProjects: Set<String> = []
    var modelOptions: [CodexModelOption]? = nil
}

private struct TitleDragArea: NSViewRepresentable {
    final class Handle: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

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
    @Published private(set) var modelOptions: [CodexModelOption] = []
    @Published private(set) var syncedProjects = Set<String>()
    @Published private(set) var savingConfiguration = false
    @Published var bindings: [SessionBinding] = []
    @Published var bridgeMessages: [BridgeMessage] = []
    @Published var activeBindingId: String? = nil
    @Published var selectedJobId: String? = nil
    @Published private(set) var creatingThread = false
    @Published var loadingTopology = false
    @Published var toastMessage: String? = nil
    @Published var serverBindError: String? = nil

    // Selections shared across the window, menus and popover.
    @Published var chartMode: String = "calls"
    @Published var jobFilter: String = "all"
    @Published var jobDetailTab: String = "steps"
    @Published var logFilter: String = "all"
    @Published var pairingAgyId: String? = nil
    @Published var composerSandbox: String = "read-only"
    @Published var notifyEnabled: Bool = UserDefaults.standard.bool(forKey: GravdexMeta.notifyPrefKey)
    @Published private(set) var launchAtLogin = false
    @Published private(set) var updatingLogin = false

    var onMenuBarNeedsUpdate: (() -> Void)?
    var onOpenMainWindow: ((MainTab?) -> Void)?
    var onQuitRequested: (() -> Void)?

    nonisolated private let engine: CodexEngine
    init(engine: CodexEngine = .shared) { self.engine = engine }
    private var timer: Timer?
    private var toastTask: DispatchWorkItem?
    @Published var isMainWindowVisible = false { didSet { updateTimer() } }
    @Published var isPopoverShown = false { didSet { updateTimer() } }
    @Published var fullScreen = false
    @Published var refreshingQuota = false
    @Published var resetting = false
    @Published var cancelling = Set<String>()
    @Published var isSendingMessage = false
    private let refreshQueue = DispatchQueue(label: "gravdex.ui.refresh", qos: .userInitiated)
    var scheduledRefreshInterval: TimeInterval? { timer?.timeInterval }
    private var observing = false
    private var isRefreshing = false
    private var needsRefresh = false
    private var lastRefresh = -Double.infinity
    private var reloadTopologyAfterFetch = false
    var refreshInterval: Double { isMainWindowVisible || isPopoverShown || !runningJobs.isEmpty ? 1 : 60 }


    var runningJobs: [JobRecord] { jobs.filter { $0.status == "running" } }
    var runningThreadIds: Set<String> { Set(runningJobs.compactMap { $0.thread_id }) }
    var activeWires: [SessionBinding] { bindings.filter { $0.enabled } }

    func startObserving() {
        refreshQueue.async {
            let enabled = FileManager.default.fileExists(atPath: GravdexMeta.launchAgentURL.path)
            DispatchQueue.main.async { if self.launchAtLogin != enabled { self.launchAtLogin = enabled } }
        }
        startRefreshTimer()
        engine.onStateChanged = { [weak self] in
            DispatchQueue.main.async { self?.refreshLocalState() }
        }
        refreshLocalState()
        refreshTopology(force: false)
        // Warm official quota asynchronously without blocking launch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let q = self?.engine.refreshQuota(force: false)
            DispatchQueue.main.async {
                if let q, self?.quota != q { self?.quota = q }
                self?.onMenuBarNeedsUpdate?()
            }
        }
    }

    func startRefreshTimer() {
        observing = true
        updateTimer()
    }

    private func updateTimer() {
        guard observing, timer?.timeInterval != refreshInterval else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.observing else { return }
                let frequent = self.isPopoverShown || self.activeTab == .runtime || !self.runningJobs.isEmpty
                if frequent || ProcessInfo.processInfo.systemUptime - self.lastRefresh >= 5 { self.refreshLocalState() }
            }
        }
        timer?.tolerance = refreshInterval * 0.1
    }

    func stopObserving() {
        observing = false
        timer?.invalidate()
        timer = nil
        engine.onStateChanged = nil
    }

    func refreshLocalState() {
        guard !isRefreshing else { needsRefresh = true; return }
        isRefreshing = true
        lastRefresh = ProcessInfo.processInfo.systemUptime
        let sampleProcess = isMainWindowVisible && activeTab == .runtime || isPopoverShown
        let needsModels = modelOptions.isEmpty
        refreshQueue.async { [engine] in
            let options = needsModels ? engine.listModelOptions(force: false) : nil
            let (stats, jobs) = engine.listMergedJobs(limit: 60)
            let doc = engine.bindingStore.loadDocument()
            let sessions = engine.bindingStore.listAgySessions(document: doc)
            let snapshot = UIStateSnapshot(stats: stats, jobs: jobs, quota: engine.getCachedQuota(),
                sampledProcess: sampleProcess, runtime: engine.buildRuntimeSnapshot(sampleProcess: sampleProcess), bindings: doc.bindings, sessions: sessions,
                messages: engine.bindingStore.listMessages(limit: 100), syncedProjects: engine.bindingStore.syncedProjects(doc),
                modelOptions: options)
            DispatchQueue.main.async {
                self.apply(snapshot)
                self.isRefreshing = false
                if self.needsRefresh {
                    self.needsRefresh = false
                    self.refreshLocalState()
                }
            }
        }
    }

    func apply(_ snapshot: UIStateSnapshot) {
        if modelOptions.isEmpty, let loaded = snapshot.modelOptions, !loaded.isEmpty { modelOptions = loaded }
        if stats != snapshot.stats { stats = snapshot.stats }
        if jobs != snapshot.jobs { jobs = snapshot.jobs }
        if selectedJobId == nil, let first = jobs.first { selectedJobId = first.id }
        if quota != snapshot.quota { quota = snapshot.quota }
        var rt = snapshot.runtime
        if !snapshot.sampledProcess || !(isMainWindowVisible && activeTab == .runtime || isPopoverShown) {
            rt.appUptimeSec = runtime.appUptimeSec
            rt.appRssMb = runtime.appRssMb
            rt.codexUptimeSec = runtime.codexUptimeSec
            rt.codexRssMb = runtime.codexRssMb
        }
        if runtime != rt { runtime = rt }
        if syncedProjects != snapshot.syncedProjects { syncedProjects = snapshot.syncedProjects }
        if bindings != snapshot.bindings { bindings = snapshot.bindings }
        if activeBindingId == nil, let first = bindings.first { activeBindingId = first.id }
        if let pairingAgyId, let existing = bindings.first(where: { $0.agy_conversation_id == pairingAgyId }) {
            activeBindingId = existing.id
            self.pairingAgyId = nil
        }
        if agySessions != snapshot.sessions { agySessions = snapshot.sessions }
        if bridgeMessages != snapshot.messages { bridgeMessages = snapshot.messages }
        updateTimer()
        onMenuBarNeedsUpdate?()
    }

    func refreshTopology(force: Bool) {
        guard !loadingTopology else { if force { reloadTopologyAfterFetch = true }; return }
        loadingTopology = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let threads = self.engine.listCodexThreads(limit: 100, force: force)
            let liveOptions = self.engine.listModelOptions(force: force, preferLive: true)
            DispatchQueue.main.async {
                if !liveOptions.isEmpty && self.modelOptions != liveOptions { self.modelOptions = liveOptions }
                if self.codexThreads != threads { self.codexThreads = threads }
                self.refreshLocalState()
                self.loadingTopology = false
                if force { self.showToast("已刷新 Antigravity 与 Codex 会话列表") }
                if self.reloadTopologyAfterFetch { self.reloadTopologyAfterFetch = false; self.refreshTopology(force: true) }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !updatingLogin else { return }
        updatingLogin = true
        refreshQueue.async {
            let url = GravdexMeta.launchAgentURL
            do {
                if enabled {
                    let installed = "/Applications/Gravdex.app/Contents/MacOS/Gravdex"
                    let bin = FileManager.default.isExecutableFile(atPath: installed) ? installed : Bundle.main.executablePath
                    guard let bin else { throw CocoaError(.fileNoSuchFile) }
                    let plist: [String: Any] = ["Label": GravdexMeta.launchAgentLabel, "ProgramArguments": [bin], "RunAtLoad": true, "KeepAlive": false]
                    try GravdexPaths.atomicWrite(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), to: url)
                } else if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                DispatchQueue.main.async {
                    if self.launchAtLogin != enabled { self.launchAtLogin = enabled }
                    self.updatingLogin = false
                }
            } catch {
                let actual = FileManager.default.fileExists(atPath: url.path)
                DispatchQueue.main.async {
                    if self.launchAtLogin != actual { self.launchAtLogin = actual }
                    self.updatingLogin = false
                    self.showToast("自启设置失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func refreshQuotaForce() {
        guard !refreshingQuota else { return }
        refreshingQuota = true
        showToast("正在同步官方配额…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let q = self.engine.refreshQuota(force: true)
            DispatchQueue.main.async {
                self.refreshingQuota = false
                if self.quota != q { self.quota = q }
                self.onMenuBarNeedsUpdate?()
                self.showToast(q.available ? "官方配额已刷新" : "刷新失败：\(q.reason ?? "请稍后重试")")
            }
        }
    }

    func resetCodexEngine() {
        guard !resetting else { return }
        resetting = true
        showToast("正在重载 Codex…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.engine.manageThreads(action: "reset")
                DispatchQueue.main.async {
                    self.refreshLocalState()
                    self.resetting = false
                    self.showToast("Codex 引擎已热重载")
                }
            } catch {
                DispatchQueue.main.async { self.resetting = false; self.showToast("重载失败：\(error.localizedDescription)") }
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
        guard cancelling.insert(jobId).inserted else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try self?.engine.cancelTask(jobId: jobId)
                DispatchQueue.main.async {
                    self?.refreshLocalState()
                    self?.cancelling.remove(jobId)
                    self?.showToast("已请求中断任务")
                }
            } catch {
                DispatchQueue.main.async { self?.cancelling.remove(jobId); self?.showToast("中断失败：\(error.localizedDescription)") }
            }
        }
    }

    func selectAgy(_ agy: AgySession) {
        if let id = agy.binding_id ?? bindings.first(where: { $0.agy_conversation_id == agy.id })?.id {
            activeBindingId = id
            pairingAgyId = nil
        } else {
            pairingAgyId = agy.disabled || pairingAgyId == agy.id ? nil : agy.id
        }
    }

    func occupant(of thread: String, except agyId: String) -> SessionBinding? {
        bindings.first { $0.codex_thread_id == thread && $0.agy_conversation_id != agyId }
    }

    func connectWire(agy: AgySession, codex: CodexThreadInfo) {
        if let prior = occupant(of: codex.id, except: agy.id) {
            showToast("该 Codex 会话已被「\(agyTitle(for: prior))」占用，仅支持 1 对 1 连线，请先断开原连线。")
            return
        }
        if let bound = bindings.first(where: { $0.agy_conversation_id == agy.id }) {
            activeBindingId = bound.id
            pairingAgyId = nil
            return
        }
        if let project = agy.normCwd, let target = codex.normCwd, project != target {
            showToast("仅支持同项目连线。请选择「\(agy.project_name)」中的会话，或点击「+ 新建」。")
            return
        }
        let cwd = agy.workspace_path
        let model = codex.model.isEmpty ? runtime.defaultModel : codex.model
        let effort = codex.reasoning_effort.isEmpty ? runtime.defaultEffort : codex.reasoning_effort
        let choice = modelOptions.first { $0.id == model }?.selection(effort: effort, tier: runtime.serviceTier)
        let tier = choice?.tier ?? runtime.serviceTier
        editBindings({
            try $0.upsertBinding(agyId: agy.id, agyTitle: agy.title, codexId: codex.id, codexTitle: codex.name,
                                 cwd: cwd, model: model, effort: choice?.effort ?? effort, codexCwd: codex.cwd, serviceTier: tier)
        }) { wire in
            if self.activeBindingId != wire.id { self.activeBindingId = wire.id }
            if self.pairingAgyId == agy.id { self.pairingAgyId = nil }
            self.showToast("已建立连线：\(agy.title) ⇄ \(codex.name)")
        }
    }

    var currentWire: SessionBinding? { activeWires.first { $0.id == activeBindingId } ?? activeWires.first }

    func projectName(for wire: SessionBinding) -> String {
        agySessions.first { $0.id == wire.agy_conversation_id }?.project_name.nonempty ?? GravdexFmt.projectName(wire.cwd)
    }

    func agyTitle(for wire: SessionBinding) -> String {
        agySessions.first { $0.id == wire.agy_conversation_id }?.title.nonempty ?? wire.agy_title
    }

    func speedLabel(_ tier: String, model: String) -> String {
        CodexServiceTierOption.displayName(for: tier, options: modelOptions, modelId: model)
    }

    func configLabel(_ wire: SessionBinding) -> String {
        let model = wire.model ?? runtime.defaultModel
        let display = modelOptions.first { $0.id == model }?.display_name.nonempty ?? model
        return [display, wire.reasoning_effort ?? runtime.defaultEffort,
                speedLabel(wire.service_tier ?? runtime.serviceTier, model: model)].joined(separator: " · ")
    }

    func syncGemini(_ wire: SessionBinding) {
        editBindings({ try $0.syncBinding(id: wire.id) }) { outcome in
            self.showToast(outcome == .skipped ? "GEMINI.md 同步失败" : "GEMINI.md 已同步")
        }
    }

    func configure(_ wire: SessionBinding, model: CodexModelOption, effort: String?, tier: String?) {
        guard !savingConfiguration else { return }
        savingConfiguration = true
        let choice = model.selection(effort: effort, tier: tier)
        refreshQueue.async { [engine] in
            let result = Result { try engine.bindingStore.updateBindingConfig(id: wire.id, model: model.id, effort: choice.effort, serviceTier: choice.tier) }
            DispatchQueue.main.async {
                self.savingConfiguration = false
                switch result {
                case .success(let (updated, outcome)):
                    if let i = self.bindings.firstIndex(where: { $0.id == wire.id }) { self.bindings[i] = updated }
                    self.showToast(self.configLabel(updated) + (outcome == .skipped ? " · GEMINI.md 同步失败" : " · 已保存"))
                    self.refreshLocalState()
                case .failure(let error): self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func deleteBinding(_ id: String) {
        editBindings({ try $0.deleteBinding(id: id) }) {
            if self.activeBindingId == id { self.activeBindingId = nil }
            self.showToast("已断开连线")
        }
    }

    func toggleAgyDisabled(agyId: String, disabled: Bool) {
        editBindings({ try $0.setConversationDisabled(agyId: agyId, disabled: disabled) }) {
            self.showToast(disabled ? "已关闭该会话的 Codex 协作" : "已重新开启 Codex 协作")
        }
    }

    private func editBindings<T>(_ operation: @escaping (BindingStore) throws -> T, done: @escaping (T) -> Void) {
        refreshQueue.async { [engine] in
            let result = Result { try operation(engine.bindingStore) }
            DispatchQueue.main.async {
                switch result {
                case .success(let value):
                    done(value)
                    self.refreshLocalState()
                case .failure(let error):
                    self.refreshLocalState()
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func createCodexThread(name: String, cwd: String, connectTo agy: AgySession? = nil) {
        guard !creatingThread else { return }
        creatingThread = true
        showToast("正在创建 Codex 会话…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let th = try self.engine.createCodexThread(cwd: cwd, name: name)
                DispatchQueue.main.async {
                    self.creatingThread = false
                    self.refreshTopology(force: true)
                    if let agy, self.pairingAgyId == agy.id { self.connectWire(agy: agy, codex: th) }
                    self.showToast("已创建 Codex 会话「\(th.name)」")
                }
            } catch {
                DispatchQueue.main.async { self.creatingThread = false; self.showToast("创建失败：\(error.localizedDescription)") }
            }
        }
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String, sent: @escaping () -> Void) {
        guard !isSendingMessage else { return }
        isSendingMessage = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.engine.sendDirectMessage(bindingId: bindingId, prompt: prompt, sandbox: sandbox)
                DispatchQueue.main.async {
                    self.refreshLocalState()
                    self.isSendingMessage = false
                    sent()
                    self.showToast("消息已发送到 Codex")
                }
            } catch {
                DispatchQueue.main.async { self.isSendingMessage = false; self.showToast("发送失败：\(error.localizedDescription)") }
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
        if toastMessage != message { toastMessage = message }
        let task = DispatchWorkItem { [weak self] in self?.toastMessage = nil }
        toastTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: task)
    }
}

// MARK: - Root Standalone Window View (Frosted Graphite 4-Tab Interface)

struct GravdexRootView: View {
    @ObservedObject var vm: GravdexViewModel
    @ViewState private var logSearch = ""
    @Environment(\.colorScheme) private var sysScheme

    private var isDark: Bool {
        if vm.appearanceMode == "light" { return false }
        if vm.appearanceMode == "dark" { return true }
        return sysScheme == .dark
    }
    fileprivate var palette: GravdexPalette { GravdexPalette(isDark: isDark) }

    var body: some View {
        ZStack(alignment: .bottom) {
            palette.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Group {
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
                        case .overview: ScrollView { overviewView }
                        case .topology: TopologyStudioView(vm: vm, palette: palette)
                        case .jobs: JobsPane(vm: vm, palette: palette)
                        case .runtime: ScrollView { runtimeView }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 1200)
                    .frame(maxWidth: .infinity)
                }
            }

            ZStack { if let toast = vm.toastMessage {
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
            } }.allowsHitTesting(false).animation(.easeOut(duration: 0.2), value: vm.toastMessage)
        }
        .preferredColorScheme(isDark ? .dark : .light)
    }

    // MARK: - Unified Frosted Graphite Topbar & Tabs

    private var topBar: some View {
        VStack(spacing: 0) {
            // Room for macOS traffic lights when fullSizeContentView is enabled
            HStack(spacing: 10) {
                Spacer().frame(width: vm.fullScreen ? 0 : 66)
                GravdexLogoMark(size: 24)
                Text("Gravdex")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(palette.text)
                if !vm.runningJobs.isEmpty {
                    StatusPill(text: "\(vm.runningJobs.count) 运行中", color: palette.warn, dot: true)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: "纯 Swift 单进程 · MCP 就绪", color: palette.ok, dot: true)
                } else {
                    StatusPill(text: "MCP 端口未监听", color: palette.err, dot: true)
                }

                Spacer()

                Button("重载 Codex") { vm.resetCodexEngine() }.disabled(vm.resetting)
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
            .background(TitleDragArea())

            Rectangle().fill(palette.border).frame(height: 1)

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
                Text("v\(GravdexMeta.version) · PID \(String(vm.runtime.appPid)) · \(String(format: "%.1f", vm.runtime.appRssMb)) MB")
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
                if let wire = vm.currentWire {
                    Label(vm.projectName(for: wire), systemImage: "folder.fill")
                        .font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.muted)
                        .lineLimit(1).padding(.horizontal, 7).padding(.vertical, 3).background(Capsule().fill(palette.surfaceElevated))
                    if vm.agyTitle(for: wire) != vm.projectName(for: wire) {
                        Text(vm.agyTitle(for: wire)).font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(palette.text).lineLimit(1)
                    }
                    Image(systemName: "arrow.right").font(.caption2).foregroundColor(palette.muted)
                    Text(wire.codex_title).font(.system(size: 12.5, weight: .medium)).foregroundColor(palette.text).lineLimit(1)
                    Text(vm.configLabel(wire)).font(.system(size: 11, design: .monospaced))
                        .foregroundColor(palette.muted).lineLimit(1).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(palette.surfaceSoft)).help(vm.configLabel(wire))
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
                    ParticleOrbView(phase: phase, size: 44, palette: palette, isVisible: vm.isMainWindowVisible)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(heroHeadline(job: heroJob)).lineLimit(1)
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(palette.text)
                            StatusPill(
                                text: heroPhaseLabel(job: heroJob),
                                color: isRunning ? palette.accent : (heroJob?.status == "completed" ? palette.ok : (heroJob == nil ? palette.muted : palette.err))
                            )
                            Spacer()
                            Text("\(heroJob?.model ?? vm.runtime.defaultModel) · \(heroJob?.reasoning_effort ?? vm.runtime.defaultEffort) · \(vm.speedLabel(vm.runtime.serviceTier, model: vm.runtime.defaultModel))")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(palette.muted)
                        }
                        Text(GravdexFmt.plainPreview(heroJob?.progress_note ?? "全进程心跳正常，Antigravity 与 Codex 随时待命协作"))
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                            .lineLimit(1)
                    }
                }

                DottedProgressBar(
                    progress: isRunning ? min(0.84, 0.24 + Double((heroJob?.steps.count ?? 0)) * 0.1) : 1.0,
                    isCompleted: !isRunning && heroJob?.status == "completed",
                    isIdle: heroJob == nil,
                    palette: palette, isFailed: heroJob?.orbPhase == .failed
                )

                if let steps = heroJob?.steps.suffix(4), !steps.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(Array(steps)) { st in
                            let isLastActive = isRunning && st.id == steps.last?.id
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

                Rectangle().fill(palette.border).frame(height: 1)
                HStack {
                    Text("累计调用 \(vm.stats.totalCalls) · 今日 \(vm.stats.todayCalls) · 平均耗时 \(GravdexFmt.duration(vm.stats.avgDurationMs))")
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.subtle)
                    Spacer()
                    if isRunning, let jid = heroJob?.job_id {
                        Button("中断任务") { vm.cancelJob(jid) }.disabled(vm.cancelling.contains(jid))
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
                    if let quota = vm.quota {
                        if quota.available {
                            StatusPill(text: (quota.plan_type?.uppercased() ?? "PRO") + " · 官方 RPC 实时同步", color: palette.ok)
                        } else {
                            let reason = quota.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            let shortReason = reason.isEmpty ? "暂无额度" : String(reason.prefix(24)) + (reason.count > 24 ? "…" : "")
                            StatusPill(text: "同步异常 · " + shortReason, color: palette.warn).help(reason)
                        }
                    } else {
                        StatusPill(text: "同步中…", color: palette.muted)
                    }
                    Button("刷新额度") { vm.refreshQuotaForce() }.disabled(vm.refreshingQuota)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                QuotaCards(quota: vm.quota, palette: palette, compact: false, windowCard: quotaCard)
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
                    Text("缓存命中率 \(Int(round(min(1, max(0, vm.stats.cacheHitRate)) * 100)))%")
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
                    Text("Gravdex · PID \(String(vm.runtime.appPid))")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                    let cxText = vm.runtime.codexState == "running" ? "Codex 运行中" : (vm.runtime.codexState == "exited" ? "Codex 异常" : "Codex 按需待命")
                    Text(cxText)
                        .font(.system(size: 11))
                        .foregroundColor(palette.ok)
                }
                .contentShape(Rectangle())
                .onTapGesture { vm.activeTab = .runtime }
            }

            .fixedSize(horizontal: false, vertical: true)

            // 5. 7:5 Bento Grid (7-Day Chart + Model Dist + Protocol Health)
            HStack(alignment: .top, spacing: 12) {
                TrendBarChartView(days: vm.stats.daily7d, mode: $vm.chartMode, palette: palette)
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
                                        Text(bucket.model).lineLimit(1)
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
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), alignment: .leading)], alignment: .leading, spacing: 4) {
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

    // MARK: - Tab 4: Host, MCP Process & Live Diagnostic Logs

    private var runtimeView: some View {
        let rt = vm.runtime
        let filteredLogs = rt.logs.filter { l in
            if !logSearch.isEmpty && !l.message.localizedCaseInsensitiveContains(logSearch) && !l.source.localizedCaseInsensitiveContains(logSearch) { return false }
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
                        Text("Gravdex 内置 MCP 服务端").lineLimit(1)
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
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

                // Card 2: Official codex app-server Child Engine
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        StatusPill(text: "Codex 引擎", color: palette.ok)
                        Text("codex app-server").lineLimit(1)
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
                        Button("重启 Codex 引擎") { vm.resetCodexEngine() }.disabled(vm.resetting)
                            .buttonStyle(.bordered)
                            .tint(palette.err)
                            .controlSize(.small)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
            }
            .fixedSize(horizontal: false, vertical: true)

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
                            Button("中断释放锁") { vm.cancelJob(w.ownerId) }.disabled(vm.cancelling.contains(w.ownerId))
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
                    TextField("搜索日志", text: $logSearch).frame(maxWidth: 150)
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
                    }.disabled(filteredLogs.isEmpty)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("清空") { vm.clearLogs() }.disabled(rt.logs.isEmpty)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                ScrollViewReader { proxy in ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if filteredLogs.isEmpty {
                            Text(rt.logs.isEmpty ? "暂无诊断日志" : "无匹配日志").font(.system(size: 12)).foregroundColor(palette.subtle)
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
                .onAppear { if let id = filteredLogs.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                .onChange(of: filteredLogs.last?.id) { if let id = $0 { proxy.scrollTo(id, anchor: .bottom) } } }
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
            return "\(heroPhaseLabel(job: j)) (\(GravdexFmt.duration(j.elapsed_ms)))"
        }
        return j.status == "completed" ? "最近任务已完成 (\(GravdexFmt.duration(j.elapsed_ms)))" : "最近任务异常 (\(GravdexFmt.jobStatusLabel(j.status)))"
    }

    private func heroPhaseLabel(job: JobRecord?) -> String {
        guard let j = job else { return "空闲" }
        if j.status == "running" {
            switch j.orbPhase {
            case .coding: return "编辑文件"
            case .executing: return "运行命令"
            case .waiting: return "等待响应"
            case .connecting: return "正在连接"
            default: return "深度思考"
            }
        }
        return GravdexFmt.jobStatusLabel(j.status)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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


}

private protocol HealthRowProviding {
    var palette: GravdexPalette { get }
}

private extension HealthRowProviding {
    func healthRow(_ key: String, _ val: String) -> some View {
        HStack {
            Text(key).font(.system(size: 11.5)).foregroundColor(palette.subtle)
            Spacer()
            Text(val).textSelection(.enabled).font(.system(size: 11.5, design: .monospaced)).foregroundColor(palette.text).lineLimit(1).truncationMode(.middle)
        }
    }
}

extension GravdexRootView: HealthRowProviding {}

private struct JobsPane: View, HealthRowProviding {
    @ObservedObject var vm: GravdexViewModel
    let palette: GravdexPalette
    @ViewState private var jobSearch = ""

    var body: some View {
        let q = jobSearch.trimmingCharacters(in: .whitespaces).lowercased()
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
                TextField("搜索项目、模型或任务内容…", text: $jobSearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceSoft))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                    .overlay(alignment: .trailing) { if !jobSearch.isEmpty { Button("×") { jobSearch = "" }.buttonStyle(.plain).padding(.trailing, 6) } }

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
                        if filtered.isEmpty { Text("无匹配任务"); Button("重置筛选") { jobSearch = ""; vm.jobFilter = "all" } }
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
                                        text: GravdexFmt.jobStatusLabel(j.status),
                                        color: j.status == "running" ? palette.warn : (j.status == "completed" ? palette.ok : palette.err)
                                    )
                                }
                                Text(GravdexFmt.plainPreview(j.progress_note.isEmpty ? j.prompt_preview : j.progress_note))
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
                .frame(maxHeight: .infinity)
            }
            .padding(14)
            .frame(width: 320)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // Right Inspector Stage
            VStack(alignment: .leading, spacing: 12) {
                if let job = activeJob {
                    HStack(spacing: 13) {
                        ParticleOrbView(phase: job.orbPhase, size: 44, palette: palette, isVisible: vm.isMainWindowVisible)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(GravdexFmt.shortPath(job.cwd))
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(palette.text)
                                StatusPill(
                                    text: GravdexFmt.jobStatusLabel(job.status),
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
                            Button("中断任务") { vm.cancelJob(job.job_id) }.disabled(vm.cancelling.contains(job.job_id))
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

                    ScrollView(vm.jobDetailTab == "diff" ? [.horizontal, .vertical] : [.vertical]) {
                        LazyVStack(alignment: .leading, spacing: 8) {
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
                                if let error = job.error, !error.isEmpty { Text(error).foregroundColor(palette.err).padding(8).background(palette.err.opacity(0.1)).textSelection(.enabled) }
                                Text(job.summary_text.isEmpty ? (job.error == job.progress_note ? "" : job.progress_note) : job.summary_text)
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
                                                .foregroundColor(["A", "??"].contains(cf.status) ? palette.ok : (cf.status == "D" ? palette.err : palette.accent))
                                                .frame(width: 22)
                                            Text(cf.path).lineLimit(1).textSelection(.enabled).font(.system(size: 12, design: .monospaced)).foregroundColor(palette.text)
                                        }
                                    }
                                    Rectangle().fill(palette.border).frame(height: 1)
                                }
                                let diff = job.diff_stat.isEmpty ? (job.changed_files.isEmpty ? "本次任务无文件改动" : "共改动 \(job.changed_files.count) 个文件") : job.diff_stat
                                ForEach(Array(diff.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(line.hasPrefix("-") ? palette.err : (line.hasPrefix("+") || line.hasPrefix("??") ? palette.ok : palette.muted))
                                        .textSelection(.enabled)
                                }
                            } else {
                                healthRow("Job ID", job.job_id)
                                healthRow("Codex Thread", job.thread_id ?? "—")
                                healthRow("工作目录", job.cwd)
                                healthRow("请求权限", job.sandbox)
                                healthRow("实际权限", job.effective_sandbox ?? "未记录")
                                healthRow("开始时间", job.started_at_iso)
                                healthRow("服务层级", job.service_tier ?? "—")
                                healthRow("模型 / 思考", "\(job.model) / \(job.reasoning_effort)")
                                if let tok = job.token_usage {
                                    healthRow("推理输出 Token", String(tok.reasoning_output_tokens))
                                    healthRow("输入 / 缓存 / 输出", "\(tok.input_tokens) / \(tok.cached_input_tokens) / \(tok.output_tokens)")
                                }
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: .infinity)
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

}

// MARK: - Apple Frosted Glass Menu Bar Popover (SwiftUI + .ultraThinMaterial)

private extension View {
    func popoverCard(_ palette: GravdexPalette) -> some View {
        background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border, lineWidth: 1))
    }
}

enum SecondaryQuotaCard: Equatable {
    case window(String, QuotaWindow?)
    case resetCredits(Int)

    init(quota: QuotaPayload?) {
        if let window = quota?.secondary {
            self = .window(GravdexFmt.quotaWindowTitle(window, fallback: "周额度 (7 天)"), window)
        } else if let credits = quota?.reset_credits_available, credits > 0 {
            self = .resetCredits(credits)
        } else {
            let longPrimary = (quota?.primary?.window_minutes ?? 0) >= 1440
            self = .window(longPrimary ? "短期额度" : "周额度 (7 天)", nil)
        }
    }
}

private struct QuotaCards<WindowCard: View>: View {
    let quota: QuotaPayload?
    let palette: GravdexPalette
    let compact: Bool
    let windowCard: (String, QuotaWindow?) -> WindowCard

    var body: some View {
        HStack(spacing: compact ? 8 : 12) {
            let primary = quota?.primary
            windowCard(GravdexFmt.quotaWindowTitle(primary, fallback: "5 小时额度"), primary)
            switch SecondaryQuotaCard(quota: quota) {
            case let .window(title, window):
                windowCard(title, window)
            case let .resetCredits(credits):
                HStack(spacing: compact ? 9 : 13) {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: compact ? 28 : 30))
                        .foregroundColor(palette.ok)
                    VStack(alignment: .leading, spacing: compact ? 1 : 5) {
                        Text("额外重置额度").font(.system(size: compact ? 10 : 12)).foregroundColor(palette.muted)
                        Text("\(credits) 次可用").font(.system(size: compact ? 13 : 15.5, weight: .bold, design: .monospaced))
                            .foregroundColor(palette.text)
                        Text("官方重置次数").font(.system(size: compact ? 9.5 : 10.5)).foregroundColor(palette.muted)
                    }
                }
                .padding(compact ? 9 : 13)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(compact ? palette.surface : palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border, lineWidth: 1))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var vm: GravdexViewModel

    private var palette: GravdexPalette { GravdexPalette(isDark: vm.appearanceMode != "light") }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. Brand & Live Status Header
            HStack(spacing: 8) {
                GravdexLogoMark(size: 22)
                Text("Gravdex")
                    .font(.system(size: 14.5, weight: .bold))
                Spacer()
                if !vm.runningJobs.isEmpty {
                    StatusPill(text: "\(vm.runningJobs.count) 运行中", color: palette.warn, dot: true).padding(0.5)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: "MCP 运行健康", color: palette.ok, dot: true).padding(0.5)
                } else {
                    StatusPill(text: "端口异常", color: palette.err, dot: true).padding(0.5)
                }
            }

            // 2. Active Session Wire Card
            HStack(spacing: 8) {
                if let wire = vm.currentWire {
                    VStack(alignment: .leading, spacing: 3) {
                        if vm.projectName(for: wire) != vm.agyTitle(for: wire) {
                            Label(vm.projectName(for: wire), systemImage: "folder.fill")
                                .font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.muted)
                        }
                        Text("\(vm.agyTitle(for: wire)) → \(wire.codex_title)").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text(vm.configLabel(wire)).font(.system(size: 10, design: .monospaced))
                            .foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
                    }.help("\(vm.agyTitle(for: wire)) → \(wire.codex_title)")
                } else {
                    Text("尚未建立会话连线")
                        .font(.system(size: 12))
                        .foregroundColor(palette.muted)
                }
                Spacer()
                Button("连线画布") { vm.onOpenMainWindow?(.topology) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .popoverCard(palette)

            // 3. Dual Process Heartbeat Row
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MCP 服务（纯 Swift）").font(.system(size: 10, weight: .semibold)).foregroundColor(palette.muted)
                    Text("PID \(String(vm.runtime.appPid)) · \(String(format: "%.0f", vm.runtime.appRssMb)) MB")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("已运行 \(GravdexFmt.uptime(vm.runtime.appUptimeSec))")
                        .font(.system(size: 10.5)).foregroundColor(palette.muted)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .popoverCard(palette)

                VStack(alignment: .leading, spacing: 2) {
                    let running = vm.runtime.codexState == "running"
                    HStack(spacing: 4) {
                        Circle().fill(running ? palette.ok : palette.subtle).frame(width: 6, height: 6)
                        Text(running ? "Codex 引擎 · 运行中" : "Codex 引擎 · 待命")
                            .font(.system(size: 10, weight: .semibold)).foregroundColor(palette.muted)
                    }
                    Text(vm.runtime.defaultModel)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .help(vm.runtime.defaultModel)
                    Text("\(vm.runtime.defaultEffort) · \(vm.speedLabel(vm.runtime.serviceTier, model: vm.runtime.defaultModel))")
                        .font(.system(size: 10.5)).foregroundColor(palette.muted)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .popoverCard(palette)
            }

            // 4. Dual Official Quota Mini-Rings
            QuotaCards(quota: vm.quota, palette: palette, compact: true, windowCard: miniQuota)

            // 5. Running Job Interrupt Strip (only when busy)
            if let active = vm.runningJobs.first {
                HStack(spacing: 8) {
                    ParticleOrbView(phase: active.orbPhase, size: 22, palette: palette, isVisible: vm.isPopoverShown)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(GravdexFmt.projectName(active.cwd)) · \(GravdexFmt.duration(active.elapsed_ms))")
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Text(active.progress_note).font(.system(size: 10.5)).foregroundColor(palette.muted).lineLimit(1)
                    }
                    Spacer()
                    Button("中断") { vm.cancelJob(active.job_id) }.disabled(vm.cancelling.contains(active.job_id))
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.mini)
                }
                .padding(9)
                .popoverCard(palette)
            }

            // 6. Primary Open Window Button
            Button {
                vm.onOpenMainWindow?(.overview)
            } label: {
                Text("打开 Gravdex 主控制台")
                    .foregroundColor(.white)
                    .font(.system(size: 12.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)

            // 7. Quick Controls
            HStack(spacing: 6) {
                Button("刷新额度") { vm.refreshQuotaForce() }.disabled(vm.refreshingQuota).frame(maxWidth: .infinity)
                Button("重载 Codex") { vm.resetCodexEngine() }.disabled(vm.resetting).frame(maxWidth: .infinity)
                Button("退出 Gravdex") { vm.onQuitRequested?() }
                    .tint(.red)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if let error = vm.serverBindError { Text(error).font(.caption).foregroundColor(palette.warn) }
            if let toast = vm.toastMessage { Text(toast).font(.caption).foregroundColor(palette.text).allowsHitTesting(false) }

            // 8. Optional Quiet Toggles
            HStack(spacing: 14) {
                Toggle("完成通知", isOn: $vm.notifyEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onChange(of: vm.notifyEnabled) { on in
                        UserDefaults.standard.set(on, forKey: GravdexMeta.notifyPrefKey)
                        if on {
                            guard GravdexMeta.supportsUserNotifications else { vm.notifyEnabled = false; vm.showToast("请从 App 打开以启用通知"); return }
                            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                                if !granted {
                                    DispatchQueue.main.async {
                                        UserDefaults.standard.set(false, forKey: GravdexMeta.notifyPrefKey)
                                        vm.notifyEnabled = false
                                        vm.showToast("通知权限未开启")
                                    }
                                }
                            }
                        }
                    }
                Toggle("开机自启", isOn: Binding(get: { vm.launchAtLogin }, set: vm.setLaunchAtLogin))
                    .disabled(vm.updatingLogin)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                Spacer()
            }
        }
        .padding(14)
        .frame(width: 356)
        .foregroundColor(palette.text)
        .background(palette.bg.opacity(0.96))
        .preferredColorScheme(vm.appearanceMode == "light" ? .light : .dark)
    }

    private func miniQuota(_ title: String, _ win: QuotaWindow?) -> some View {
        HStack(spacing: 9) {
            QuotaRingGauge(remainingPercent: win?.remaining_percent ?? 0, size: 28, palette: palette)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 10)).foregroundColor(palette.muted)
                Text(win != nil ? "剩余 \(win!.remaining_percent)%" : "—")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                Text(GravdexFmt.resetCountdown(win?.resets_at))
                    .font(.system(size: 9.5)).foregroundColor(palette.muted).lineLimit(1)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .popoverCard(palette)
    }


}
