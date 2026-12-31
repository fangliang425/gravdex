// Gravdex — Pure SwiftUI ViewModel, 4-Tab Frosted Graphite Main Window & Menu Bar Popover

import AppKit
import SwiftUI
import UserNotifications

// MARK: - Reactive MainActor ViewModel

struct UIStateSnapshot {
    let stats: TelemetryStats
    let jobs: [JobRecord]
    let quota: QuotaPayload?
    var agyQuota: AgyQuotaPayload? = nil
    var codexQuotaLivePush: Bool = false
    var quotaSyncing: Bool = false
    let sampledProcess: Bool
    let runtime: RuntimeSnapshot
    let bindings: [SessionBinding]
    let sessions: [AgySession]
    let messages: [BridgeMessage]
    var pendingApprovals: [PendingApprovalRequest] = []
    var rotatingWires: Set<String> = []
    var syncedProjects: Set<String> = []
    var modelOptions: [CodexModelOption]? = nil
    var includesBindings: Bool = true
    var includesMessages: Bool = true
    var includesSyncedProjects: Bool = true
    var messageBindingId: String? = nil
}

@MainActor
enum PlainPreviewCache {
    private static let maxEntries = 256
    private static var cache: [String: String] = [:]

    static func preview(for input: String) -> String {
        guard !input.isEmpty else { return "" }
        if let hit = cache[input] { return hit }
        let rendered = GravdexFmt.plainPreview(input)
        if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[input] = rendered
        return rendered
    }

    static func reset() {
        cache.removeAll(keepingCapacity: false)
    }
}

@MainActor
enum DiffLinesCache {
    private static let maxEntries = 16
    private static var cache: [String: (raw: String, lines: [String])] = [:]

    static func lines(jobId: String, diff: String) -> [String] {
        if let hit = cache[jobId], hit.raw == diff { return hit.lines }
        let split = diff.components(separatedBy: "\n")
        if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[jobId] = (diff, split)
        return split
    }

    static func reset() {
        cache.removeAll(keepingCapacity: false)
    }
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
    @Published var activeTab: MainTab = .overview { didSet { updateTimer() } }
    @Published var appearanceMode: String = UserDefaults.standard.string(forKey: GravdexMeta.themePrefKey) ?? "dark"
    @Published var language: AppLanguage
    @Published var stats = TelemetryStats()
    @Published var jobs: [JobRecord] = [] { didSet { rebuildJobCaches() } }
    @Published var quota: QuotaPayload? = nil
    @Published var agyQuota: AgyQuotaPayload? = nil
    @Published private(set) var codexQuotaLivePush = false
    @Published private(set) var quotaSyncing = false
    @Published var runtime = RuntimeSnapshot()
    @Published var agySessions: [AgySession] = [] { didSet { rebuildSessionCaches(); trackAgyActivity() } }
    @Published var codexThreads: [CodexThreadInfo] = []
    @Published private(set) var modelOptions: [CodexModelOption] = [] { didSet { rebuildModelOptionCaches() } }
    @Published private(set) var syncedProjects = Set<String>()
    @Published private(set) var savingConfiguration = false
    @Published private(set) var rotatingWires = Set<String>()
    private var manualRotatingWires = Set<String>()
    private var engineRotatingWires = Set<String>()
    @Published var bindings: [SessionBinding] = [] { didSet { rebuildBindingCaches() } }
    @Published var bridgeMessages: [BridgeMessage] = [] {
        didSet { feedRevision &+= 1 }
    }
    @Published var pendingApprovals: [PendingApprovalRequest] = [] { didSet { updateTimer() } }
    @Published private(set) var resolvingApprovals = Set<String>()
    private(set) var feedRevision = 0
    @Published var wireEditor: WireEditor?
    @Published private(set) var takeovers: [WireTakeover] = []
    @Published var failedToReopen: String?
    var desktopWarning: String? {
        guard let name = failedToReopen else { return nil }
        return t("未确认 \(name) 已重开。如果没有打开，请手动打开。",
                 "Couldn’t confirm that \(name) reopened. If it’s closed, please open it manually.")
    }
    private let desktopLookup: @MainActor () -> CodexDesktop?
    private var restartTarget: CodexDesktop?
    var restartAppName: String { restartTarget?.name ?? "Codex" }
    var isRestartingDesktop: Bool { takeovers.contains { $0.phase.restarting } }
    @Published var pendingDisconnect: SessionBinding?
    @Published var conversationVisible = true
    var conversationDrafts: [String: String] = [:]
    var selectedWire: SessionBinding? { activeBindingId.flatMap { bindingsById[$0] } ?? bindings.first }
    var showsConversation: Bool { conversationVisible && selectedWire != nil }
    @Published var activeBindingId: String? = nil {
        didSet {
            guard oldValue != activeBindingId else { return }
            if composerSandbox != "read-only" { composerSandbox = "read-only" }
            if !bridgeMessages.isEmpty { bridgeMessages = [] }
            if !applyingSnapshot, let id = activeBindingId { loadConversation(id) }
            else if loadingConversation { loadingConversation = false }
        }
    }
    private var applyingSnapshot = false
    @Published private(set) var loadingConversation = false
    private var conversationRead: DispatchWorkItem?
    private let conversationQueue = DispatchQueue(label: "gravdex.ui.conversation", qos: .userInitiated)

    // Switching does not wait for the job list, quota and session catalogs.
    private func loadConversation(_ id: String) {
        conversationRead?.cancel()
        loadingConversation = true
        let work = DispatchWorkItem { [weak self, engine] in
            let rows = engine.bindingStore.listMessages(bindingId: id, limit: 1000)
            DispatchQueue.main.async {
                guard let self, self.activeBindingId == id, self.loadingConversation else { return }
                if self.bridgeMessages != rows { self.bridgeMessages = rows }
                self.loadingConversation = false
            }
        }
        conversationRead = work
        conversationQueue.async(execute: work)
    }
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

    // Pre-indexed O(1) caches rebuilt only when their source collections mutate.
    private(set) var runningJobs: [JobRecord] = []
    var foregroundJob: JobRecord? { runningJobs.first { $0.turn_id != nil } ?? runningJobs.first }

    func runningJob(for wire: SessionBinding) -> JobRecord? {
        let matches = runningJobs.lazy.filter { $0.binding_id == wire.id && ($0.thread_id.map(wire.ownsThread) ?? true) }
        return matches.first { $0.turn_id != nil } ?? matches.first
    }
    private var runningJobThreads = Set<String>()
    var runningThreadIds: Set<String> { runningJobThreads.union(runtime.activeThreadIds) }
    private(set) var activeWires: [SessionBinding] = []
    private(set) var bindingsById: [String: SessionBinding] = [:]
    private(set) var bindingsByAgyId: [String: SessionBinding] = [:]
    private(set) var bindingsByCodexId: [String: SessionBinding] = [:]
    private(set) var agySessionsById: [String: AgySession] = [:]
    private(set) var modelOptionsById: [String: CodexModelOption] = [:]

    var onMenuBarNeedsUpdate: (() -> Void)?
    var onOpenMainWindow: ((MainTab?) -> Void)?
    var onQuitRequested: (() -> Void)?
    var onLanguageChanged: ((AppLanguage) -> Void)?

    nonisolated private let engine: CodexEngine
    init(engine: CodexEngine = .shared, language: AppLanguage? = nil,
         desktopLookup: @escaping @MainActor () -> CodexDesktop? = { CodexDesktop.running() }) {
        self.engine = engine
        self.language = language ?? GravdexL10n.current
        self.desktopLookup = desktopLookup
    }

    private func rebuildJobCaches() {
        var running: [JobRecord] = []
        var threadIds = Set<String>()
        for job in jobs where job.status == "running" {
            running.append(job)
            if let tid = job.thread_id { threadIds.insert(tid) }
        }
        runningJobs = running
        runningJobThreads = threadIds
    }

    private func rebuildBindingCaches() {
        var active: [SessionBinding] = []
        var byId: [String: SessionBinding] = [:]
        var byAgy: [String: SessionBinding] = [:]
        var byCodex: [String: SessionBinding] = [:]
        byId.reserveCapacity(bindings.count)
        byAgy.reserveCapacity(bindings.count)
        byCodex.reserveCapacity(bindings.count)
        for wire in bindings {
            if wire.enabled { active.append(wire) }
            byId[wire.id] = wire
            if byAgy[wire.agy_conversation_id] == nil { byAgy[wire.agy_conversation_id] = wire }
            if byCodex[wire.codex_thread_id] == nil { byCodex[wire.codex_thread_id] = wire }
        }
        activeWires = active
        bindingsById = byId
        bindingsByAgyId = byAgy
        bindingsByCodexId = byCodex
    }

    private func rebuildSessionCaches() {
        var byId: [String: AgySession] = [:]
        byId.reserveCapacity(agySessions.count)
        for session in agySessions { byId[session.id] = session }
        agySessionsById = byId
    }

    private func rebuildModelOptionCaches() {
        var byId: [String: CodexModelOption] = [:]
        byId.reserveCapacity(modelOptions.count)
        for option in modelOptions { byId[option.id] = option }
        modelOptionsById = byId
    }

    func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    func toggleLanguage() {
        let next = language.toggled
        language = next
        GravdexL10n.setCurrent(next)
        onLanguageChanged?(next)
    }
    private var timer: Timer?
    private var toastTask: DispatchWorkItem?
    @Published var isMainWindowVisible = false { didSet { updateTimer(); if isMainWindowVisible && activeTab == .overview { scheduleAutoQuotaRefresh() } } }
    @Published var isPopoverShown = false { didSet { updateTimer(); if isPopoverShown { scheduleAutoQuotaRefresh() } } }
    @Published var fullScreen = false
    @Published var resetting = false
    @Published var cancelling = Set<String>()
    @Published var isSendingMessage = false
    private let refreshQueue = DispatchQueue(label: "gravdex.ui.refresh", qos: .userInitiated)
    private let wireQueue = DispatchQueue(label: "gravdex.ui.wires", qos: .userInitiated)
    private let approvalQueue = DispatchQueue(label: "gravdex.ui.approval", qos: .userInitiated)
    var scheduledRefreshInterval: TimeInterval? { timer?.timeInterval }
    private var observing = false
    private var isRefreshing = false
    private var needsRefresh = false
    private var needsFullRefresh = false
    private var lastRefresh = -Double.infinity
    private var reloadTopologyAfterFetch = false
    private var reloadTopologyShowToast = false
    private var lastSyncedRotatedCheck: Set<String> = []
    private var contextSettingsGen: [String: UInt64] = [:]
    private var agyActivityFingerprint: String? = nil
    private var lastAgyActivityMono: TimeInterval? = nil
    var isQuotaSurfaceVisible: Bool { isPopoverShown || (isMainWindowVisible && activeTab == .overview) }
    var refreshInterval: Double {
        if isPopoverShown || !runningJobs.isEmpty || !pendingApprovals.isEmpty || (isMainWindowVisible && activeTab == .runtime) {
            return 1
        }
        return isMainWindowVisible ? 5 : 60
    }

    func selectTab(_ tab: MainTab) {
        let changed = activeTab != tab
        if changed {
            NSApp?.keyWindow?.makeFirstResponder(nil)
            activeTab = tab
        }
        if tab == .overview && changed {
            scheduleAutoQuotaRefresh()
        } else if tab == .topology {
            if codexThreads.isEmpty {
                refreshTopology(force: false)
            } else if changed {
                refreshLocalState()
            }
        } else if tab == .runtime && changed {
            refreshLocalState()
        }
    }

    private func trackAgyActivity() {
        let fingerprint = agySessions.prefix(24).map { "\($0.id)|\($0.run_state)|\($0.update_time)" }.joined(separator: "\n")
        if let prev = agyActivityFingerprint {
            if prev != fingerprint {
                agyActivityFingerprint = fingerprint
                lastAgyActivityMono = QuotaClock.now()
            }
        } else if !agySessions.isEmpty {
            agyActivityFingerprint = fingerprint
        }
    }

    func scheduleAutoQuotaRefresh(force: Bool = false) {
        guard observing || force else { return }
        let visible = isQuotaSurfaceVisible
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let agyActivityMono = lastAgyActivityMono
        let agyFetchedEpoch = agyQuota?.fetched_at
        let hadAgyActivity: Bool
        if let act = agyActivityMono {
            if let fetched = agyFetchedEpoch {
                let age = max(0.0, Date().timeIntervalSince1970 - fetched)
                let fetchedMono = QuotaClock.now() - age
                hadAgyActivity = act > fetchedMono + 2.0
            } else {
                hadAgyActivity = true
            }
        } else {
            hadAgyActivity = false
        }
        let startedCodex = engine.refreshCodexQuotaIfNeeded(isVisible: visible, lowPowerMode: lowPower)
        let startedAgy = engine.agyQuotaService.refreshIfNeeded(
            isVisible: visible,
            lowPowerMode: lowPower,
            hadRecentActivity: hadAgyActivity,
            force: force
        )
        if (startedCodex || startedAgy) && !quotaSyncing {
            quotaSyncing = true
        }
    }

    func handleSystemWake() {
        refreshLocalState()
        scheduleAutoQuotaRefresh()
    }

    func startObserving() {
        refreshQueue.async { [weak self] in
            let enabled = FileManager.default.fileExists(atPath: GravdexMeta.launchAgentURL.path)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.launchAtLogin != enabled { self.launchAtLogin = enabled }
            }
        }
        startRefreshTimer()
        engine.onStateChanged = { [weak self] in
            DispatchQueue.main.async { self?.refreshLocalState() }
        }
        refreshLocalState()
        refreshTopology(force: false)
        // Hydrate cached quotas immediately and schedule adaptive background sync for both providers.
        if let cachedCodex = engine.getCachedQuota(), quota != cachedCodex { quota = cachedCodex }
        if let cachedAgy = engine.getCachedAgyQuota(), agyQuota != cachedAgy { agyQuota = cachedAgy }
        onMenuBarNeedsUpdate?()
        scheduleAutoQuotaRefresh()
    }

    func startRefreshTimer() {
        observing = true
        updateTimer()
    }

    private func updateTimer() {
        guard observing, timer?.timeInterval != refreshInterval else { return }
        timer?.invalidate()
        let interval = refreshInterval
        let next = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.observing else { return }
                let frequent = self.isPopoverShown || self.activeTab == .runtime || !self.runningJobs.isEmpty || !self.pendingApprovals.isEmpty
                if frequent || ProcessInfo.processInfo.systemUptime - self.lastRefresh >= 5 {
                    self.refreshLocalState(periodic: true)
                }
                self.scheduleAutoQuotaRefresh()
            }
        }
        next.tolerance = interval * 0.1
        timer = next
    }

    func stopObserving() {
        let saving = takeovers.filter { !$0.cancel() }
        for request in saving { request.finishSavingBeforeExit() }
        takeovers.removeAll()
        observing = false
        timer?.invalidate()
        timer = nil
        toastTask?.cancel()
        toastTask = nil
        engine.onStateChanged = nil
    }

    func refreshLocalState(periodic: Bool = false) {
        if isRefreshing {
            needsRefresh = true
            if !periodic { needsFullRefresh = true }
            return
        }
        isRefreshing = true
        lastRefresh = ProcessInfo.processInfo.systemUptime
        let uiVisible = isMainWindowVisible || isPopoverShown
        let onTopology = isMainWindowVisible && activeTab == .topology
        let sampleProcess = (isMainWindowVisible && activeTab == .runtime) || isPopoverShown
        let needsModels = modelOptions.isEmpty
        let includeBindings = !periodic || uiVisible
        let includeMessages = !periodic || (isMainWindowVisible && showsConversation)
        let includeSynced = !periodic || onTopology
        let requestedWire = activeBindingId
        refreshQueue.async { [weak self, engine] in
            let options = needsModels ? engine.listModelOptions(force: false) : nil
            let (stats, jobs) = engine.listMergedJobs(limit: 60)
            let doc = includeBindings ? engine.bindingStore.loadDocument() : nil
            let sessions = doc.map { engine.bindingStore.listAgySessions(document: $0) } ?? []
            let target = doc?.bindings.first { $0.id == requestedWire }?.id ?? doc?.bindings.first?.id
            let messages = includeMessages ? target.map { engine.bindingStore.listMessages(bindingId: $0, limit: 1000) } ?? [] : []
            let synced = (includeSynced ? doc.map { engine.bindingStore.syncedProjects($0) } : nil) ?? []
            let snapshot = UIStateSnapshot(
                stats: stats,
                jobs: jobs,
                quota: engine.getCachedQuota(),
                agyQuota: engine.getCachedAgyQuota(),
                codexQuotaLivePush: engine.isCodexQuotaLivePush(),
                quotaSyncing: engine.isQuotaSyncing(),
                sampledProcess: sampleProcess,
                runtime: engine.buildRuntimeSnapshot(sampleProcess: sampleProcess),
                bindings: doc?.bindings ?? [],
                sessions: sessions,
                messages: messages,
                pendingApprovals: engine.listPendingApprovals(),
                rotatingWires: engine.rotatingWireIds(),
                syncedProjects: synced,
                modelOptions: options,
                includesBindings: includeBindings,
                includesMessages: includeMessages,
                includesSyncedProjects: includeSynced,
                messageBindingId: target
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.apply(snapshot)
                self.isRefreshing = false
                if self.needsRefresh {
                    let full = self.needsFullRefresh
                    self.needsRefresh = false
                    self.needsFullRefresh = false
                    self.refreshLocalState(periodic: !full)
                }
            }
        }
    }

    func apply(_ snapshot: UIStateSnapshot) {
        applyingSnapshot = true
        defer { applyingSnapshot = false }
        if modelOptions.isEmpty, let loaded = snapshot.modelOptions, !loaded.isEmpty { modelOptions = loaded }
        if stats != snapshot.stats { stats = snapshot.stats }
        if jobs != snapshot.jobs { jobs = snapshot.jobs }
        if let sid = selectedJobId {
            if !jobs.contains(where: { $0.id == sid }) {
                let fallback = jobs.first?.id
                if selectedJobId != fallback { selectedJobId = fallback }
            }
        } else if let first = jobs.first {
            selectedJobId = first.id
        }
        if quota != snapshot.quota { quota = snapshot.quota }
        if agyQuota != snapshot.agyQuota { agyQuota = snapshot.agyQuota }
        if codexQuotaLivePush != snapshot.codexQuotaLivePush { codexQuotaLivePush = snapshot.codexQuotaLivePush }
        if quotaSyncing != snapshot.quotaSyncing { quotaSyncing = snapshot.quotaSyncing }
        var rt = snapshot.runtime
        if !snapshot.sampledProcess || !((isMainWindowVisible && activeTab == .runtime) || isPopoverShown) {
            rt.appUptimeSec = runtime.appUptimeSec
            rt.appRssMb = runtime.appRssMb
            rt.codexUptimeSec = runtime.codexUptimeSec
            rt.codexRssMb = runtime.codexRssMb
        }
        if runtime != rt { runtime = rt }
        if pendingApprovals != snapshot.pendingApprovals {
            pendingApprovals = snapshot.pendingApprovals
            let liveIds = Set(snapshot.pendingApprovals.map(\.id))
            if !resolvingApprovals.isEmpty { resolvingApprovals.formIntersection(liveIds) }
        }
        if engineRotatingWires != snapshot.rotatingWires {
            engineRotatingWires = snapshot.rotatingWires
            let combined = manualRotatingWires.union(engineRotatingWires)
            if rotatingWires != combined { rotatingWires = combined }
        }
        if snapshot.includesSyncedProjects && syncedProjects != snapshot.syncedProjects {
            syncedProjects = snapshot.syncedProjects
        }
        if snapshot.includesBindings {
            if bindings != snapshot.bindings {
                bindings = snapshot.bindings
                conversationDrafts = conversationDrafts.filter { bindingsById[$0.key] != nil }
                syncMissingRotatedThreadsIfNeeded()
            }
            if agySessions != snapshot.sessions { agySessions = snapshot.sessions }
            if let aid = activeBindingId {
                if bindingsById[aid] == nil {
                    let fallback = bindings.first?.id
                    if activeBindingId != fallback { activeBindingId = fallback }
                }
            } else if let first = bindings.first {
                activeBindingId = first.id
            }
            if let pid = pairingAgyId {
                if let existing = bindingsByAgyId[pid] {
                    if activeBindingId != existing.id { activeBindingId = existing.id }
                    self.pairingAgyId = nil
                } else if let sess = agySessionsById[pid] {
                    if sess.disabled { self.pairingAgyId = nil }
                } else if !agySessions.isEmpty {
                    self.pairingAgyId = nil
                }
            }
        }
        if snapshot.includesMessages {
            if let id = snapshot.messageBindingId, id != selectedWire?.id {
                if !loadingConversation, let target = selectedWire?.id { loadConversation(target) }
            } else if !loadingConversation {
                if bridgeMessages != snapshot.messages { bridgeMessages = snapshot.messages }
            }
        }
        updateTimer()
        onMenuBarNeedsUpdate?()
    }

    private func syncMissingRotatedThreadsIfNeeded() {
        guard !codexThreads.isEmpty else { return }
        let known = Set(codexThreads.map(\.id))
        let missing = Set(bindings.compactMap { w -> String? in
            guard w.enabled, !manualRotatingWires.contains(w.id), !known.contains(w.codex_thread_id) else { return nil }
            return w.codex_thread_id
        })
        guard !missing.isEmpty else {
            lastSyncedRotatedCheck.removeAll()
            return
        }
        if loadingTopology {
            reloadTopologyAfterFetch = true
            return
        }
        guard !missing.isSubset(of: lastSyncedRotatedCheck) else { return }
        lastSyncedRotatedCheck.formUnion(missing)
        refreshTopology(force: true, showToast: false)
    }

    func refreshTopology(force: Bool, showToast: Bool = true) {
        guard !loadingTopology else {
            if force {
                reloadTopologyAfterFetch = true
                if showToast { reloadTopologyShowToast = true }
            }
            return
        }
        loadingTopology = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let threads = self.engine.listCodexThreads(limit: 100, force: force)
            let liveOptions = self.engine.listModelOptions(force: force, preferLive: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !liveOptions.isEmpty && self.modelOptions != liveOptions { self.modelOptions = liveOptions }
                // Avoid wiping a populated thread list with an empty array on transient RPC failure,
                // or flashing stale pre-rotation threads when a newer reload is already queued.
                let skipStaleOverwrite = self.reloadTopologyAfterFetch && !self.codexThreads.isEmpty
                if !skipStaleOverwrite && (!threads.isEmpty || self.codexThreads.isEmpty || self.bindings.isEmpty) {
                    if self.codexThreads != threads { self.codexThreads = threads }
                }
                let known = Set(self.codexThreads.map(\.id))
                self.lastSyncedRotatedCheck.subtract(known)
                self.refreshLocalState()
                self.loadingTopology = false
                if force && showToast { self.showToast(self.t("已刷新 Antigravity 与 Codex 会话列表", "Refreshed Antigravity & Codex sessions")) }
                if self.reloadTopologyAfterFetch {
                    let nextToast = self.reloadTopologyShowToast
                    self.reloadTopologyAfterFetch = false
                    self.reloadTopologyShowToast = false
                    self.refreshTopology(force: true, showToast: nextToast)
                }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !updatingLogin else { return }
        updatingLogin = true
        refreshQueue.async { [weak self] in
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
                    guard let self else { return }
                    if self.launchAtLogin != enabled { self.launchAtLogin = enabled }
                    self.updatingLogin = false
                }
            } catch {
                let actual = FileManager.default.fileExists(atPath: url.path)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.launchAtLogin != actual { self.launchAtLogin = actual }
                    self.updatingLogin = false
                    self.showToast(self.t("自启设置失败：\(error.localizedDescription)", "Launch-at-login failed: \(error.localizedDescription)"))
                }
            }
        }
    }

    func resetCodexEngine() {
        guard !resetting else { return }
        resetting = true
        showToast(t("正在重载 Codex…", "Reloading Codex…"))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                _ = try self.engine.manageThreads(action: "reset")
                DispatchQueue.main.async {
                    self.refreshLocalState()
                    self.resetting = false
                    self.showToast(self.t("Codex 引擎已热重载", "Codex engine reloaded"))
                }
            } catch {
                DispatchQueue.main.async { self.resetting = false; self.showToast(self.t("重载失败：\(error.localizedDescription)", "Reload failed: \(error.localizedDescription)")) }
            }
        }
    }

    func closePersistentThread(_ tid: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, engine] in
            let result = Result { try engine.manageThreads(action: "close", threadId: tid) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshLocalState()
                switch result {
                case .success: self.showToast(self.t("已释放内存会话", "Released in-memory thread"))
                case .failure(let error): self.showToast(error.localizedDescription)
                }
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
                    self?.showToast(self?.t("已请求中断任务", "Cancel requested") ?? "")
                }
            } catch {
                DispatchQueue.main.async { self?.cancelling.remove(jobId); self?.showToast(self?.t("中断失败：\(error.localizedDescription)", "Cancel failed: \(error.localizedDescription)") ?? "") }
            }
        }
    }

    func selectAgy(_ agy: AgySession) {
        if let id = agy.binding_id ?? bindingsByAgyId[agy.id]?.id {
            activeBindingId = id
            pairingAgyId = nil
        } else {
            pairingAgyId = agy.disabled || pairingAgyId == agy.id ? nil : agy.id
        }
    }

    func binding(for id: String) -> SessionBinding? { bindingsById[id] }
    func binding(forAgy agyId: String) -> SessionBinding? { bindingsByAgyId[agyId] }
    func binding(forCodex codexId: String) -> SessionBinding? { bindingsByCodexId[codexId] }
    func agySession(for id: String) -> AgySession? { agySessionsById[id] }
    func modelOption(for id: String) -> CodexModelOption? { modelOptionsById[id] }

    func occupant(of thread: String, except agyId: String) -> SessionBinding? {
        if let b = bindingsByCodexId[thread], b.agy_conversation_id != agyId { return b }
        return nil
    }

    func connectWire(agy: AgySession, codex: CodexThreadInfo) {
        guard !takeovers.contains(where: { $0.pair.agy.id == agy.id || $0.pair.codex.id == codex.id }) else {
            showToast(t("该会话已在等待接管。可先取消等待，再重新选择。", "Already waiting for this session. Cancel the pending connection to choose again."))
            return
        }
        if agy.disabled {
            if pairingAgyId == agy.id { pairingAgyId = nil }
            showToast(t("该会话已停用，请先启用后再连线。", "This session is disabled. Enable it before wiring."))
            return
        }
        if let prior = occupant(of: codex.id, except: agy.id) {
            showToast(t(
                "该 Codex 会话已被「\(agyTitle(for: prior))」占用，仅支持 1 对 1 连线，请先断开原连线。",
                "This Codex thread is already wired to \"\(agyTitle(for: prior))\" (1-to-1 only). Disconnect it first."
            ))
            return
        }
        if let bound = bindingsByAgyId[agy.id] {
            activeBindingId = bound.id
            pairingAgyId = nil
            return
        }
        if let project = agy.normCwd, let target = codex.normCwd, project != target {
            showToast(t(
                "仅支持同项目连线。请选择「\(agy.project_name)」中的会话，或点击「+ 新建」。",
                "Same-project wiring only. Pick a thread in \"\(agy.project_name)\" or click \"+ New\"."
            ))
            return
        }
        wireEditor = .connect(WireProposal(agy: agy, codex: codex))
    }

    func saveRules(_ rules: WireRules, for editor: WireEditor) {
        guard wireEditor?.id == editor.id, rules.validationError(language) == nil,
              !takeovers.contains(where: { $0.id == editor.id }) else { return }
        switch editor {
        case .edit(let existing):
            wireEditor = nil
            editBindings({ try $0.updateRules(id: existing.id, rules: rules) }) { [weak self] updated in
                guard let self else { return }
                if let i = self.bindings.firstIndex(where: { $0.id == updated.id }) { self.bindings[i] = updated }
                self.showToast(self.t("协作规则已保存", "Collaboration rules saved"))
            }
        case .connect(let pair):
            let agy = pair.agy, codex = pair.codex
            guard agySession(for: agy.id)?.disabled != true, binding(forAgy: agy.id) == nil else {
                wireEditor = nil
                showToast(t("会话状态已改变，请重新选择。", "Session changed. Please select it again."))
                return
            }
            let model = codex.model.isEmpty ? runtime.defaultModel : codex.model
            let effort = codex.reasoning_effort.isEmpty ? runtime.defaultEffort : codex.reasoning_effort
            let choice = modelOptionsById[model]?.selection(effort: effort, tier: runtime.serviceTier)
            let request = WireTakeover(pair: pair, rules: rules, model: model, effort: choice?.effort ?? effort,
                                       tier: choice?.tier ?? runtime.serviceTier, permissionMode: .defaultMode)
            takeovers.append(request)
            attemptTakeover(request)
        }
    }

    func cancelTakeover(_ id: String) {
        guard let request = takeovers.first(where: { $0.id == id }), request.phase != .interrupting,
              !request.phase.restarting else { return }
        guard request.cancel() else {
            showToast(t("正在保存连线。", "Saving the connection."))
            return
        }
        removeTakeover(id)
    }

    private func removeTakeover(_ id: String) {
        takeovers.removeAll { $0.id == id }
        if wireEditor?.id == id { restartTarget = nil; wireEditor = nil }
    }

    func waitForTakeover(_ id: String) {
        guard let index = takeovers.firstIndex(where: { $0.id == id && $0.phase == .blocked }) else { return }
        beginWaiting(at: index)
        attemptTakeover(takeovers[index])
    }

    private func beginWaiting(at index: Int) {
        takeovers[index].phase = .waiting
        if wireEditor?.id == takeovers[index].id { wireEditor = nil }
        if pairingAgyId == takeovers[index].pair.agy.id { pairingAgyId = nil }
    }

    func retryTakeover(_ id: String) {
        guard let index = takeovers.firstIndex(where: { $0.id == id && $0.phase == .blocked }) else { return }
        takeovers[index].restartIssue = nil
        takeovers[index].phase = .checking
        attemptTakeover(takeovers[index])
    }

    func forceTakeover(_ id: String) {
        guard let index = takeovers.firstIndex(where: { $0.id == id && $0.phase == .blocked }),
              takeovers[index].turn != nil else { return }
        takeovers[index].phase = .interrupting
        attemptTakeover(takeovers[index])
    }

    private func attemptTakeover(_ request: WireTakeover) {
        Task { [weak self, engine] in
            let result = await request.attemptOffMain(using: engine)
            self?.finishTakeover(request, result)
        }
    }

    // Both the button and CLI can only present this confirmation. The user
    // must confirm in the app for the exact proposal they are looking at.
    @discardableResult
    func requestDesktopRestart() -> Bool {
        guard !isRestartingDesktop, let id = wireEditor?.id,
              let i = takeovers.firstIndex(where: { $0.id == id && $0.phase == .blocked && $0.conflict == .external }) else { return false }
        guard let target = desktopLookup() else {
            takeovers[i].restartIssue = .unknownApp
            return false
        }
        restartTarget = target
        takeovers[i].restartIssue = nil
        takeovers[i].phase = .confirmRestart
        return true
    }

    func dismissDesktopRestart(_ id: String) {
        guard let i = takeovers.firstIndex(where: { $0.id == id && $0.phase == .confirmRestart }) else { return }
        restartTarget = nil
        takeovers[i].phase = .blocked
    }

    func confirmDesktopRestart(_ id: String) {
        guard wireEditor?.id == id, let target = restartTarget,
              let i = takeovers.firstIndex(where: { $0.id == id && $0.phase == .confirmRestart && $0.conflict == .external }) else { return }
        takeovers[i].phase = .restarting(.verifying)
        let request = takeovers[i]
        Task { await restartDesktop(target, for: request) }
    }

    func stopWaitingForQuit(_ id: String) {
        guard let i = takeovers.firstIndex(where: { $0.id == id && $0.restartIssue == .slowQuit }) else { return }
        takeovers[i].restartIssue = .stoppedWaiting
    }

    private func quitDesktop(_ desktop: CodexDesktop, for id: String) async -> Bool {
        guard desktop.requestQuit() else {
            if let i = takeovers.firstIndex(where: { $0.id == id }) { takeovers[i].restartIssue = .quitRejected }
            return false
        }
        if await desktop.waitForExit(timeout: desktop.quitNotice) { return true }
        guard let i = takeovers.firstIndex(where: { $0.id == id }) else { return false }
        takeovers[i].restartIssue = .slowQuit
        // A save dialog can delay a normal quit. Keep watching the original app
        // without sending a second quit or acting on a replacement instance.
        let exited = await desktop.waitForExit(timeout: .seconds(100)) {
            self.takeovers.contains { $0.id == id && $0.restartIssue == .slowQuit }
        }
        guard let j = takeovers.firstIndex(where: { $0.id == id }), takeovers[j].restartIssue == .slowQuit else { return false }
        takeovers[j].restartIssue = exited ? nil : .stoppedWaiting
        return exited
    }

    private func restartDesktop(_ desktop: CodexDesktop, for request: WireTakeover) async {
        defer { restartTarget = nil }
        let id = request.id
        func step(_ phase: WireTakeover.RestartStep) {
            if let i = takeovers.firstIndex(where: { $0.id == id }) { takeovers[i].phase = .restarting(phase) }
        }
        // The owner may already have released this thread during confirmation.
        let initial = await request.attemptOffMain(using: engine)
        guard case .success(.occupied(.external)) = initial else {
            finishTakeover(request, initial)
            return
        }
        guard wireEditor?.id == id else {
            _ = request.cancel()
            removeTakeover(id)
            return
        }
        step(.quitting)
        guard await quitDesktop(desktop, for: id) else {
            if let i = takeovers.firstIndex(where: { $0.id == id }) {
                takeovers[i].phase = .blocked
            }
            return
        }
        step(.claiming)
        let claim = Task { [engine] in await request.claimAfterQuit(using: engine) }
        var result = await CodexDesktop.within(desktop.claimLimit) { await claim.value }
        if result == nil {
            claim.cancel()
            if request.cancel() {
                let message = t("接管超时，请重新连线。", "Connection timed out. Please try connecting again.")
                result = .failure(NSError(domain: "GravdexBinding", code: 504, userInfo: [NSLocalizedDescriptionKey: message]))
            }
        }
        // Once quit succeeds, reopen even after a failed save or a lost race.
        step(.reopening)
        let reopened = await CodexDesktop.within(desktop.openLimit) {
            do { try await desktop.reopen(); return true }
            catch { return false }
        }
        failedToReopen = reopened == true ? nil : desktop.name
        // If the disk commit had already begun at the deadline, its result wins.
        let final: Result<WireTakeover.Outcome, Error>
        if let result { final = result } else { final = await claim.value }
        if case .success(.occupied(.external)) = final, let i = takeovers.firstIndex(where: { $0.id == id }) {
            takeovers[i].restartIssue = .stillBusy
        }
        finishTakeover(request, final)
    }

    private func finishTakeover(_ request: WireTakeover, _ result: Result<WireTakeover.Outcome, Error>) {
        guard let i = takeovers.firstIndex(where: { $0.id == request.id }) else { return }
        switch result {
        case .success(.occupied(let conflict)):
            if takeovers[i].conflict != conflict { takeovers[i].conflict = conflict }
            if request.phase == .waiting || request.phase == .interrupting {
                if request.phase == .interrupting { beginWaiting(at: i) }
                // Chain one retry at a time. A cancelled or superseded request cannot restart.
                DispatchQueue.main.asyncAfter(deadline: .now() + (request.phase == .interrupting ? 0.25 : 2)) { [weak self] in
                    guard let next = self?.takeovers.first(where: { $0.id == request.id && $0.phase == .waiting }) else { return }
                    self?.attemptTakeover(next)
                }
            } else {
                takeovers[i].phase = .blocked
            }
        case .success(.connected(let wire)):
            removeTakeover(request.id)
            if request.phase != .waiting || activeBindingId == nil { activeBindingId = wire.id }
            if pairingAgyId == request.pair.agy.id { pairingAgyId = nil }
            if engine.ownsThread(wire.codex_thread_id) {
                showToast(t("已连线 · ", "Connected · ") + wire.codex_title + " · " + request.rules.title(language))
            } else {
                showToast(t("连线已保存，正在重新接管 · ", "Wire saved, reconnecting · ") + wire.codex_title)
            }
            refreshLocalState()
        case .failure(let error):
            removeTakeover(request.id)
            refreshLocalState()
            showToast(error.localizedDescription)
        }
    }

    var currentWire: SessionBinding? {
        if let id = activeBindingId, let found = bindingsById[id], found.enabled { return found }
        return activeWires.first
    }

    func projectName(for wire: SessionBinding) -> String {
        agySessionsById[wire.agy_conversation_id]?.project_name.nonempty ?? GravdexFmt.projectName(wire.cwd, lang: language)
    }

    func agyTitle(for wire: SessionBinding) -> String {
        agySessionsById[wire.agy_conversation_id]?.title.nonempty ?? wire.agy_title
    }

    func speedLabel(_ tier: String, model: String) -> String {
        let key = CodexServiceTierOption.canonicalID(tier)
        let option = modelOptionsById[model]?.service_tiers.first { CodexServiceTierOption.canonicalID($0.id) == key }
        return (option ?? CodexServiceTierOption(id: key, name: key, description: "")).label(lang: language)
    }

    func configLabel(_ wire: SessionBinding) -> String {
        let model = wire.model ?? runtime.defaultModel
        let display = modelOptionsById[model]?.display_name.nonempty ?? model
        return [display, wire.reasoning_effort ?? runtime.defaultEffort,
                speedLabel(wire.service_tier ?? runtime.serviceTier, model: model)].joined(separator: " · ")
    }

    func syncGemini(_ wire: SessionBinding) {
        editBindings({ try $0.syncBinding(id: wire.id) }) { [weak self] outcome in
            guard let self else { return }
            self.showToast(outcome == .skipped
                ? self.t("GEMINI.md 同步失败", "Failed to sync GEMINI.md")
                : self.t("GEMINI.md 已同步", "GEMINI.md synced"))
        }
    }

    func configure(_ wire: SessionBinding, model: CodexModelOption, effort: String?, tier: String?, permissionMode: CodexPermissionMode? = nil) {
        guard !savingConfiguration else { return }
        savingConfiguration = true
        let choice = model.selection(effort: effort, tier: tier)
        refreshQueue.async { [weak self, engine] in
            let result = Result {
                try engine.bindingStore.updateBindingConfig(
                    id: wire.id, model: model.id, effort: choice.effort,
                    serviceTier: choice.tier, permissionMode: permissionMode
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.savingConfiguration = false
                switch result {
                case .success(let (updated, outcome)):
                    if let i = self.bindings.firstIndex(where: { $0.id == wire.id }) { self.bindings[i] = updated }
                    let summary = permissionMode.map { $0.title(lang: self.language) } ?? self.configLabel(updated)
                    self.showToast(summary + (outcome == .skipped
                        ? self.t(" · GEMINI.md 同步失败", " · GEMINI.md sync failed")
                        : self.t(" · 已保存", " · Saved")))
                    self.refreshLocalState()
                case .failure(let error): self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func configurePermission(_ wire: SessionBinding, mode: CodexPermissionMode) {
        guard !savingConfiguration else { return }
        savingConfiguration = true
        if mode != .fullAccess && GravdexMeta.supportsUserNotifications {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                if settings.authorizationStatus == .notDetermined {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                }
            }
        }
        refreshQueue.async { [weak self, engine] in
            let result = Result {
                try engine.bindingStore.updateBindingConfig(
                    id: wire.id, model: wire.model, effort: wire.reasoning_effort,
                    serviceTier: wire.service_tier, permissionMode: mode
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.savingConfiguration = false
                switch result {
                case .success(let (updated, outcome)):
                    if let i = self.bindings.firstIndex(where: { $0.id == wire.id }) { self.bindings[i] = updated }
                    let suffix: String
                    if outcome == .skipped {
                        suffix = self.t(" · GEMINI.md 同步失败", " · GEMINI.md sync failed")
                    } else if self.runningJob(for: wire) != nil {
                        suffix = self.t(" · 已保存（下轮生效）", " · Saved (next turn)")
                    } else {
                        suffix = self.t(" · 已生效", " · Active")
                    }
                    self.showToast(mode.title(lang: self.language) + suffix)
                    self.refreshLocalState()
                case .failure(let error): self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func resolveApproval(_ request: PendingApprovalRequest, decision: ApprovalDecision) {
        guard !resolvingApprovals.contains(request.id) else { return }
        resolvingApprovals.insert(request.id)
        approvalQueue.async { [weak self, engine] in
            let resolved = engine.resolveApproval(id: request.id, decision: decision)
            DispatchQueue.main.async {
                guard let self else { return }
                self.resolvingApprovals.remove(request.id)
                self.pendingApprovals.removeAll { $0.id == request.id }
                if GravdexMeta.supportsUserNotifications {
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["gravdex-approval-\(request.id)"])
                }
                if resolved {
                    let msg: String
                    switch decision {
                    case .accept: msg = self.t("已允许本次操作", "Allowed once")
                    case .acceptForSession: msg = self.t("已允许本会话同类操作", "Allowed for session")
                    case .decline: msg = self.t("已拒绝该操作", "Declined action")
                    case .cancel: msg = self.t("已拒绝并中断回合", "Declined and aborted turn")
                    }
                    self.showToast(msg)
                } else {
                    self.showToast(self.t("该审批请求已失效或已被处理", "Approval request already expired or resolved"))
                }
                self.refreshLocalState()
            }
        }
    }

    func updateContextSettings(_ wire: SessionBinding, autoRotate: Bool? = nil, autoArchive: Bool? = nil, carryHandoff: Bool? = nil) {
        // Optimistically update the wire and serialize persistence on refreshQueue (never toggling
        // savingConfiguration, so rapid switch flips inside the popover never drop clicks or dismiss it).
        let gen = (contextSettingsGen[wire.id] ?? 0) &+ 1
        contextSettingsGen[wire.id] = gen
        if let i = bindings.firstIndex(where: { $0.id == wire.id }) {
            if let autoRotate { bindings[i].auto_rotate_context = autoRotate }
            if let autoArchive { bindings[i].auto_archive_rotated = autoArchive }
            if let carryHandoff { bindings[i].carry_handoff_summary = carryHandoff }
        }
        refreshQueue.async { [weak self, engine] in
            let result = Result {
                try engine.bindingStore.updateContextSettings(
                    id: wire.id, autoRotate: autoRotate, autoArchive: autoArchive, carryHandoff: carryHandoff
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                let isLatest = self.contextSettingsGen[wire.id] == gen
                switch result {
                case .success(let updated):
                    if isLatest, let i = self.bindings.firstIndex(where: { $0.id == wire.id }) {
                        self.bindings[i] = updated
                    }
                    if let autoRotate {
                        self.showToast(autoRotate
                            ? self.t("已开启自动无感轮换", "Auto context rotation enabled")
                            : self.t("已关闭自动无感轮换", "Auto context rotation disabled"))
                    } else if let autoArchive {
                        self.showToast(autoArchive
                            ? self.t("已开启自动归档旧线程", "Auto-archive retired threads enabled")
                            : self.t("已关闭自动归档旧线程", "Auto-archive retired threads disabled"))
                    } else if let carryHandoff {
                        self.showToast(carryHandoff
                            ? self.t("已开启携带精炼交接摘要", "Carry handoff summary enabled")
                            : self.t("已关闭携带精炼交接摘要", "Carry handoff summary disabled"))
                    }
                case .failure(let error):
                    self.showToast(error.localizedDescription)
                    if isLatest { self.refreshLocalState() }
                }
            }
        }
    }

    func rotateWireContext(_ wire: SessionBinding, carrySummary: Bool) {
        let id = wire.id
        guard !rotatingWires.contains(id) else { return }
        manualRotatingWires.insert(id)
        rotatingWires = manualRotatingWires.union(engineRotatingWires)
        wireQueue.async { [weak self, engine] in
            let result = Result {
                try engine.rotateWireContext(bindingId: id, carrySummary: carrySummary, archiveOld: nil, reason: "manual")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.manualRotatingWires.remove(id)
                self.rotatingWires = self.manualRotatingWires.union(self.engineRotatingWires)
                switch result {
                case .success(let rotated?):
                    if let i = self.bindings.firstIndex(where: { $0.id == id }) { self.bindings[i] = rotated.wire }
                    // Update resident thread snapshot immediately to avoid a 1-frame "Waiting for Codex" flash.
                    if !self.runtime.persistentThreads.contains(where: { $0.threadId == rotated.newThread.id }) {
                        self.runtime.persistentThreads.append(PersistentThreadMeta(
                            threadId: rotated.newThread.id,
                            model: rotated.newThread.model,
                            reasoningEffort: rotated.newThread.reasoning_effort,
                            cwd: rotated.newThread.cwd,
                            turnCount: 0
                        ))
                    }
                    if rotated.archivedOldThread {
                        self.codexThreads.removeAll { $0.id == rotated.previousThreadId }
                    }
                    if !self.codexThreads.contains(where: { $0.id == rotated.newThread.id }) {
                        self.codexThreads.insert(rotated.newThread, at: 0)
                    }
                    if self.loadingTopology {
                        self.reloadTopologyAfterFetch = true
                    }
                    let note = rotated.carriedHandoff
                        ? self.t("已无感换新上下文（第 \(rotated.wire.threadGeneration) 代 · 含交接摘要）", "Switched to fresh context (Gen #\(rotated.wire.threadGeneration) · with handoff)")
                        : self.t("已无感重置为空白上下文（第 \(rotated.wire.threadGeneration) 代）", "Reset to blank context (Gen #\(rotated.wire.threadGeneration))")
                    self.showToast(note)
                    self.refreshLocalState()
                case .success(nil):
                    break
                case .failure(let error):
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    func requestDisconnect(_ id: String) {
        pendingDisconnect = bindingsById[id]
    }

    func confirmDisconnect(_ wire: SessionBinding) {
        pendingDisconnect = nil
        let id = wire.id
        guard bindingsById[id]?.sameConnection(as: wire) == true else { return }
        editBindings({ [engine] _ in try engine.disconnectWire(wire) }) { [weak self] in
            guard let self else { return }
            self.conversationDrafts.removeValue(forKey: id)
            self.bindings.removeAll { $0.id == id }
            if self.activeBindingId == id { self.activeBindingId = nil }
            self.showToast(self.t("已断开连线并删除本次记录", "Disconnected and deleted this wire’s history"))
        }
    }

    func toggleAgyDisabled(agyId: String, disabled: Bool) {
        if disabled && pairingAgyId == agyId { pairingAgyId = nil }
        editBindings({ try $0.setConversationDisabled(agyId: agyId, disabled: disabled) }) { [weak self] in
            guard let self else { return }
            self.showToast(disabled
                ? self.t("已关闭该会话的 Codex 协作", "Disabled Codex for this session")
                : self.t("已重新开启 Codex 协作", "Re-enabled Codex for this session"))
        }
    }

    private func editBindings<T>(_ operation: @escaping (BindingStore) throws -> T, done: @escaping (T) -> Void) {
        wireQueue.async { [weak self, engine] in
            let result = Result { try operation(engine.bindingStore) }
            DispatchQueue.main.async {
                guard let self else { return }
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
        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        showToast(t("正在创建 Codex 会话…", "Creating Codex thread…"))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let th = try self.engine.createCodexThread(cwd: cleanCwd, name: name)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.creatingThread = false
                    self.refreshTopology(force: true, showToast: false)
                    if let agy, self.pairingAgyId == agy.id { self.connectWire(agy: agy, codex: th) }
                    else { self.showToast(self.t("已创建 Codex 会话「\(th.name)」", "Created Codex thread \"\(th.name)\"")) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.creatingThread = false
                    self.showToast(self.t("创建失败：\(error.localizedDescription)", "Creation failed: \(error.localizedDescription)"))
                }
            }
        }
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String, sent: @escaping () -> Void) {
        guard !isSendingMessage else { return }
        isSendingMessage = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                _ = try self.engine.sendDirectMessage(bindingId: bindingId, prompt: prompt, sandbox: sandbox)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.refreshLocalState()
                    self.isSendingMessage = false
                    sent()
                    self.showToast(self.t("消息已发送到 Codex", "Message sent to Codex"))
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isSendingMessage = false
                    self.showToast(self.t("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)"))
                }
            }
        }
    }

    func clearLogs() {
        engine.clearDiagLogs()
        refreshLocalState()
        showToast(t("运行日志已清空", "Diagnostic logs cleared"))
    }

    func toggleAppearance(currentlyDark: Bool? = nil) {
        let dark = currentlyDark ?? (appearanceMode != "light")
        appearanceMode = dark ? "light" : "dark"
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

private enum ActivePageKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isActiveGravdexPage: Bool {
        get { self[ActivePageKey.self] }
        set { self[ActivePageKey.self] = newValue }
    }
}

// Retain search and scroll state without rebuilding hidden pages on job updates.
private struct RetainedPage<Content: View>: View, Equatable {
    let active: Bool
    @ViewBuilder let content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { !lhs.active && !rhs.active }
    var body: some View { content() }
}

struct GravdexRootView: View {
    @ObservedObject var vm: GravdexViewModel
    @ViewState private var logSearch = ""
    @ViewState private var visited: Set<MainTab> = []
    @Environment(\.colorScheme) private var sysScheme

    private var isDark: Bool {
        if vm.appearanceMode == "light" { return false }
        if vm.appearanceMode == "dark" { return true }
        return sysScheme == .dark
    }
    fileprivate var palette: GravdexPalette { GravdexPalette(isDark: isDark) }
    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        ZStack(alignment: .bottom) {
            palette.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                if !vm.pendingApprovals.isEmpty {
                    ApprovalBannerStack(
                        requests: vm.pendingApprovals,
                        resolving: vm.resolvingApprovals,
                        palette: palette,
                        language: vm.language,
                        onDecide: { req, decision in vm.resolveApproval(req, decision: decision) }
                    )
                }
                if let warning = vm.desktopWarning {
                    HStack {
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundColor(palette.warn)
                        Spacer()
                        Button(t("知道了", "Dismiss")) { vm.failedToReopen = nil }
                    }.padding(.horizontal, 18).padding(.vertical, 8).background(palette.warn.opacity(0.08))
                }
                let waiting = vm.takeovers.filter { $0.phase == .waiting }
                if !waiting.isEmpty {
                    WaitingWires(vm: vm, requests: waiting, palette: palette)
                }
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let dock = min(440, max(320, (width * 0.32).rounded()))
                    let reserved = vm.showsConversation ? dock : 0
                    ZStack(alignment: .trailing) {
                        workspace(compact: width - reserved < 790)
                            .frame(width: max(0, width - reserved), height: geometry.size.height)
                            .frame(width: width, alignment: .leading)
                        if vm.showsConversation, let wire = vm.selectedWire {
                            ConversationDock(vm: vm, wire: wire, palette: palette)
                                .frame(width: dock)
                                .background(palette.surface)
                                .overlay(alignment: .leading) { Rectangle().fill(palette.borderStrong).frame(width: 1) }
                                .transition(.opacity)
                        }
                    }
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
        .alert(item: $vm.pendingDisconnect) { wire in
            let live = vm.bindingsById[wire.id] ?? wire
            let path = "\(live.cwd)/gravdex/\(live.id)/"
            let warning = (vm.runningJob(for: live) != nil || vm.runningThreadIds.contains(live.codex_thread_id))
                ? t("\n\n当前任务将继续，结束后会释放 Codex 会话。", "\n\nThe current task will finish before Codex releases the thread.") : ""
            return Alert(
                title: Text(t("断开连线并删除记录？", "Disconnect and delete history?")),
                message: Text("\(vm.agyTitle(for: live)) ↔ \(live.codex_title)\n\n" +
                    t("将永久删除下方目录，包括本次对话、任务、统计和连线设置。两端的原始会话会保留。",
                      "This permanently deletes the folder below, including this wire’s messages, tasks, statistics and settings. Both original sessions are kept.") +
                    "\n\n" + path + warning),
                primaryButton: .destructive(Text(t("断开并删除", "Disconnect and Delete"))) { vm.confirmDisconnect(live) },
                secondaryButton: .cancel(Text(t("取消", "Cancel"))))
        }
        .sheet(item: $vm.wireEditor) { editor in
            WireEditorFlow(vm: vm, editor: editor, palette: palette)
        }
        .onAppear { visited.insert(vm.activeTab) }
        .onChange(of: vm.activeTab) { visited.insert($0) }
        .preferredColorScheme(isDark ? .dark : .light)
    }

    private func workspace(compact: Bool) -> some View {
        VStack(spacing: 12) {
            if let error = vm.serverBindError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundColor(palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(11)
                    .background(RoundedRectangle(cornerRadius: 11).fill(palette.warn.opacity(0.14)))
            }
            ZStack {
                ForEach(MainTab.allCases) { tab in
                    let selected = vm.activeTab == tab
                    if selected || visited.contains(tab) {
                        RetainedPage(active: selected) {
                            switch tab {
                            case .overview: ScrollView { overviewView(compact: compact) }
                            case .topology: TopologyStudioView(vm: vm, palette: palette).equatable()
                            case .jobs: JobsPane(vm: vm, palette: palette, compact: compact)
                            case .runtime: ScrollView { runtimeView(compact: compact) }
                            }
                        }
                        .equatable()
                        .environment(\.isActiveGravdexPage, selected)
                        .opacity(selected ? 1 : 0)
                        .allowsHitTesting(selected)
                        .accessibilityHidden(!selected)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 1200)
        .frame(maxWidth: .infinity)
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
                if !vm.pendingApprovals.isEmpty {
                    StatusPill(text: t("待批准 \(vm.pendingApprovals.count)", "\(vm.pendingApprovals.count) Approval\(vm.pendingApprovals.count == 1 ? "" : "s")"), color: palette.warn, dot: true)
                } else if !vm.runningJobs.isEmpty {
                    StatusPill(text: t("\(vm.runningJobs.count) 运行中", "\(vm.runningJobs.count) Running"), color: palette.warn, dot: true)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: t("纯 Swift 单进程 · MCP 就绪", "Pure Swift · MCP Ready"), color: palette.ok, dot: true)
                } else {
                    StatusPill(text: t("MCP 端口未监听", "MCP Offline"), color: palette.err, dot: true)
                }

                Spacer()

                Button(t("重载 Codex", "Reload Codex")) { vm.resetCodexEngine() }.disabled(vm.resetting)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button {
                    vm.toggleLanguage()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                        Text(vm.language.toggleLabel)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(t("切换为 English", "Switch to 简体中文"))
                Button {
                    vm.toggleAppearance(currentlyDark: isDark)
                } label: {
                    Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(t("切换深浅主题", "Toggle dark/light theme"))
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
                        vm.selectTab(tab)
                    } label: {
                        HStack(spacing: 6) {
                            Text(tab.title(lang: vm.language))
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
                Button {
                    if vm.selectedWire == nil { vm.selectTab(.topology); return }
                    vm.conversationVisible.toggle()
                    if vm.conversationVisible { vm.refreshLocalState() }
                } label: {
                    Label(t("对话", "Chat"), systemImage: "sidebar.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(vm.showsConversation ? palette.accent : palette.muted)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7).fill(vm.showsConversation ? palette.accent.opacity(0.12) : palette.surfaceSoft))
                }
                .buttonStyle(.plain).keyboardShortcut("d", modifiers: [.command, .shift])
                .help(vm.selectedWire == nil ? t("先建立连线", "Connect a wire first") :
                    (vm.showsConversation ? t("收起对话", "Hide conversation") : t("展开对话", "Show conversation")))
            }
            .padding(.horizontal, 20)
        }
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1)
        }
    }

    // MARK: - Tab 1: Overview (Exact Codex Monitor Aesthetic)

    private func overviewView(compact: Bool) -> some View {
        let heroJob = vm.foregroundJob ?? vm.jobs.first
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
                    Button(t("管理连线 →", "Manage Wires →")) { vm.selectTab(.topology) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundColor(palette.accent)
                    Text(t("尚未建立 Antigravity ↔ Codex 会话连线，选择同项目会话并设置协作方式", "No Antigravity ↔ Codex wire yet — select a project pair and choose how to collaborate."))
                        .font(.system(size: 12.5))
                        .foregroundColor(palette.muted)
                    Spacer()
                    Button(t("去连线 →", "Wire Now →")) { vm.selectTab(.topology) }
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
                            let heroModel = heroJob?.model.nonempty ?? vm.runtime.defaultModel
                            let heroEffort = heroJob?.reasoning_effort.nonempty ?? vm.runtime.defaultEffort
                            let heroTier = heroJob?.service_tier?.nonempty ?? vm.runtime.serviceTier
                            Text("\(heroModel) · \(heroEffort) · \(vm.speedLabel(heroTier, model: heroModel))")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(palette.muted)
                        }
                        Text(PlainPreviewCache.preview(for: heroJob?.progress_note ?? t("全进程心跳正常，Antigravity 与 Codex 随时待命协作", "All systems nominal — Antigravity & Codex ready to collaborate")))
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
                    Text(t(
                        "累计调用 \(vm.stats.totalCalls) · 今日 \(vm.stats.todayCalls) · 平均耗时 \(GravdexFmt.duration(vm.stats.avgDurationMs))",
                        "Total \(vm.stats.totalCalls) · Today \(vm.stats.todayCalls) · Avg \(GravdexFmt.duration(vm.stats.avgDurationMs))"
                    ))
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.subtle)
                    Spacer()
                    if let job = heroJob, job.canCancel {
                        let jid = job.job_id
                        Button(t("中断任务", "Cancel")) { vm.cancelJob(jid) }.disabled(vm.cancelling.contains(jid))
                            .buttonStyle(.bordered)
                            .tint(palette.err)
                            .controlSize(.small)
                    }
                    if let jid = heroJob?.job_id {
                        Button(t("查看详情与 Diff →", "Details & Diff →")) {
                            vm.selectedJobId = jid
                            vm.selectTab(.jobs)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // 3. Unified Dual-Platform Quota Card (Antigravity + Codex, Auto-Synced)
            DualQuotaOverviewCard(
                agyQuota: vm.agyQuota,
                codexQuota: vm.quota,
                codexLivePush: vm.codexQuotaLivePush,
                syncing: vm.quotaSyncing,
                compact: compact,
                palette: palette,
                language: vm.language
            )

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 11), count: compact ? 2 : 4), spacing: 11) {
                kpiCard(title: t("调用次数（今日 / 累计）", "Calls (Today / Total)"), icon: "bolt.fill") {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(vm.stats.todayCalls)")
                            .font(.system(size: 21, weight: .bold, design: .monospaced))
                            .foregroundColor(palette.text)
                        Text("/ \(vm.stats.totalCalls)")
                            .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.muted)
                    }
                    Text(t("成功 \(vm.stats.successCount) · 失败 \(vm.stats.failedCount)", "\(vm.stats.successCount) passed · \(vm.stats.failedCount) failed"))
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: t("累计 Token", "Total Tokens"), icon: "cpu") {
                    Text(GravdexFmt.tokens(vm.stats.totalTokens))
                        .font(.system(size: 21, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                    TokenVialBar(
                        inputTokens: vm.stats.inputTokens,
                        cachedTokens: vm.stats.cachedInputTokens,
                        outputTokens: vm.stats.outputTokens,
                        palette: palette
                    )
                    Text(t(
                        "缓存命中率 \(Int(round(min(1, max(0, vm.stats.cacheHitRate)) * 100)))%",
                        "\(Int(round(min(1, max(0, vm.stats.cacheHitRate)) * 100)))% cache hit"
                    ))
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: t("平均耗时", "Avg Latency"), icon: "clock") {
                    Text(GravdexFmt.duration(vm.stats.avgDurationMs))
                        .font(.system(size: 21, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                    Text("P95 \(GravdexFmt.duration(vm.stats.p95DurationMs))")
                        .font(.system(size: 11))
                        .foregroundColor(palette.subtle)
                }

                kpiCard(title: t("宿主与进程（点击详查）", "Host & Process"), icon: "waveform.path.ecg") {
                    Text("Gravdex · PID \(String(vm.runtime.appPid))")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                    let cxText = vm.runtime.codexState == "running"
                        ? t("Codex 运行中", "Codex Running")
                        : (vm.runtime.codexState == "exited" ? t("Codex 异常", "Codex Exited") : t("Codex 按需待命", "Codex Standby"))
                    let cxColor = vm.runtime.codexState == "exited"
                        ? palette.err
                        : (vm.runtime.codexState == "running" ? palette.ok : palette.accent)
                    Text(cxText)
                        .font(.system(size: 11))
                        .foregroundColor(cxColor)
                }
                .contentShape(Rectangle())
                .onTapGesture { vm.selectTab(.runtime) }
            }

            .fixedSize(horizontal: false, vertical: true)

            // 5. 7:5 Bento Grid (7-Day Chart + Model Dist + Protocol Health)
            let cards = adaptiveCards(compact: compact)
            cards {
                TrendBarChartView(days: vm.stats.daily7d, mode: $vm.chartMode, palette: palette, language: vm.language)
                    .frame(maxWidth: .infinity)

                VStack(spacing: 12) {
                    // Model & Effort Distribution
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(t("模型与推理分布", "Models & Reasoning"), systemImage: "square.stack.3d.up.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.text)
                            Spacer()
                            Text(t("\(vm.stats.byModel.count) 个模型", "\(vm.stats.byModel.count) model\(vm.stats.byModel.count == 1 ? "" : "s")"))
                                .font(.system(size: 11))
                                .foregroundColor(palette.subtle)
                        }
                        let maxCalls = vm.stats.byModel.reduce(1) { max($0, $1.calls) }
                        if vm.stats.byModel.isEmpty {
                            Text(t("暂无调用统计", "No calls recorded yet")).font(.system(size: 12)).foregroundColor(palette.subtle)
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
                                                .frame(width: min(g.size.width, max(CGFloat(8), g.size.width * CGFloat(bucket.calls) / CGFloat(maxCalls))))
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
                            Label(t("官方协议与环境健康", "Official Protocol & Health"), systemImage: "checkmark.shield.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.text)
                            Spacer()
                            StatusPill(text: t("官方直连 · 零风控", "Direct Official · Zero Proxy"), color: palette.ok)
                        }
                        healthRow(t("运行时架构", "Runtime"), t("100% 纯 Swift 原生单进程", "100% Pure Swift Native"))
                        healthRow(t("MCP 端点", "MCP Endpoint"), vm.runtime.mcpEndpoint)
                        healthRow(t("底层协议", "Transport"), "codex app-server --stdio")
                        healthRow(t("工作区写锁", "Write Locks"), vm.runtime.activeWriters.isEmpty
                            ? t("无冲突 · 畅通", "Clear · Ready")
                            : t("\(vm.runtime.activeWriters.count) 个锁定中", "\(vm.runtime.activeWriters.count) active"))
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
                }
                .frame(width: compact ? nil : 420)
            }
        }
    }

    private func adaptiveCards(compact: Bool) -> AnyLayout {
        compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    }

    // MARK: - Tab 4: Host, MCP Process & Live Diagnostic Logs

    private func runtimeView(compact: Bool) -> some View {
        let rt = vm.runtime
        let q = FastTextSearch.Query(logSearch)
        let filteredLogs = rt.logs.filter { l in
            if vm.logFilter == "stderr" && l.source != "codex_stderr" { return false }
            if vm.logFilter == "lifecycle" && l.source == "codex_stderr" { return false }
            guard !q.isEmpty else { return true }
            return q.matches(l.message) || q.matches(l.source)
        }

        return VStack(spacing: 13) {
            let cards = adaptiveCards(compact: compact)
            cards {
                // Card 1: Pure Swift Gravdex Unified Process
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        StatusPill(text: t("纯 Swift 单进程", "Pure Swift"), color: palette.accent)
                        Text(t("Gravdex 内置 MCP 服务端", "Gravdex Built-in MCP Server")).lineLimit(1)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(palette.text)
                        Spacer()
                        StatusPill(text: rt.mcpListening ? t("运行健康", "Healthy") : t("未监听", "Offline"), color: rt.mcpListening ? palette.ok : palette.err, dot: true)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        metricBox(t("进程 PID", "PID"), "\(rt.appPid)")
                        metricBox(t("已运行", "Uptime"), GravdexFmt.uptime(rt.appUptimeSec))
                        metricBox(t("内存 RSS", "Memory RSS"), String(format: "%.1f MB", rt.appRssMb))
                    }
                    healthRow(t("MCP 端点", "MCP Endpoint"), rt.mcpEndpoint)
                    healthRow(t("已处理 MCP 请求", "MCP Requests"), t("\(rt.mcpRequestsServed) 次", "\(rt.mcpRequestsServed)"))
                    healthRow(t("生命周期", "Lifecycle"), t("随 Gravdex.app 启动与退出（退出前弹窗警告）", "Hosted in Gravdex.app (quit alert guard)"))
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

                // Card 2: Official codex app-server Child Engine
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        StatusPill(text: t("Codex 引擎", "Codex Engine"), color: palette.ok)
                        Text("codex app-server").lineLimit(1)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(palette.text)
                        Spacer()
                        StatusPill(
                            text: rt.codexState == "running" ? t("运行中", "Running") : (rt.codexState == "exited" ? t("异常退出", "Exited") : t("按需待命", "Standby")),
                            color: rt.codexState == "running" ? palette.ok : (rt.codexState == "exited" ? palette.err : palette.accent),
                            dot: true
                        )
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        metricBox(t("引擎 PID", "Engine PID"), rt.codexPid.map(String.init) ?? t("按需拉起", "On Demand"))
                        metricBox(t("引擎时长", "Uptime"), rt.codexPid != nil ? GravdexFmt.uptime(rt.codexUptimeSec) : "—")
                        metricBox(t("内存 RSS", "Memory RSS"), rt.codexRssMb.map { String(format: "%.1f MB", $0) } ?? "—")
                    }
                    healthRow(t("默认配置", "Defaults"), "\(rt.defaultModel) / \(rt.defaultEffort) / \(rt.serviceTier)")
                    healthRow(t("官方二进制", "Codex Binary"), rt.codexExe)
                    HStack {
                        Spacer()
                        Button(t("立即体检", "Refresh")) { vm.refreshLocalState() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button(t("重启 Codex 引擎", "Restart Codex")) { vm.resetCodexEngine() }.disabled(vm.resetting)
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
                    Label(t("工作区写锁与常驻会话", "Workspace Write Locks & Active Threads"), systemImage: "lock.shield.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Spacer()
                    Text(t("\(rt.persistentThreads.count) 个常驻内存会话", "\(rt.persistentThreads.count) resident thread\(rt.persistentThreads.count == 1 ? "" : "s")"))
                        .font(.system(size: 11.5)).foregroundColor(palette.subtle)
                }
                if rt.activeWriters.isEmpty {
                    HStack(spacing: 8) {
                        Circle().fill(palette.ok).frame(width: 7, height: 7)
                        Text(t("当前无活跃工作区写锁 — 所有仓库安全空闲，随时可写入", "No active workspace write locks — all repositories are idle and ready."))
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
                            Text(t(
                                "写入锁占用：\(w.cwd) (job \(w.ownerId) · 已运行 \(GravdexFmt.uptime(w.elapsedSec)))",
                                "Write lock: \(w.cwd) (job \(w.ownerId) · elapsed \(GravdexFmt.uptime(w.elapsedSec)))"
                            ))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(palette.warn)
                            Spacer()
                            if vm.runningJobs.contains(where: { $0.job_id == w.ownerId && $0.canCancel }) {
                                Button(t("中断释放锁", "Cancel & Unlock")) { vm.cancelJob(w.ownerId) }.disabled(vm.cancelling.contains(w.ownerId))
                                    .buttonStyle(.bordered)
                                    .tint(palette.err)
                                    .controlSize(.small)
                            }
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
                        Text(t(
                            "· \(GravdexFmt.shortPath(th.cwd)) (\(th.model) · \(th.turnCount) 轮)",
                            "· \(GravdexFmt.shortPath(th.cwd)) (\(th.model) · \(th.turnCount) turn\(th.turnCount == 1 ? "" : "s"))"
                        ))
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                        Spacer()
                        Button(t("复制 ID", "Copy ID")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(th.threadId, forType: .string)
                            vm.showToast(t("已复制 Thread ID", "Copied Thread ID"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        if vm.binding(forCodex: th.threadId) != nil {
                            Label(t("连线占用", "Held by wire"), systemImage: "lock.fill")
                                .font(.caption).foregroundColor(palette.accent)
                        } else {
                            Button(t("释放", "Release")) { vm.closePersistentThread(th.threadId) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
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
                    Label(compact ? t("日志", "Logs") : t("实时运行日志（stderr & 生命周期）", "Live Diagnostics (stderr & Lifecycle)"), systemImage: "terminal.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.text)
                    Spacer()
                    TextField(t("搜索日志", "Filter logs"), text: $logSearch).frame(maxWidth: 150)
                    Picker("", selection: $vm.logFilter) {
                        Text(t("全部", "All")).tag("all")
                        Text("stderr").tag("stderr")
                        Text(t("生命周期", "Lifecycle")).tag("lifecycle")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: compact ? 174 : 210)
                    Button(t("复制", "Copy")) {
                        let txt = filteredLogs.map { "[\($0.ts)] [\($0.source)] \($0.message)" }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(txt, forType: .string)
                        vm.showToast(t("已复制日志", "Copied logs"))
                    }.disabled(filteredLogs.isEmpty)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button(t("清空", "Clear")) { vm.clearLogs() }.disabled(rt.logs.isEmpty)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                ScrollViewReader { proxy in ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if filteredLogs.isEmpty {
                            Text(rt.logs.isEmpty ? t("暂无诊断日志", "No diagnostic logs yet") : t("无匹配日志", "No matching logs"))
                                .font(.system(size: 12)).foregroundColor(palette.subtle)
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
        guard let j = job else { return t("待命中 · 随时准备协作", "Standby · Ready to Collaborate") }
        if j.status == "running" {
            return "\(heroPhaseLabel(job: j)) (\(GravdexFmt.duration(j.elapsed_ms)))"
        }
        return j.status == "completed"
            ? t("最近任务已完成 (\(GravdexFmt.duration(j.elapsed_ms)))", "Last Task Completed (\(GravdexFmt.duration(j.elapsed_ms)))")
            : t("最近任务异常 (\(GravdexFmt.jobStatusLabel(j.status, lang: vm.language)))", "Last Task Issue (\(GravdexFmt.jobStatusLabel(j.status, lang: vm.language)))")
    }

    private func heroPhaseLabel(job: JobRecord?) -> String {
        guard let j = job else { return t("空闲", "Idle") }
        if j.status == "running" { return j.orbPhase.activityLabel(vm.language) }
        return GravdexFmt.jobStatusLabel(j.status, lang: vm.language)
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

// MARK: - Tab 3: Jobs & Diff Inspector

private struct JobsPane: View, HealthRowProviding {
    let vm: GravdexViewModel
    let palette: GravdexPalette
    let compact: Bool
    let jobs: [JobRecord]
    let selectedJobId: String?
    let filter: String
    let detail: String
    let language: AppLanguage
    let cancelling: Set<String>
    let visible, docked: Bool

    init(vm: GravdexViewModel, palette: GravdexPalette, compact: Bool) {
        self.vm = vm
        self.palette = palette
        self.compact = compact
        jobs = vm.jobs
        selectedJobId = vm.selectedJobId
        filter = vm.jobFilter
        detail = vm.jobDetailTab
        language = vm.language
        cancelling = vm.cancelling
        visible = vm.isMainWindowVisible
        docked = vm.showsConversation
    }

    @ViewState private var jobSearch = ""
    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        let q = FastTextSearch.Query(jobSearch)
        let filtered = jobs.filter { j in
            if filter == "running" && j.status != "running" { return false }
            if filter == "completed" && j.status != "completed" { return false }
            if filter == "failed" && (j.status == "running" || j.status == "completed") { return false }
            guard !q.isEmpty else { return true }
            return q.matches(j.job_id)
                || q.matches(j.cwd)
                || q.matches(j.model)
                || q.matches(j.prompt_preview)
                || q.matches(j.progress_note)
        }
        let activeJob = filtered.first(where: { $0.job_id == selectedJobId }) ?? filtered.first

        return HStack(alignment: .top, spacing: 12) {
            // Left Job Rail
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(t("任务流 (\(filtered.count))", "Jobs (\(filtered.count))"))
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(palette.text)
                    Spacer()
                    Button(t("刷新", "Refresh")) { vm.refreshLocalState() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                TextField(t("搜索项目、模型或任务内容…", "Search project, model, or prompt…"), text: $jobSearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceSoft))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                    .overlay(alignment: .trailing) { if !jobSearch.isEmpty { Button("×") { jobSearch = "" }.buttonStyle(.plain).padding(.trailing, 6) } }

                HStack(spacing: 5) {
                    ForEach([
                        ("all", t("全部", "All")),
                        ("running", t("运行中", "Running")),
                        ("completed", t("已完成", "Done")),
                        ("failed", t("异常", "Issues")),
                    ], id: \.0) { k, label in
                        Button(label) { vm.jobFilter = k }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(filter == k ? palette.text : palette.muted)
                            .lineLimit(1)
                            .padding(.horizontal, compact ? 5 : 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7).fill(filter == k ? palette.accent.opacity(0.18) : palette.surfaceSoft))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(filter == k ? palette.accent.opacity(0.5) : palette.border, lineWidth: 1))
                    }
                }

                ScrollView {
                    LazyVStack(spacing: 7) {
                        if filtered.isEmpty { Text(t("无匹配任务", "No matching jobs")); Button(t("重置筛选", "Reset Filters")) { jobSearch = ""; vm.jobFilter = "all" } }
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
                                        text: GravdexFmt.jobStatusLabel(j.status, lang: language),
                                        color: j.status == "running" ? palette.warn : (j.status == "completed" ? palette.ok : palette.err)
                                    )
                                }
                                Text(PlainPreviewCache.preview(for: j.progress_note.isEmpty ? j.prompt_preview : j.progress_note))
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
            .frame(width: compact ? 228 : (docked ? 266 : 320))
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // Right Inspector Stage
            VStack(alignment: .leading, spacing: 12) {
                if let job = activeJob {
                    HStack(spacing: 9) {
                        ParticleOrbView(phase: job.orbPhase, size: 44, palette: palette, isVisible: visible)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(GravdexFmt.shortPath(job.cwd)).lineLimit(1).truncationMode(.middle).help(job.cwd)
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(palette.text)
                                StatusPill(
                                    text: GravdexFmt.jobStatusLabel(job.status, lang: language),
                                    color: job.status == "running" ? palette.warn : (job.status == "completed" ? palette.ok : palette.err)
                                )
                                EffortSignalBars(effort: job.reasoning_effort, palette: palette).fixedSize()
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
                            Text(t("\(GravdexFmt.tokens(tok.total_tokens)) tok · 缓存命中 \(tok.cacheHitPercent)%", "\(GravdexFmt.tokens(tok.total_tokens)) tok · \(tok.cacheHitPercent)% cached"))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(palette.muted)
                                .fixedSize()
                        }
                    }

                    let controls = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                    controls {
                        HStack(spacing: 4) {
                            ForEach([
                                ("steps", t("实时步骤 (\(job.steps.count))", "Steps (\(job.steps.count))")),
                                ("summary", t("交付摘要", "Summary")),
                                ("diff", t("文件 Diff (\(job.changed_files.count))", "Diff (\(job.changed_files.count))")),
                                ("meta", t("元数据", "Metadata")),
                            ], id: \.0) { k, label in
                                Button(label) { vm.jobDetailTab = k }.lineLimit(1)
                                    .buttonStyle(.plain)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(detail == k ? palette.text : palette.muted)
                                    .padding(.horizontal, docked ? 6 : 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(detail == k ? palette.surfaceElevated : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(detail == k ? palette.border : Color.clear, lineWidth: 1))
                            }
                        }
                        HStack(spacing: 6) {
                            Spacer()
                            if job.canCancel {
                                Button(t("中断", "Cancel")) { vm.cancelJob(job.job_id) }.disabled(cancelling.contains(job.job_id))
                                    .buttonStyle(.bordered)
                                    .tint(palette.err)
                                    .controlSize(.small)
                            }
                            Button(t("复制摘要", "Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(job.summary_text.isEmpty ? job.progress_note : job.summary_text, forType: .string)
                                vm.showToast(t("已复制摘要", "Summary copied"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    ScrollView(detail == "diff" ? [.horizontal, .vertical] : [.vertical]) {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if detail == "steps" {
                                if job.steps.isEmpty {
                                    Text(t("暂无细粒度步骤记录", "No step events recorded")).font(.system(size: 12)).foregroundColor(palette.subtle)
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
                            } else if detail == "summary" {
                                if let error = job.error, !error.isEmpty { Text(error).foregroundColor(palette.err).padding(8).background(palette.err.opacity(0.1)).textSelection(.enabled) }
                                Text(job.summary_text.isEmpty ? (job.error == job.progress_note ? "" : job.progress_note) : job.summary_text)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(palette.text)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if detail == "diff" {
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
                                let diff = job.diff_stat.isEmpty
                                    ? (job.changed_files.isEmpty ? t("本次任务无文件改动", "No files changed in this task") : t("共改动 \(job.changed_files.count) 个文件", "\(job.changed_files.count) file\(job.changed_files.count == 1 ? "" : "s") changed"))
                                    : job.diff_stat
                                let diffLines = DiffLinesCache.lines(jobId: job.job_id, diff: diff)
                                ForEach(diffLines.indices, id: \.self) { idx in
                                    let line = diffLines[idx]
                                    Text(line).font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(line.hasPrefix("-") ? palette.err : (line.hasPrefix("+") || line.hasPrefix("??") ? palette.ok : palette.muted))
                                        .textSelection(.enabled)
                                }
                            } else {
                                healthRow("Job ID", job.job_id)
                                healthRow("Codex Thread", job.thread_id ?? "—")
                                healthRow(t("工作目录", "Workspace"), job.cwd)
                                healthRow(t("请求权限", "Requested Sandbox"), job.sandbox)
                                healthRow(t("实际权限", "Effective Sandbox"), job.effective_sandbox ?? t("未记录", "Not recorded"))
                                healthRow(t("开始时间", "Started At"), job.started_at_iso)
                                healthRow(t("服务层级", "Service Tier"), job.service_tier ?? "—")
                                healthRow(t("模型 / 思考", "Model / Effort"), "\(job.model) / \(job.reasoning_effort)")
                                if let tok = job.token_usage {
                                    healthRow(t("推理输出 Token", "Reasoning Tokens"), String(tok.reasoning_output_tokens))
                                    healthRow(t("输入 / 缓存 / 输出", "Input / Cached / Output"), "\(tok.input_tokens) / \(tok.cached_input_tokens) / \(tok.output_tokens)")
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
                    Text(t("暂无任务记录", "No job records yet")).font(.system(size: 13)).foregroundColor(palette.subtle).padding(24)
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

    init(quota: QuotaPayload?, lang: AppLanguage = GravdexL10n.current) {
        let weeklyFallback = GravdexL10n.text("周额度 (7 天)", "Weekly Limit (7d)", lang: lang)
        let shortFallback = GravdexL10n.text("短期额度", "Short-Term Limit", lang: lang)
        if let window = quota?.secondary {
            self = .window(GravdexFmt.quotaWindowTitle(window, fallback: weeklyFallback, lang: lang), window)
        } else if let credits = quota?.reset_credits_available, credits > 0 {
            self = .resetCredits(credits)
        } else {
            let longPrimary = (quota?.primary?.window_minutes ?? 0) >= 1440
            self = .window(longPrimary ? shortFallback : weeklyFallback, nil)
        }
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var vm: GravdexViewModel
    @Environment(\.colorScheme) private var sysScheme

    private var isDark: Bool {
        if vm.appearanceMode == "light" { return false }
        if vm.appearanceMode == "dark" { return true }
        return sysScheme == .dark
    }
    private var palette: GravdexPalette { GravdexPalette(isDark: isDark) }
    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 1. Brand & Live Status Header
            HStack(spacing: 8) {
                GravdexLogoMark(size: 22)
                Text("Gravdex")
                    .font(.system(size: 14.5, weight: .bold))
                Spacer()
                if !vm.pendingApprovals.isEmpty {
                    StatusPill(text: t("待批准 \(vm.pendingApprovals.count)", "Approve \(vm.pendingApprovals.count)"), color: palette.warn, dot: true).padding(0.5)
                } else if !vm.runningJobs.isEmpty {
                    StatusPill(text: t("\(vm.runningJobs.count) 运行中", "\(vm.runningJobs.count) Running"), color: palette.warn, dot: true).padding(0.5)
                } else if vm.runtime.mcpListening {
                    StatusPill(text: t("MCP 运行健康", "MCP Healthy"), color: palette.ok, dot: true).padding(0.5)
                } else {
                    StatusPill(text: t("端口异常", "Port Issue"), color: palette.err, dot: true).padding(0.5)
                }
            }

            // 1b. Pending Interactive Approval Card (highest priority when Codex asks)
            if !vm.pendingApprovals.isEmpty {
                PopoverApprovalCard(
                    requests: vm.pendingApprovals,
                    resolving: vm.resolvingApprovals,
                    palette: palette,
                    language: vm.language,
                    onDecide: { req, decision in vm.resolveApproval(req, decision: decision) }
                )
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
                    Text(t("尚未建立会话连线", "No active session wire"))
                        .font(.system(size: 12))
                        .foregroundColor(palette.muted)
                }
                Spacer()
                Button {
                    vm.onOpenMainWindow?(.topology)
                } label: {
                    HStack(spacing: 3.5) {
                        Text(t("连线画布", "Wiring")).lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(palette.accent.opacity(palette.isDark ? 0.14 : 0.10)))
                    .overlay(Capsule().strokeBorder(palette.accent.opacity(palette.isDark ? 0.30 : 0.22), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .popoverCard(palette)

            // 3. Dual Process Heartbeat Row
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("MCP 服务（纯 Swift）", "MCP Server (Swift)")).font(.system(size: 10, weight: .semibold)).foregroundColor(palette.muted)
                    Text("PID \(String(vm.runtime.appPid)) · \(String(format: "%.0f", vm.runtime.appRssMb)) MB")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text(t("已运行 \(GravdexFmt.uptime(vm.runtime.appUptimeSec))", "Up \(GravdexFmt.uptime(vm.runtime.appUptimeSec))"))
                        .font(.system(size: 10.5)).foregroundColor(palette.muted)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .popoverCard(palette)

                VStack(alignment: .leading, spacing: 2) {
                    let running = vm.runtime.codexState == "running"
                    let exited = vm.runtime.codexState == "exited"
                    HStack(spacing: 4) {
                        Circle().fill(exited ? palette.err : (running ? palette.ok : palette.subtle)).frame(width: 6, height: 6)
                        Text(exited
                             ? t("Codex 引擎 · 异常", "Codex · Exited")
                             : (running ? t("Codex 引擎 · 运行中", "Codex · Running") : t("Codex 引擎 · 待命", "Codex · Standby")))
                            .font(.system(size: 10, weight: .semibold)).foregroundColor(exited ? palette.err : palette.muted)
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

            // 4. Unified Dual-Platform Quota Panel (Antigravity + Codex, Auto-Synced)
            PopoverQuotaPanel(
                agyQuota: vm.agyQuota,
                codexQuota: vm.quota,
                codexLivePush: vm.codexQuotaLivePush,
                syncing: vm.quotaSyncing,
                palette: palette,
                language: vm.language
            )

            // 5. Running Job Interrupt Strip (only when busy)
            if let active = vm.foregroundJob {
                HStack(spacing: 8) {
                    ParticleOrbView(phase: active.orbPhase, size: 22, palette: palette, isVisible: vm.isPopoverShown)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(GravdexFmt.projectName(active.cwd, lang: vm.language)) · \(GravdexFmt.duration(active.elapsed_ms))")
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Text(active.progress_note).font(.system(size: 10.5)).foregroundColor(palette.muted).lineLimit(1)
                    }
                    Spacer()
                    if active.canCancel {
                        Button(t("中断", "Stop")) { vm.cancelJob(active.job_id) }.disabled(vm.cancelling.contains(active.job_id))
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .controlSize(.mini)
                    }
                }
                .padding(9)
                .popoverCard(palette)
            }

            // 6. Refined Primary CTA, Native Preferences & Utility Dock
            PopoverControlDeck(vm: vm, isDark: isDark, palette: palette)
        }
        .padding(14)
        .frame(width: 368)
        .foregroundColor(palette.text)
        .background(palette.bg.opacity(0.96))
        .preferredColorScheme(isDark ? .dark : .light)
    }
}
