import AppKit
import Combine
import Foundation
import os
import SwiftUI
import Testing
@testable import GravdexCore

private final class HookUserDefaults: UserDefaults {
    private let onStringForKey: (String) -> String?

    init(onStringForKey: @escaping (String) -> String?) {
        self.onStringForKey = onStringForKey
        super.init(suiteName: nil)!
    }

    override func string(forKey defaultName: String) -> String? {
        onStringForKey(defaultName)
    }
}

@Suite(.serialized)
struct UIAuditPerfTests {
    @MainActor
    private func isolatedModel(in dir: URL, language: AppLanguage = .zh, binary: String? = nil) -> (GravdexViewModel, BindingStore) {
        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations"),
            languageProvider: { language }
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("c"),
            binaryLookup: { binary },
            agyBinaryLookup: { nil }
        )
        return (GravdexViewModel(engine: engine, language: language), bindings)
    }

    // MARK: - L10n Thread-Safety & Cache Population Regression

    @Test func l10nColdCachePopulationAndConcurrentAccess() throws {
        struct ObserverBox: Sendable {
            var observed: AppLanguage?
            var notifyCount = 0
            var reentrantPersistTriggered = false
            var coldReadInNotify: AppLanguage?
            var reentrantMode: Int = 0 // 0=normal, 1=persisting re-enter once, 2=cold read in notify
        }

        let suiteName = "com.gravdex.test.l10n.\(UUID().uuidString)"
        let isolated = try #require(UserDefaults(suiteName: suiteName))
        let cache = LanguageCache()
        var stressTimedOut = false
        defer {
            if !stressTimedOut {
                isolated.removePersistentDomain(forName: suiteName)
            }
        }

        // Cold read populates cache without mutating UserDefaults.standard.
        cache.resetCache()
        let firstRead = cache.current
        #expect(firstRead == GravdexL10n.storedOrSystem())

        // Deterministic verification that `state` is never held across storedOrSystem(defaults:)
        // and that a stale cold read neither overwrites a concurrent setCurrent nor poisons cache after ABA resetCache().
        var hookCalls = 0
        let concurrentWriteHook = HookUserDefaults { key in
            guard key == GravdexMeta.languagePrefKey else { return nil }
            hookCalls += 1
            // Re-entering GravdexL10n while resolving would trap OSAllocatedUnfairLock if `state` were held.
            cache.setCurrent(.en, persist: false)
            _ = cache.current
            return "zh"
        }
        cache.resetCache()
        #expect(cache.current(defaults: concurrentWriteHook) == .en)
        #expect(cache.current == .en)
        #expect(hookCalls == 1)

        var abaCalls = 0
        let abaHook = HookUserDefaults { key in
            guard key == GravdexMeta.languagePrefKey else { return nil }
            abaCalls += 1
            if abaCalls == 1 {
                // Simulate setCurrent + resetCache racing with an in-flight cold read.
                cache.setCurrent(.en, persist: false)
                cache.resetCache()
                return "zh"
            }
            return "en"
        }
        cache.resetCache()
        _ = cache.current(defaults: abaHook)
        // Because generation changed mid-read, the stale "zh" must NOT have been cached.
        #expect(cache.current(defaults: abaHook) == .en)
        #expect(abaCalls == 2)

        // Concurrent persisting writers using isolated defaults must converge with memory == persisted defaults.
        // Use OS threads rather than non-overcommit GCD concurrent queues so synchronous waits never starve
        // low-core Swift Concurrency cooperative pools.
        let group = DispatchGroup()
        for worker in 0..<8 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                for step in 0..<8 {
                    let target: AppLanguage = ((worker + step) % 2 == 0) ? .en : .zh
                    cache.setCurrent(target, persist: true, defaults: isolated)
                    _ = cache.current(defaults: isolated)
                }
            }
        }
        let convergeOK = group.wait(timeout: .now() + 10) == .success
        #expect(convergeOK)
        if !convergeOK {
            stressTimedOut = true
            return
        }
        #expect(cache.current == GravdexL10n.storedOrSystem(defaults: isolated))

        // Sustained same-domain overlap: persisting writers, external UserDefaults mutations holding an
        // observer mutex while calling setCurrent, and continuous cold-read resetCache() loops must never AB-BA deadlock.
        let observerState = OSAllocatedUnfairLock<ObserverBox>(initialState: ObserverBox())
        let observerMutex = NSRecursiveLock()
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: isolated,
            queue: nil
        ) { _ in
            observerMutex.lock()
            defer { observerMutex.unlock() }
            let mode = observerState.withLock { $0.reentrantMode }
            if mode == 2 {
                cache.resetCache()
                let cold = cache.current(defaults: isolated)
                observerState.withLock {
                    $0.observed = cold
                    $0.coldReadInNotify = cold
                    $0.notifyCount += 1
                }
                return
            }
            let seen = cache.current(defaults: isolated)
            let shouldPersistReenter: Bool = observerState.withLock {
                $0.observed = seen
                $0.notifyCount += 1
                if mode == 1 && !$0.reentrantPersistTriggered {
                    $0.reentrantPersistTriggered = true
                    return true
                }
                return false
            }
            if shouldPersistReenter {
                cache.setCurrent(seen.toggled, persist: true, defaults: isolated)
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let writersRemaining = OSAllocatedUnfairLock<Int>(initialState: 4)
        let stressGroup = DispatchGroup()
        for worker in 0..<4 {
            stressGroup.enter()
            Thread.detachNewThread {
                defer {
                    writersRemaining.withLock { $0 -= 1 }
                    stressGroup.leave()
                }
                for step in 0..<24 {
                    let target: AppLanguage = ((worker + step) % 2 == 0) ? .en : .zh
                    if step % 4 == 0 {
                        // Reverse lock order (observerMutex -> setCurrent) against concurrent setCurrent -> didChange -> observerMutex.
                        observerMutex.lock()
                        cache.setCurrent(target, persist: true, defaults: isolated)
                        observerMutex.unlock()
                    } else if step % 4 == 1 {
                        isolated.set(step, forKey: "unrelated_key_\(worker)")
                    } else {
                        cache.setCurrent(target, persist: true, defaults: isolated)
                    }
                }
            }
        }
        for _ in 0..<2 {
            stressGroup.enter()
            Thread.detachNewThread {
                defer { stressGroup.leave() }
                while writersRemaining.withLock({ $0 > 0 }) {
                    cache.resetCache()
                    _ = cache.current(defaults: isolated)
                }
            }
        }
        let stressOK = stressGroup.wait(timeout: .now() + 10) == .success
        #expect(stressOK)
        if !stressOK {
            writersRemaining.withLock { $0 = 0 }
            stressTimedOut = true
            return
        }
        #expect(observerState.withLock { $0.notifyCount } > 0)

        // Final serialized writes must match both in-memory cache and persisted defaults.
        cache.setCurrent(.en, persist: true, defaults: isolated)
        #expect(cache.current == .en)
        #expect(GravdexL10n.storedOrSystem(defaults: isolated) == .en)
        #expect(observerState.withLock { $0.observed } == .en)
        cache.setCurrent(.zh, persist: true, defaults: isolated)
        #expect(cache.current == .zh)
        #expect(GravdexL10n.storedOrSystem(defaults: isolated) == .zh)
        #expect(observerState.withLock { $0.observed } == .zh)

        // Deterministic persisting re-entry inside didChangeNotification must converge both memory and defaults to the inner write.
        observerState.withLock {
            $0.reentrantMode = 1
            $0.reentrantPersistTriggered = false
        }
        cache.setCurrent(.en, persist: true, defaults: isolated)
        #expect(observerState.withLock { $0.reentrantPersistTriggered } == true)
        #expect(cache.current == .zh)
        #expect(GravdexL10n.storedOrSystem(defaults: isolated) == .zh)

        // Deterministic cold read (resetCache + current(defaults:)) inside didChangeNotification must not deadlock and must read persisted value.
        observerState.withLock {
            $0.reentrantMode = 2
            $0.coldReadInNotify = nil
        }
        cache.setCurrent(.en, persist: true, defaults: isolated)
        #expect(observerState.withLock { $0.coldReadInNotify } == .en)
        #expect(cache.current == .en)
        #expect(GravdexL10n.storedOrSystem(defaults: isolated) == .en)
    }

    // MARK: - CLI Subcommand Regression Tests

    @Test func cliArgumentValidationAndLaunchServicesPSN() {
        // macOS LaunchServices passes -psn_* flags when launching GUI apps; must return nil (launch GUI).
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex"]) == nil)
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "-psn_0_123456"]) == nil)
        // Strict flag count validation for --version / --help / -h.
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "--version", "unexpected"]) == 2)
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "--help", "unexpected"]) == 2)
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "-h", "unexpected"]) == 2)
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "--wait", "bad", "--timeout", "nan"]) == 2)
        #expect(CLISubcommands.handleIfNeeded(args: ["Gravdex", "--wait", "bad", "--timeout", "-1"]) == 2)
    }

    @Test func cliWaitNotFoundDeadlinePromptAndTerminalImmediate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JobFileStore(dir: dir)

        // Missing job must exit promptly at notFoundTimeout instead of overshooting by 5 seconds.
        var lines: [String] = []
        let start = ProcessInfo.processInfo.systemUptime
        let code = CLISubcommands.runWait(jobId: "missing_job", timeout: 30, store: store, notFoundTimeout: 0.08) {
            lines.append($0)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(code == 2)
        #expect(elapsed < 1.0)
        let last = try #require(lines.last)
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        #expect(parsed["status"] as? String == "not_found")

        // Immediately terminal job succeeds even with timeout == 0.
        try GravdexPaths.atomicWrite(Data(#"{"job_id":"done_job","status":"completed"}"#.utf8), to: dir.appendingPathComponent("done_job.json"))
        lines.removeAll()
        let okCode = CLISubcommands.runWait(jobId: "done_job", timeout: 0, store: store) { lines.append($0) }
        #expect(okCode == 0)
        #expect(lines.last?.contains("\"completed\"") == true)

        // A copied or corrupt file must not report another task as successful.
        let wrong = dir.appendingPathComponent("wrong.json")
        try Data(#"{"job_id":"other","status":"completed"}"#.utf8).write(to: wrong)
        lines.removeAll()
        let wrongCode = CLISubcommands.runWait(jobId: "wrong", timeout: 0, store: store) { lines.append($0) }
        #expect(wrongCode == 1 && lines.last?.contains("Invalid job record") == true)
        #expect(store.listJobs().map(\.job_id) == ["done_job"])
        try Data(#"{"job_id":"wrong","status":"completed"}"#.utf8).write(to: wrong, options: .atomic)
        #expect(store.readJob("wrong")?.status == "completed")

        // Running job with timeout == 0 times out immediately.
        try GravdexPaths.atomicWrite(Data(#"{"job_id":"run_job","status":"running"}"#.utf8), to: dir.appendingPathComponent("run_job.json"))
        lines.removeAll()
        let timeoutCode = CLISubcommands.runWait(jobId: "run_job", timeout: 0, store: store) { lines.append($0) }
        #expect(timeoutCode == 1)
        #expect(lines.last?.contains("\"timeout\"") == true)
    }

    @Test func cliSyncAgySessionsNoPoisonBackoffAndCorruptRecovery() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessionsURL = dir.appendingPathComponent("agy-sessions.json")
        let retryURL = sessionsURL.appendingPathExtension("retry")
        let store = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: sessionsURL,
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir.appendingPathComponent("projects"),
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )

        // Seed corrupted JSON to verify recovery instead of aborting lock block.
        try Data("{corrupted-json".utf8).write(to: sessionsURL)

        // Calling syncAgySessions with no LS env vars must NOT create .retry backoff marker.
        CLISubcommands.syncAgySessions(
            payload: ["conversationId": "conv-recover-1\n", "workspacePaths": [dir.path]],
            force: true,
            targetURL: sessionsURL,
            store: store,
            env: [:]
        )
        #expect(!FileManager.default.fileExists(atPath: retryURL.path))
        let repaired = try Data(contentsOf: sessionsURL)
        let doc = try #require(try JSONSerialization.jsonObject(with: repaired) as? [String: Any])
        let convs = try #require(doc["conversations"] as? [[String: Any]])
        #expect(convs.count == 1)
        #expect(convs.first?["id"] as? String == "conv-recover-1")
        #expect(convs.first?["workspace_path"] as? String == dir.path)

        // A session sync must not reimport a historical conversation preview.
        let old = #"{"conversations":[{"id":"old-1","title":"private preview","summary":"private preview"}]}"#
        try Data(old.utf8).write(to: sessionsURL)
        CLISubcommands.syncAgySessions(payload: ["conversationId": "other"], force: true,
                                      targetURL: sessionsURL, store: store, env: [:])
        #expect(try !String(contentsOf: sessionsURL).contains("private preview"))

        // Verify loopback URLSession disables proxies and disk caches.
        let cfg = CLISubcommands.loopbackSession.configuration
        #expect(cfg.connectionProxyDictionary?.isEmpty == true)
        #expect(cfg.urlCache == nil)
        #expect(cfg.httpCookieStorage == nil)
    }

    @Test func cliHookNoPollAndAutoWireAndStdioCRLF() throws {
        // Hex task ID + Chinese poll keyword denied via static regex.
        let denyHex = CLISubcommands.evaluateHookNoPoll(payload: [
            "toolCall": ["name": "schedule", "args": ["Prompt": "检查任务 a1b2c3d4 进度"]]
        ])
        #expect(denyHex["decision"] as? String == "deny")

        // Lowercase "prompt" fallback also guarded.
        let denyLower = CLISubcommands.evaluateHookNoPoll(payload: [
            "toolCall": ["name": "schedule", "args": ["prompt": "poll codex status"]]
        ])
        #expect(denyLower["decision"] as? String == "deny")

        // Unrelated schedule prompt allowed.
        let allowOther = CLISubcommands.evaluateHookNoPoll(payload: [
            "toolCall": ["name": "schedule", "args": ["Prompt": "Remind me to stand up in 30 minutes"]]
        ])
        #expect(allowOther["decision"] as? String == "allow")

        // Trailing CR stripping prevents bogus -32700 parse errors on CRLF blank lines.
        #expect(CLISubcommands.normalizedStdioLine(Data("\r".utf8)).isEmpty)
        #expect(CLISubcommands.normalizedStdioLine(Data("{\"a\":1}\r".utf8)) == Data("{\"a\":1}".utf8))

        // Verify real --mcp-stdio CLI skips CRLF blank lines and handles valid CRLF JSON-RPC cleanly.
        let exe = try builtCLI()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let task = Process()
        task.executableURL = exe
        task.arguments = ["--mcp-stdio"]
        task.environment = [
            "GRAVDEX_CONFIG_DIR": dir.path,
            "GRAVDEX_AGY_DB_FILE": dir.appendingPathComponent("agy.db").path,
            "GRAVDEX_ANNOTATIONS_DIR": dir.appendingPathComponent("annotations").path,
            "GRAVDEX_CODEX_CONFIG_TOML": dir.appendingPathComponent("defaults").path,
            "CODEX_JOBS_DIR": dir.path,
            "PATH": "/usr/bin:/bin",
        ]
        let stdin = Pipe(), stdout = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        try task.run()
        let payload = "\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\r\n"
        try stdin.fileHandleForWriting.write(contentsOf: Data(payload.utf8))
        try stdin.fileHandleForWriting.close()
        let out = try stdout.fileHandleForReading.readToEnd() ?? Data()
        task.waitUntilExit()
        let text = String(decoding: out, as: UTF8.self)
        #expect(task.terminationStatus == 0)
        #expect(!text.contains("-32700"))
        #expect(text.contains("\"id\":7"))

        // PreToolUse trims trailing newline on conversationId.
        let store = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        _ = try store.upsertBinding(agyId: "agy-trim", agyTitle: "T", codexId: "cx-1", codexTitle: "C", cwd: dir.path, model: nil, effort: nil)
        _ = try store.changedInstructions(conversation: "agy-trim", cwd: dir.path)
        let wireReply = CLISubcommands.handlePreToolAutoWire(
            payload: [
                "conversationId": "agy-trim\n",
                "cwd": dir.path,
                "toolCall": ["name": "call_mcp_tool", "args": ["ServerName": "codex", "ToolName": "codex_ask", "Arguments": [:]]],
            ],
            store: store
        )
        #expect(wireReply["decision"] as? String == "allow")
        let overwritten = (wireReply["overwrite"] as? [String: Any])?["Arguments"] as? [String: Any]
        #expect(overwritten?["thread_id"] as? String == "cx-1")
    }

    // MARK: - ViewModel Stale State, Disabled Guard, Smart Timer & Scoped Refresh Regressions

    @MainActor @Test func viewModelStaleSelectionDisabledGuardAndSmartTimer() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, store) = isolatedModel(in: dir, language: .en)
        defer { vm.stopObserving() }

        // 1. Smart refresh interval: 60s hidden idle, 5s visible idle non-runtime, 1s runtime/popover/running.
        vm.startRefreshTimer()
        #expect(vm.scheduledRefreshInterval == 60)
        vm.isMainWindowVisible = true
        vm.activeTab = .overview
        #expect(vm.scheduledRefreshInterval == 5)
        vm.activeTab = .topology
        #expect(vm.scheduledRefreshInterval == 5)
        vm.activeTab = .runtime
        #expect(vm.scheduledRefreshInterval == 1)
        vm.activeTab = .jobs
        #expect(vm.scheduledRefreshInterval == 5)
        vm.isPopoverShown = true
        #expect(vm.scheduledRefreshInterval == 1)
        vm.isPopoverShown = false
        vm.isMainWindowVisible = false
        #expect(vm.scheduledRefreshInterval == 60)

        // 2. Stale selection & pairing cleanup in apply(_:).
        let w1 = try store.upsertBinding(agyId: "a1", agyTitle: "A1", codexId: "c1", codexTitle: "C1", cwd: dir.path, model: nil, effort: nil)
        let w2 = try store.upsertBinding(agyId: "a2", agyTitle: "A2", codexId: "c2", codexTitle: "C2", cwd: dir.path, model: nil, effort: nil)
        let s1 = AgySession(normCwd: dir.path, id: "a1", title: "A1", summary: "", project_id: "p", project_name: "Proj", workspace_path: dir.path, run_state: "RUN_STATE_IDLE", update_time: "", disabled: false, binding_id: w1.id, codex_thread_id: "c1")
        let s3 = AgySession(normCwd: dir.path, id: "a3", title: "A3", summary: "", project_id: "p", project_name: "Proj", workspace_path: dir.path, run_state: "RUN_STATE_IDLE", update_time: "", disabled: false, binding_id: nil, codex_thread_id: nil)
        let job1 = try JSONDecoder().decode(JobRecord.self, from: Data(#"{"job_id":"j1","status":"completed"}"#.utf8))
        let job2 = try JSONDecoder().decode(JobRecord.self, from: Data(#"{"job_id":"j2","status":"completed"}"#.utf8))

        vm.apply(UIStateSnapshot(stats: TelemetryStats(), jobs: [job1, job2], quota: nil, sampledProcess: false, runtime: RuntimeSnapshot(), bindings: [w1, w2], sessions: [s1, s3], messages: [], syncedProjects: [dir.path]))
        vm.selectedJobId = "j1"
        vm.activeBindingId = w1.id
        vm.pairingAgyId = "a3"

        // Removing j1 & w1 and disabling a3 must update selectedJobId, activeBindingId, and clear pairingAgyId.
        var disabledS3 = s3
        disabledS3.disabled = true
        vm.apply(UIStateSnapshot(stats: TelemetryStats(), jobs: [job2], quota: nil, sampledProcess: false, runtime: RuntimeSnapshot(), bindings: [w2], sessions: [s1, disabledS3], messages: [], syncedProjects: [dir.path]))
        #expect(vm.selectedJobId == "j2")
        #expect(vm.activeBindingId == w2.id)
        #expect(vm.pairingAgyId == nil)

        // 3. connectWire rejects a disabled AgySession.
        let cx = CodexThreadInfo(normCwd: dir.path, id: "c3", name: "C3", preview: "", cwd: dir.path, project_name: "Proj", model: "m", reasoning_effort: "low", branch: "", updated_at: 0, active_in_memory: false)
        vm.pairingAgyId = disabledS3.id
        vm.connectWire(agy: disabledS3, codex: cx)
        #expect(vm.pairingAgyId == nil)
        #expect(vm.toastMessage?.contains("disabled") == true)

        // 4. toggleAgyDisabled clears pairingAgyId immediately.
        vm.pairingAgyId = "a3"
        vm.toggleAgyDisabled(agyId: "a3", disabled: true)
        #expect(vm.pairingAgyId == nil)

        // 5. Partial periodic snapshot preserves existing bindings, sessions, messages, syncedProjects without objectWillChange.
        let msg = BridgeMessage(id: "m1", ts: "2026-12-07T00:00:00Z", ts_ms: 1, binding_id: w2.id, agy_conversation_id: "a2", codex_thread_id: "c2", direction: "codex_to_agy", status: "completed", job_id: nil, model: nil, reasoning_effort: nil, duration_ms: nil, changed_files_count: nil, content: "Hello")
        vm.bridgeMessages = [msg]
        var changes = 0
        let sub = vm.objectWillChange.sink { changes += 1 }
        withExtendedLifetime(sub) {
            vm.apply(UIStateSnapshot(
                stats: TelemetryStats(),
                jobs: [job2],
                quota: nil,
                sampledProcess: false,
                runtime: RuntimeSnapshot(),
                bindings: [],
                sessions: [],
                messages: [],
                syncedProjects: [],
                includesBindings: false,
                includesMessages: false,
                includesSyncedProjects: false
            ))
        }
        #expect(changes == 0)
        #expect(vm.bindings == [w2])
        #expect(vm.bridgeMessages == [msg])
        #expect(vm.syncedProjects == [dir.path])

        // 6. toggleAppearance works properly when starting from "system" in light mode.
        let savedTheme = UserDefaults.standard.string(forKey: GravdexMeta.themePrefKey)
        defer {
            if let savedTheme { UserDefaults.standard.set(savedTheme, forKey: GravdexMeta.themePrefKey) }
            else { UserDefaults.standard.removeObject(forKey: GravdexMeta.themePrefKey) }
        }
        vm.appearanceMode = "system"
        vm.toggleAppearance(currentlyDark: false)
        #expect(vm.appearanceMode == "dark")
        vm.toggleAppearance(currentlyDark: true)
        #expect(vm.appearanceMode == "light")
    }

    @MainActor @Test func wireConfirmationDefersAllWritesAndPersistsSelection() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, store) = isolatedModel(in: dir, binary: try ThreadOwnershipTests.stub(in: dir))
        let file = dir.appendingPathComponent("GEMINI.md")
        let agy = AgySession(normCwd: dir.path, id: "a", title: "A", summary: "", project_id: "p", project_name: "Project",
                             workspace_path: dir.path, run_state: "", update_time: "")
        let codex = CodexThreadInfo(normCwd: dir.path, id: "t", name: "C", preview: "", cwd: dir.path, project_name: "Project",
                                   model: "m", reasoning_effort: "high", branch: "", updated_at: 0, active_in_memory: false)
        vm.agySessions = [agy]
        vm.selectAgy(agy)
        vm.connectWire(agy: agy, codex: codex)
        let cancelled = try #require(vm.wireEditor)
        #expect(cancelled.rules.delegate && !cancelled.rules.discuss)
        vm.wireEditor = nil
        vm.saveRules(WireRules(), for: cancelled)
        #expect(store.loadDocument().bindings.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        vm.connectWire(agy: agy, codex: codex)
        let proposal = try #require(vm.wireEditor)
        vm.saveRules(WireRules(delegate: false), for: proposal)
        #expect(vm.wireEditor != nil && store.loadDocument().bindings.isEmpty)
        let rules = WireRules(delegate: false, discuss: true, discussionText: "只交换意见。")
        vm.saveRules(rules, for: proposal)
        for _ in 0..<200 where vm.selectedWire == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(vm.wireEditor == nil && vm.selectedWire?.rules == rules)
        #expect(try !String(contentsOf: file).contains("只交换意见。"))
        let selected = try #require(vm.selectedWire)
        #expect(try wireText(selected).contains("只交换意见。"))
        vm.runtime.activeThreadIds = ["t"]
        #expect(vm.runningThreadIds.contains("t"))
    }

    @MainActor @Test func switchingAndDisconnectingOnlyAffectTheSelectedWire() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, store) = isolatedModel(in: dir)
        defer { vm.stopObserving() }
        let wires = try ["A", "B"].map { name in
            try store.upsertBinding(agyId: name, agyTitle: name, codexId: "c" + name, codexTitle: name, cwd: dir.path, model: nil, effort: nil)
        }
        for wire in wires {
            _ = try store.appendMessage(bindingId: wire.id, agyId: wire.agy_conversation_id, codexId: wire.codex_thread_id,
                                    direction: "codex_to_agy", content: wire.agy_title)
        }
        vm.refreshLocalState()
        for _ in 0..<200 where vm.bridgeMessages.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(vm.bridgeMessages.map(\.content) == ["B"])
        vm.composerSandbox = "workspace-write"
        vm.activeBindingId = wires[0].id
        #expect(vm.composerSandbox == "read-only")
        for _ in 0..<200 where vm.bridgeMessages.first?.content != "A" { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(vm.bridgeMessages.map(\.content) == ["A"])
        var unscoped = try #require(vm.bridgeMessages.first)
        unscoped.binding_id = nil
        #expect(TopologyFiltering.filterMessages([unscoped], activeBinding: wires[0]).isEmpty)
        vm.conversationDrafts[wires[0].id] = "draft"
        vm.requestDisconnect(wires[0].id)
        #expect(vm.pendingDisconnect?.id == wires[0].id)
        vm.pendingDisconnect = nil
        #expect(store.listMessages(bindingId: wires[0].id).count == 1)
        vm.requestDisconnect(wires[0].id)
        vm.confirmDisconnect(try #require(vm.pendingDisconnect))
        for _ in 0..<200 where vm.bridgeMessages.first?.content != "B" { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(vm.selectedWire?.id == wires[1].id && vm.conversationDrafts.isEmpty)
        #expect(vm.bridgeMessages.map(\.content) == ["B"])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("gravdex/\(wires[0].id)").path))
    }

    @MainActor @Test func longConversationRestylesVisibleMessagesWithoutLosingSelection() async throws {
        _ = NSApplication.shared
        let view = TranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 480))
        defer { view.stop() }
        let table = try #require(view.documentView as? NSTableView)
        let messages = (0..<1000).map { i in
            BridgeMessage(id: "m\(i)", ts: "", ts_ms: i, binding_id: "b", direction: "user_to_codex",
                          status: "sent", content: "消息 \(i) **状态** 和 *代码* " + String(repeating: "继续阅读。", count: 10))
        }
        func show(_ language: AppLanguage, _ palette: GravdexPalette) {
            view.configure(messages: messages, revision: 1, palette: palette, language: language,
                           jump: 0, position: { _ in }, copied: {})
            view.layoutSubtreeIfNeeded()
        }
        show(.zh, .dark)
        for _ in 0..<800 where table.numberOfRows < messages.count { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(table.numberOfRows == messages.count)
        func cell() -> NSView? { table.view(atColumn: 0, row: 999, makeIfNecessary: true) }
        func hasSender(_ text: String) -> Bool {
            cell()?.subviews.contains { ($0 as? NSTextField)?.stringValue == text } == true
        }
        try #require(hasSender("你 → Codex"))
        let selection = NSRange(location: 2, length: 3)
        let body = try #require(cell()?.subviews.compactMap { $0 as? NSTextView }.first)
        body.setSelectedRange(selection)
        let start = DispatchTime.now().uptimeNanoseconds
        show(.en, .light)
        let immediate = hasSender("You → Codex")
        for _ in 0..<800 {
            if hasSender("You → Codex") { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("BENCH transcript_1000_restyle ns=\(elapsed)")
        #expect(hasSender("You → Codex"))
        #expect(immediate)
        let lightText = body.textColor
        show(.zh, .light)
        #expect(hasSender("你 → Codex") && body.textColor == lightText)
        show(.zh, .dark)
        #expect(hasSender("你 → Codex") && body.textColor != lightText)
        show(.en, .light)
        #expect(cell()?.subviews.compactMap { $0 as? NSTextView }.first?.selectedRange() == selection)
        #expect(abs(view.contentView.bounds.maxY - table.bounds.height) < 2)
        view.setFrameSize(NSSize(width: 360, height: 320))
        view.layoutSubtreeIfNeeded()
        #expect(abs(view.contentView.bounds.maxY - table.bounds.height) < 2)
    }

    @MainActor @Test func readingSelectionSurvivesRollingHistoryLimit() async throws {
        _ = NSApplication.shared
        let view = TranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 400))
        view.autohidesScrollers = false
        defer { view.stop() }
        let table = try #require(view.documentView as? NSTableView)
        var messages = (0..<60).map { i in
            BridgeMessage(id: "m\(i)", ts: "", ts_ms: i, binding_id: "b", direction: "codex_to_agy",
                          status: "completed", content: "message \(i)")
        }
        func show(_ revision: Int) {
            view.configure(messages: messages, revision: revision, palette: .dark, language: .zh,
                           jump: 0, position: { _ in }, copied: {})
            view.layoutSubtreeIfNeeded()
        }
        show(1)
        for _ in 0..<300 where table.numberOfRows < 60 { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(table.numberOfRows == 60)
        view.layoutSubtreeIfNeeded()
        view.contentView.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: 20).minY + 8))
        view.reflectScrolledClipView(view.contentView)
        func body(_ row: Int) -> NSTextView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: true)?.subviews.compactMap { $0 as? NSTextView }.first
        }
        let selected = NSRange(location: 1, length: 3)
        try #require(body(21)).setSelectedRange(selected)
        try #require(abs(view.contentView.bounds.minY - table.rect(ofRow: 20).minY - 8) < 2)
        messages.removeFirst()
        messages.append(BridgeMessage(id: "next", ts: "", ts_ms: 60, binding_id: "b", direction: "codex_to_agy",
                                      status: "completed", content: String(repeating: "新消息\n", count: 60)))
        show(2)
        for _ in 0..<300 where table.numberOfRows == 60 { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(table.numberOfRows > 60)
        #expect(abs(view.contentView.bounds.minY - table.rect(ofRow: 19).minY - 8) < 2)
        #expect(body(20)?.string == "message 21")
        #expect(body(20)?.selectedRange() == selected)
    }

    @MainActor @Test func readingHistoryStaysPutDuringIncomingMessages() async throws {
        _ = NSApplication.shared
        let view = TranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 400))
        defer { view.stop() }
        let table = try #require(view.documentView as? NSTableView)
        var messages = (0..<100).map { index in
            BridgeMessage(id: "m\(index)", ts: "", ts_ms: index, binding_id: "b", direction: "codex_to_agy",
                          status: "completed", content: "消息 \(index)\n" + String(repeating: "**验证**阅读位置与长段落。", count: 20))
        }
        func update(jump: Int = 0) {
            view.configure(messages: messages, revision: messages.count, palette: .dark, language: .zh,
                           jump: jump, position: { _ in }, copied: {})
            view.layoutSubtreeIfNeeded()
        }
        func waitForRows(_ count: Int) async throws {
            for _ in 0..<300 where view.numberOfRows(in: table) < count {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(view.numberOfRows(in: table) >= count)
        }
        update()
        try await waitForRows(messages.count)
        #expect(abs(view.contentView.bounds.maxY - table.bounds.height) < 2)
        view.contentView.scroll(to: CGPoint(x: 0, y: 1200))
        view.reflectScrolledClipView(view.contentView)
        let before = view.contentView.bounds.minY
        let count = view.numberOfRows(in: table)
        messages.append(BridgeMessage(id: "reply", ts: "", ts_ms: 101, direction: "agy_to_codex", status: "sent",
                                      content: String(repeating: "长回复 👩‍💻", count: 500)))
        update()
        try await waitForRows(count + 1)
        #expect(abs(view.contentView.bounds.minY - before) < 2)
        update(jump: 1)
        #expect(abs(view.contentView.bounds.maxY - table.bounds.height) < 2)
    }

    @MainActor @Test func viewModelDeallocatesCleanlyWithoutRetainCycle() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        weak var weakVM: GravdexViewModel?
        do {
            let (vm, _) = isolatedModel(in: dir)
            weakVM = vm
            vm.startRefreshTimer()
            vm.refreshLocalState()
            try await Task.sleep(nanoseconds: 50_000_000)
            vm.stopObserving()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(weakVM == nil)
    }

    // MARK: - Canvas, Topology Filtering, Caching & Light/Dark Bilingual Rendering

    @MainActor @Test func canvasEdgeCasesTopologyFilteringAndRendering() throws {
        // Non-finite widths must never produce NaN or crash.
        for badWidth: CGFloat in [0, -10, .nan, .infinity, -.infinity] {
            let bar = DottedProgressBar.layout(width: badWidth, progress: .nan, terminal: false, idle: false)
            #expect(bar.pill == 0 && bar.dots == 0)
            let vial = TokenVialBar.widths(width: badWidth, input: 100, cached: 50, output: 20)
            #expect(vial == [0, 0, 0])
        }
        #expect(GravdexPalette(isDark: true) == .dark)
        #expect(GravdexPalette(isDark: false) == .light)

        // TopologyFiltering ordering & nil normCwd safety.
        let pA = "/tmp/project-a"
        let pB = "/tmp/project-b"
        let selected = AgySession(normCwd: pA, id: "agy-1", title: "Alpha", summary: "", project_id: "pa", project_name: "ProjA", workspace_path: pA, run_state: "RUN_STATE_IDLE", update_time: "")
        let tOccupied = CodexThreadInfo(normCwd: pA, id: "cx-occ", name: "Occupied", preview: "", cwd: pA, project_name: "ProjA", model: "m", reasoning_effort: "low", branch: "", updated_at: 1, active_in_memory: false)
        let tFree = CodexThreadInfo(normCwd: pA, id: "cx-free", name: "FreeMatch", preview: "", cwd: pA, project_name: "ProjA", model: "m", reasoning_effort: "low", branch: "", updated_at: 2, active_in_memory: false)
        let tOther = CodexThreadInfo(normCwd: pB, id: "cx-other", name: "OtherRepo", preview: "", cwd: pB, project_name: "ProjB", model: "m", reasoning_effort: "low", branch: "", updated_at: 3, active_in_memory: false)
        let occBinding = SessionBinding(id: "b-occ", agy_conversation_id: "agy-2", agy_title: "Beta", codex_thread_id: "cx-occ", codex_title: "Occupied", cwd: pA, enabled: true)
        let byCodex = ["cx-occ": occBinding]

        let allOrdered = TopologyFiltering.filterCodex([tOther, tOccupied, tFree], query: "", selectedAgy: selected, bindingsByCodexId: byCodex, sameProjectOnly: false)
        #expect(allOrdered.map(\.id) == ["cx-free", "cx-occ", "cx-other"])

        let sameOnly = TopologyFiltering.filterCodex([tOther, tOccupied, tFree], query: "", selectedAgy: selected, bindingsByCodexId: byCodex, sameProjectOnly: true)
        #expect(sameOnly.map(\.id) == ["cx-free", "cx-occ"])

        let searched = TopologyFiltering.filterCodex([tOther, tOccupied, tFree], query: "FREEMATCH", selectedAgy: selected, bindingsByCodexId: byCodex, sameProjectOnly: false)
        #expect(searched.map(\.id) == ["cx-free"])
        var branched = tFree
        branched.branch = "fix/canvas"
        #expect(TopologyFiltering.filterCodex([branched], query: "\nFIX/canvas ", selectedAgy: selected, bindingsByCodexId: byCodex, sameProjectOnly: true).count == 1)

        // FastTextSearch handles ASCII case-folding, mixed CJK + ASCII, and non-ASCII fallback.
        let asciiQ = FastTextSearch.Query("  FeAtUrE  ")
        #expect(asciiQ.matches("实现 feature 模块"))
        #expect(!asciiQ.matches("实现 bugfix 模块"))
        let cjkQ = FastTextSearch.Query("模块")
        #expect(cjkQ.matches("实现 feature 模块"))
        #expect(!cjkQ.matches("other"))
        #expect(FastTextSearch.Query("   ").matches("anything"))

        // MarkdownInlineCache & PlainPreviewCache & DiffLinesCache correctness.
        MarkdownInlineCache.reset()
        let plain = MarkdownInlineCache.attributed(for: "Plain message without markdown")
        #expect(String(plain.characters) == "Plain message without markdown")
        let md = MarkdownInlineCache.attributed(for: "Hello **world** `code`")
        #expect(String(md.characters) == "Hello world code")
        #expect(MarkdownInlineCache.attributed(for: "Hello **world** `code`") == md)
        let entities = MarkdownInlineCache.attributed(for: "A &amp; B &#39;ok&#39;")
        #expect(String(entities.characters) == "A & B 'ok'")

        PlainPreviewCache.reset()
        #expect(PlainPreviewCache.preview(for: "**Done** `ok`") == "Done ok")
        DiffLinesCache.reset()
        #expect(DiffLinesCache.lines(jobId: "j", diff: "+a\n-b") == ["+a", "-b"])
        #expect(DiffLinesCache.lines(jobId: "j", diff: "+a\n-b\n c") == ["+a", "-b", " c"])

        // Smoke-render GravdexRootView & MenuBarPopoverView across Light/Dark & EN/ZH with exited Codex state.
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, _) = isolatedModel(in: dir, language: .en)
        defer { vm.stopObserving() }
        vm.runtime.codexState = "exited"
        vm.jobs = [try JSONDecoder().decode(JobRecord.self, from: Data(#"{"job_id":"j-hero","status":"completed","model":"gpt-6.2-sol","reasoning_effort":"high","service_tier":"ultrafast","progress_note":"**Finished** refactoring"}"#.utf8))]
        for mode in ["dark", "light"] {
            for lang in [AppLanguage.zh, AppLanguage.en] {
                vm.appearanceMode = mode
                vm.language = lang
                let rootImg = ImageRenderer(content: GravdexRootView(vm: vm).frame(width: 960, height: 660)).cgImage
                let popImg = ImageRenderer(content: MenuBarPopoverView(vm: vm)).cgImage
                #expect(rootImg != nil)
                #expect(popImg != nil)
            }
        }
    }

    // MARK: - Reproducible UI/L10n/Canvas Micro-Benchmarks

    @MainActor @Test func uiHotPathMicroBenchmarks() {
        // 1. GravdexL10n.current cached vs uncached UserDefaults lookup
        let origLang = GravdexL10n.current
        defer { GravdexL10n.setCurrent(origLang, persist: false) }
        _ = GravdexL10n.current // warm cache
        let l10nIterations = 50_000
        let tL10nOldStart = DispatchTime.now().uptimeNanoseconds
        var l10nSink = 0
        for _ in 0..<l10nIterations {
            if GravdexL10n.storedOrSystem() == .en { l10nSink &+= 1 }
        }
        let tL10nOld = Double(DispatchTime.now().uptimeNanoseconds - tL10nOldStart) / Double(l10nIterations)
        let tL10nNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<l10nIterations {
            if GravdexL10n.current == .en { l10nSink &+= 1 }
        }
        let tL10nNew = Double(DispatchTime.now().uptimeNanoseconds - tL10nNewStart) / Double(l10nIterations)
        print(String(format: "BENCH ui_l10n_uncached %.1f ns/op; BENCH ui_l10n_cached %.1f ns/op; speedup %.1fx", tL10nOld, tL10nNew, tL10nOld / max(1, tL10nNew)))
        #expect(tL10nOld > tL10nNew * 3.0)

        // 2. MarkdownInlineCache vs uncached AttributedString(markdown:)
        MarkdownInlineCache.reset()
        let mdSample = "Refactored **TopologyStudioView** with `MarkdownInlineCache` and [zero-alloc](https://example.com) search."
        let plainSample = "Completed 14 unit tests across 7 suites with zero regressions."
        let mdIterations = 1_000
        _ = MarkdownInlineCache.attributed(for: mdSample) // warm cache
        _ = MarkdownInlineCache.attributed(for: plainSample) // warm cache
        let tMdOldStart = DispatchTime.now().uptimeNanoseconds
        var mdSink = 0
        for _ in 0..<mdIterations {
            let a = (try? AttributedString(markdown: mdSample, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(mdSample)
            let b = (try? AttributedString(markdown: plainSample, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(plainSample)
            mdSink &+= a.characters.count + b.characters.count
        }
        let tMdOld = Double(DispatchTime.now().uptimeNanoseconds - tMdOldStart) / Double(mdIterations)
        let tMdNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<mdIterations {
            let a = MarkdownInlineCache.attributed(for: mdSample)
            let b = MarkdownInlineCache.attributed(for: plainSample)
            mdSink &+= a.characters.count + b.characters.count
        }
        let tMdNew = Double(DispatchTime.now().uptimeNanoseconds - tMdNewStart) / Double(mdIterations)
        print(String(format: "BENCH ui_markdown_uncached %.1f ns/op; BENCH ui_markdown_cached %.1f ns/op; speedup %.1fx", tMdOld, tMdNew, tMdOld / max(1, tMdNew)))
        #expect(tMdOld > tMdNew * 10.0)

        // 3. PlainPreviewCache vs uncached GravdexFmt.plainPreview
        PlainPreviewCache.reset()
        let previewSample = "**Verification complete**.\n\n| Module | Result |\n|---|---|\n| UI | Pass |"
        _ = PlainPreviewCache.preview(for: previewSample)
        let pvIterations = 1_000
        let tPvOldStart = DispatchTime.now().uptimeNanoseconds
        var pvSink = 0
        for _ in 0..<pvIterations {
            pvSink &+= GravdexFmt.plainPreview(previewSample).count
        }
        let tPvOld = Double(DispatchTime.now().uptimeNanoseconds - tPvOldStart) / Double(pvIterations)
        let tPvNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<pvIterations {
            pvSink &+= PlainPreviewCache.preview(for: previewSample).count
        }
        let tPvNew = Double(DispatchTime.now().uptimeNanoseconds - tPvNewStart) / Double(pvIterations)
        print(String(format: "BENCH ui_plain_preview_uncached %.1f ns/op; BENCH ui_plain_preview_cached %.1f ns/op; speedup %.1fx", tPvOld, tPvNew, tPvOld / max(1, tPvNew)))
        #expect(tPvOld > tPvNew * 10.0)

        // 4. Topology filtering + binding lookups (60 Agy sessions, 120 Codex threads, 25 bindings)
        let sessions = (0..<60).map { i in
            AgySession(normCwd: "/work/repo-\(i % 8)", id: "agy-\(i)", title: "Session \(i)", summary: "", project_id: "p\(i % 8)", project_name: "Repo \(i % 8)", workspace_path: "/work/repo-\(i % 8)", run_state: "RUN_STATE_IDLE", update_time: "")
        }
        let threads = (0..<120).map { i in
            CodexThreadInfo(normCwd: "/work/repo-\(i % 8)", id: "cx-\(i)", name: "Thread Feature \(i)", preview: "Implementing module \(i)", cwd: "/work/repo-\(i % 8)", project_name: "Repo \(i % 8)", model: "gpt-6.2-sol", reasoning_effort: "high", branch: "main", updated_at: Double(i), active_in_memory: false)
        }
        let bindings = (0..<25).map { i in
            SessionBinding(id: "wire-\(i)", agy_conversation_id: "agy-\(i)", agy_title: "Session \(i)", codex_thread_id: "cx-\(i)", codex_title: "Thread Feature \(i)", cwd: "/work/repo-\(i % 8)", enabled: true)
        }
        let byCodex = Dictionary(uniqueKeysWithValues: bindings.map { ($0.codex_thread_id, $0) })
        let byAgySession = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let sel = sessions[3]
        let topoIterations = 300
        var topoSink = 0

        let tTopoOldStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<topoIterations {
            let q = "feature".lowercased()
            let project = sel.normCwd ?? ""
            let rows = threads.filter {
                $0.name.lowercased().contains(q) || $0.project_name.lowercased().contains(q) || $0.preview.lowercased().contains(q) || $0.id.lowercased().contains(q)
            }
            let matches = rows.filter { $0.normCwd == project }
            let occupied = Set(bindings.filter { $0.agy_conversation_id != sel.id }.map(\.codex_thread_id))
            let ordered = matches.filter { !occupied.contains($0.id) } + matches.filter { occupied.contains($0.id) } + rows.filter { $0.normCwd != project }
            for cx in ordered {
                if let occ = bindings.first(where: { $0.codex_thread_id == cx.id && $0.agy_conversation_id != sel.id }) {
                    topoSink &+= sessions.first(where: { $0.id == occ.agy_conversation_id })?.title.count ?? 0
                }
            }
        }
        let tTopoOld = Double(DispatchTime.now().uptimeNanoseconds - tTopoOldStart) / Double(topoIterations)

        let tTopoNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<topoIterations {
            let ordered = TopologyFiltering.filterCodex(threads, query: "feature", selectedAgy: sel, bindingsByCodexId: byCodex, sameProjectOnly: false)
            for cx in ordered {
                if let occ = byCodex[cx.id], occ.agy_conversation_id != sel.id {
                    topoSink &+= byAgySession[occ.agy_conversation_id]?.title.count ?? 0
                }
            }
        }
        let tTopoNew = Double(DispatchTime.now().uptimeNanoseconds - tTopoNewStart) / Double(topoIterations)
        print(String(format: "BENCH ui_topology_filter_old %.1f µs/op; BENCH ui_topology_filter_new %.1f µs/op; speedup %.1fx", tTopoOld / 1000.0, tTopoNew / 1000.0, tTopoOld / max(1, tTopoNew)))
        #expect(tTopoOld > tTopoNew * 1.5)

        // 5. DiffLinesCache vs repeated components(separatedBy: "\n") on a 1500-line diff
        DiffLinesCache.reset()
        let bigDiff = (0..<1500).map { i in i % 3 == 0 ? "+added line \(i)" : (i % 3 == 1 ? "-removed line \(i)" : " context line \(i)") }.joined(separator: "\n")
        _ = DiffLinesCache.lines(jobId: "bench-job", diff: bigDiff)
        let diffIterations = 500
        var diffSink = 0
        let tDiffOldStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<diffIterations {
            diffSink &+= bigDiff.components(separatedBy: "\n").count
        }
        let tDiffOld = Double(DispatchTime.now().uptimeNanoseconds - tDiffOldStart) / Double(diffIterations)
        let tDiffNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<diffIterations {
            diffSink &+= DiffLinesCache.lines(jobId: "bench-job", diff: bigDiff).count
        }
        let tDiffNew = Double(DispatchTime.now().uptimeNanoseconds - tDiffNewStart) / Double(diffIterations)
        print(String(format: "BENCH ui_diff_split_old %.1f µs/op; BENCH ui_diff_split_new %.1f µs/op; speedup %.1fx", tDiffOld / 1000.0, tDiffNew / 1000.0, tDiffOld / max(1, tDiffNew)))
        #expect(tDiffOld > tDiffNew * 20.0)

        // 6. ParticleOrbView filament squared-distance pruning vs legacy hypot loop
        let proj = ParticleOrbView.projectPoints(t: 1.25, center: CGPoint(x: 22, y: 22), radius: 17.16, speed: 1.45, isIdle: false)
        let maxDist = 17.16 * 0.72
        let orbIterations = 2_000
        var orbSink = 0
        let tOrbOldStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<orbIterations {
            var paths = [Path(), Path(), Path()]
            for i in 0..<proj.count {
                for j in (i + 1)..<proj.count {
                    let d = hypot(CGFloat(proj[i].x - proj[j].x), CGFloat(proj[i].y - proj[j].y))
                    if Double(d) < maxDist {
                        let depth = ((proj[i].z + proj[j].z) * 0.5 + 1.0) * 0.5
                        let intensity = depth * (1.0 - Double(d) / maxDist)
                        let band = min(2, max(0, Int(intensity * 3.0)))
                        paths[band].move(to: CGPoint(x: proj[i].x, y: proj[i].y))
                        paths[band].addLine(to: CGPoint(x: proj[j].x, y: proj[j].y))
                    }
                }
            }
            orbSink &+= paths[0].isEmpty ? 0 : 1
        }
        let tOrbOld = Double(DispatchTime.now().uptimeNanoseconds - tOrbOldStart) / Double(orbIterations)
        let tOrbNewStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<orbIterations {
            let paths = ParticleOrbView.buildFilamentPaths(points: proj, maxDist: maxDist)
            orbSink &+= paths[0].isEmpty ? 0 : 1
        }
        let tOrbNew = Double(DispatchTime.now().uptimeNanoseconds - tOrbNewStart) / Double(orbIterations)
        print(String(format: "BENCH ui_orb_filaments_old %.1f ns/op; BENCH ui_orb_filaments_new %.1f ns/op; speedup %.2fx", tOrbOld, tOrbNew, tOrbOld / max(1, tOrbNew)))

        #expect(l10nSink >= 0 && mdSink > 0 && pvSink > 0 && topoSink >= 0 && diffSink > 0 && orbSink >= 0)
    }
}
