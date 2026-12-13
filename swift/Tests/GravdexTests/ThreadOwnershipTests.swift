import Foundation
import Testing
@testable import GravdexCore

// Each case launches its own processes. Keep those fixtures independent of
// one another while still running both concurrent turns inside the same case.
@Suite(.serialized)
struct ThreadOwnershipTests {
    static func stub(in dir: URL) throws -> String {
        let file = dir.appendingPathComponent("fixture-codex")
        let script = #"""
        #!/usr/bin/python3
        import json, sys, pathlib, time, threading
        root = pathlib.Path(__file__).parent
        def wait(name):
            while (root/name).exists(): time.sleep(.01)
        def finish(tid):
            wait("hold-"+tid)
            if (root/("interrupted-"+tid)).exists(): return
            print(json.dumps({"method":"item/completed","params":{"threadId":tid,"item":{"type":"agentMessage","text":"via owner","phase":"final_answer"}}}),flush=True)
            print(json.dumps({"method":"turn/completed","params":{"threadId":tid,"turn":{"id":"turn-"+tid,"status":"completed"}}}),flush=True)
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            m = req["method"]
            tid = req["params"].get("threadId")
            with (root/"methods").open("a") as log: print(m, file=log)
            if tid:
                with (root/"targets").open("a") as log: print(m, tid, req["params"].get("turnId","-"), file=log)
            r = {}
            if m == "account/read": r = {"account":{"type":"chatgpt"}}
            if m == "thread/resume":
                wait("delay-"+tid)
                if (root/"busy").exists() or (root/("busy-"+tid)).exists():
                    print(json.dumps({"id":req["id"],"error":{"code":-32600,"message":"thread already has an active writer"}}),flush=True)
                    continue
                r = {"thread":{"id":tid,"cwd":str(root)}}
            if m == "thread/unsubscribe": r = {"status":"unsubscribed"}
            if m == "turn/start": r = {"turn":{"id":"turn-"+tid}}
            print(json.dumps({"id":req["id"],"result":r}),flush=True)
            if m == "turn/start":
                if (root/("hold-"+tid)).exists(): threading.Thread(target=finish,args=(tid,),daemon=True).start()
                else: finish(tid)
            if m == "thread/resume" and (root/"close-once").exists():
                wait("close-once")
                print(json.dumps({"method":"thread/closed","params":{"threadId":tid}}),flush=True)
            if m == "turn/interrupt":
                (root/("interrupted-"+tid)).touch()
                wait("delay-interrupt")
                print(json.dumps({"method":"turn/completed","params":{"threadId":tid,"turn":{"id":req["params"]["turnId"],"status":"interrupted"}}}),flush=True)
            if m == "thread/unsubscribe":
                print(json.dumps({"method":"thread/closed","params":{"threadId":tid}}),flush=True)
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file.path
    }

    private func engine(_ dir: URL, _ name: String, binary: String) -> CodexEngine {
        let store = BindingStore(bindingsURL: dir.appendingPathComponent(name + "-bindings"),
                                 agySessionsURL: dir.appendingPathComponent("agy"),
                                 runtimeCtxURL: dir.appendingPathComponent("ctx"), projectsDir: dir.appendingPathComponent("projects"),
                                 databaseURL: dir.appendingPathComponent("db"), annotationsDir: dir.appendingPathComponent("notes"), syncEnabled: false)
        return CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                           telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
                           bindingStore: store, quotaURL: dir.appendingPathComponent("quota"),
                           configURL: dir.appendingPathComponent("config.toml"), binaryLookup: { binary })
    }

    private func connect(_ engine: CodexEngine, _ tid: String, _ dir: URL) throws -> SessionBinding {
        try engine.connectWire(threadId: tid, cwd: dir.path) {
            try engine.bindingStore.upsertBinding(agyId: "a", agyTitle: "A", codexId: tid, codexTitle: "T",
                                                  cwd: dir.path, model: nil, effort: nil)
        }
    }

    @MainActor private func propose(_ vm: GravdexViewModel, _ dir: URL, _ tid: String, agyID: String = "a") throws -> String {
        let agy = AgySession(normCwd: dir.path, id: agyID, title: "A", summary: "", project_id: "p", project_name: "Project",
                             workspace_path: dir.path, run_state: "", update_time: "")
        let codex = CodexThreadInfo(normCwd: dir.path, id: tid, name: "Same name", preview: "", cwd: dir.path, project_name: "Project",
                                    model: "m", reasoning_effort: "high", branch: "", updated_at: 0, active_in_memory: false)
        vm.agySessions = vm.agySessions.filter { $0.id != agyID } + [agy]
        vm.connectWire(agy: agy, codex: codex)
        let editor = try #require(vm.wireEditor)
        vm.saveRules(WireRules(delegate: false, discuss: true, discussionText: "Only \(tid)"), for: editor)
        return editor.id
    }

    @MainActor private func until(at line: UInt = #line, _ check: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while ProcessInfo.processInfo.systemUptime < deadline {
            if check() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(check(), "Timed out waiting at ThreadOwnershipTests.swift line \(line)")
    }

    @MainActor private func withRestartFixture(_ run: (URL, CodexEngine) async throws -> Void) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        try await run(dir, owner)
    }

    @MainActor @Test func desktopRestartRequiresConfirmationAndClaimsBeforeReopening() async throws {
        try await withRestartFixture { dir, owner in
            let busy = dir.appendingPathComponent("busy")
            try Data().write(to: busy)
            var events: [String] = []
            let desktop = CodexDesktop(name: "Fixture", requestQuit: {
                events.append("quit")
                try? FileManager.default.removeItem(at: busy)
                return true
            }, hasQuit: { true }, reopen: {
                events.append("open")
                #expect(owner.ownsThread("target"))
                #expect(owner.bindingStore.loadDocument().bindings.first?.codex_thread_id == "target")
            })
            let vm = GravdexViewModel(engine: owner, desktopLookup: { desktop })
            #expect(!vm.requestDesktopRestart())
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            vm.confirmDesktopRestart(id)
            #expect(events.isEmpty)
            #expect(vm.requestDesktopRestart())
            #expect(vm.takeovers.first?.phase == .confirmRestart)
            vm.dismissDesktopRestart(id)
            #expect(events.isEmpty && vm.takeovers.first?.phase == .blocked)
            #expect(vm.requestDesktopRestart())
            vm.confirmDesktopRestart("other")
            #expect(events.isEmpty)
            vm.confirmDesktopRestart(id)
            vm.confirmDesktopRestart(id)
            try await until { vm.takeovers.isEmpty }
            #expect(events == ["quit", "open"])
            #expect(owner.bindingStore.loadDocument().bindings.first?.rules.discussionText == "Only target")
            #expect(!vm.requestDesktopRestart())
        }
    }

    @MainActor @Test func desktopRestartSkipsQuitAfterReleaseOrInvalidation() async throws {
        try await withRestartFixture { dir, owner in
            let busy = dir.appendingPathComponent("busy")
            try Data().write(to: busy)
            let vm = GravdexViewModel(engine: owner, desktopLookup: {
                CodexDesktop(name: "Fixture", requestQuit: { Issue.record("Unexpected quit"); return false },
                             hasQuit: { false }, reopen: { Issue.record("Unexpected reopen") })
            })
            let first = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            try owner.bindingStore.setConversationDisabled(agyId: "a", disabled: true)
            vm.confirmDesktopRestart(first)
            try await until { vm.takeovers.isEmpty }
            #expect(owner.bindingStore.activeIDs.isEmpty)
            let second = try propose(vm, dir, "target", agyID: "b")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            try FileManager.default.removeItem(at: busy)
            vm.confirmDesktopRestart(second)
            try await until { vm.takeovers.isEmpty }
            #expect(owner.ownsThread("target"))
        }
    }

    @MainActor @Test func desktopRestartHandlesUnknownOrUnresponsiveApp() async throws {
        try await withRestartFixture { dir, owner in
            try Data().write(to: dir.appendingPathComponent("busy"))
            var target: CodexDesktop?
            let vm = GravdexViewModel(engine: owner, desktopLookup: { target })
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            #expect(!vm.requestDesktopRestart())
            #expect(vm.takeovers.first?.restartIssue != nil)
            target = CodexDesktop(name: "Fixture", requestQuit: { false }, hasQuit: { false },
                                  reopen: { Issue.record("Reopened without a confirmed quit") })
            try #require(vm.requestDesktopRestart())
            vm.confirmDesktopRestart(id)
            #expect(vm.isRestartingDesktop)
            vm.cancelTakeover(id)
            try await until { vm.takeovers.first?.phase == .blocked }
            #expect(vm.takeovers.first?.restartIssue != nil)
            #expect(owner.bindingStore.activeIDs.isEmpty)
            vm.cancelTakeover(id)
            let delayed = CodexDesktop(name: "Fixture", requestQuit: { true }, hasQuit: { false }, reopen: {})
            #expect(await !delayed.waitForExit(timeout: .milliseconds(5)))
        }
    }

    @MainActor @Test func desktopRestartWaitsForASlowSaveWithoutSendingAnotherQuit() async throws {
        try await withRestartFixture { dir, owner in
            let busy = dir.appendingPathComponent("busy")
            try Data().write(to: busy)
            var events: [String] = []
            var exited = false
            var desktop = CodexDesktop(name: "Fixture", requestQuit: { events.append("quit"); return true },
                                       hasQuit: { exited }, reopen: { events.append("open") })
            desktop.quitNotice = .milliseconds(10)
            let vm = GravdexViewModel(engine: owner, desktopLookup: { desktop })
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            vm.confirmDesktopRestart(id)
            try await until { vm.takeovers.first?.restartIssue == .slowQuit }
            #expect(events == ["quit"])
            try FileManager.default.removeItem(at: busy)
            exited = true
            try await until { vm.takeovers.isEmpty }
            #expect(events == ["quit", "open"])
            #expect(owner.ownsThread("target"))
        }
    }

    @MainActor @Test func desktopRestartStopsMonitoringWhenUserCancelsLongQuit() async throws {
        try await withRestartFixture { dir, owner in
            try Data().write(to: dir.appendingPathComponent("busy"))
            var desktop = CodexDesktop(name: "Fixture", requestQuit: { true }, hasQuit: { false },
                                       reopen: { Issue.record("Stopped waiting") })
            desktop.quitNotice = .milliseconds(10)
            let vm = GravdexViewModel(engine: owner, desktopLookup: { desktop })
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            vm.confirmDesktopRestart(id)
            try await until { vm.takeovers.first?.restartIssue == .slowQuit }
            vm.stopWaitingForQuit(id)
            try await until { vm.takeovers.first?.phase == .blocked }
            #expect(vm.takeovers.first?.restartIssue == .stoppedWaiting)
            #expect(owner.bindingStore.activeIDs.isEmpty)
            vm.cancelTakeover(id)
        }
    }

    @MainActor @Test func desktopRestartBoundsBothClaimAndReopenAndDropsLateClaim() async throws {
        try await withRestartFixture { dir, owner in
            let busy = dir.appendingPathComponent("busy")
            let delay = dir.appendingPathComponent("delay-target")
            try Data().write(to: busy)
            var reopened = false
            var desktop = CodexDesktop(name: "Fixture", requestQuit: {
                try? Data().write(to: delay)
                try? FileManager.default.removeItem(at: busy)
                return true
            }, hasQuit: { true }, reopen: {
                reopened = true
                try await Task.sleep(for: .seconds(60))
            })
            desktop.claimLimit = .milliseconds(250)
            desktop.openLimit = .milliseconds(100)
            let vm = GravdexViewModel(engine: owner, desktopLookup: { desktop })
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            vm.confirmDesktopRestart(id)
            try await until { vm.takeovers.isEmpty }
            #expect(reopened && vm.desktopWarning != nil && !vm.isRestartingDesktop)
            try FileManager.default.removeItem(at: delay)
            try await until { (try? String(contentsOf: dir.appendingPathComponent("targets")).contains("thread/unsubscribe target")) == true }
            #expect(owner.bindingStore.activeIDs.isEmpty)
            #expect(!owner.ownsThread("target"))
        }
    }

    @MainActor @Test func desktopRestartReopensEvenAfterFailedClaimAndReportsLaunchFailure() async throws {
        try await withRestartFixture { dir, owner in
            let busy = dir.appendingPathComponent("busy")
            try Data().write(to: busy)
            var launches = 0
            let vm = GravdexViewModel(engine: owner, desktopLookup: {
                CodexDesktop(name: "Fixture", requestQuit: {
                    if launches == 0 { try? owner.bindingStore.setConversationDisabled(agyId: "a", disabled: true) }
                    else { try? FileManager.default.removeItem(at: busy) }
                    return true
                }, hasQuit: { true }, reopen: {
                    launches += 1
                    if launches == 2 { throw CocoaError(.executableLoad) }
                })
            })
            for agy in ["a", "b"] {
                let id = try propose(vm, dir, "target", agyID: agy)
                try await until { vm.takeovers.first?.phase == .blocked }
                try #require(vm.requestDesktopRestart())
                vm.confirmDesktopRestart(id)
                try await until { vm.takeovers.isEmpty }
                if agy == "a" {
                    #expect(launches == 1 && vm.desktopWarning == nil)
                    #expect(owner.bindingStore.activeIDs.isEmpty)
                }
            }
            #expect(launches == 2 && vm.desktopWarning?.contains("Fixture") == true)
            vm.language = .en
            #expect(vm.desktopWarning?.contains("open it manually") == true)
            vm.language = .zh
            #expect(vm.desktopWarning?.contains("请手动打开") == true)
            #expect(owner.ownsThread("target"))
            #expect(owner.bindingStore.loadDocument().bindings.first?.agy_conversation_id == "b")
        }
    }

    @MainActor @Test func desktopRestartNeverLoopsIfAnotherWriterRemains() async throws {
        try await withRestartFixture { dir, owner in
            let sibling = try connect(owner, "sibling", dir)
            try Data().write(to: dir.appendingPathComponent("busy-target"))
            var events: [String] = []
            let vm = GravdexViewModel(engine: owner, desktopLookup: {
                CodexDesktop(name: "Fixture", requestQuit: { events.append("quit"); return true },
                             hasQuit: { true }, reopen: { events.append("open"); throw CocoaError(.executableLoad) })
            })
            let id = try propose(vm, dir, "target", agyID: "b")
            try await until { vm.takeovers.first?.phase == .blocked }
            try #require(vm.requestDesktopRestart())
            vm.confirmDesktopRestart(id)
            try await until { vm.takeovers.first?.phase == .blocked }
            #expect(events == ["quit", "open"])
            #expect(vm.takeovers.first?.restartIssue == .stillBusy)
            #expect(vm.desktopWarning?.contains("Fixture") == true)
            #expect(owner.bindingStore.activeIDs == [sibling.id])
            #expect(owner.ownsThread("sibling"))
            vm.cancelTakeover(id)
        }
    }

    @MainActor @Test func restartCommandOnlyPresentsTheCurrentConflict() async throws {
        try await withRestartFixture { dir, owner in
            let vm = GravdexViewModel(engine: owner, desktopLookup: {
                CodexDesktop(name: "Test", requestQuit: { Issue.record("CLI cannot approve a quit"); return false },
                             hasQuit: { false }, reopen: { Issue.record("CLI cannot open the desktop") })
            })
            let relay = StdioRelay(engine: owner)
            try relay.start(promptRestart: { vm.requestDesktopRestart() })
            defer { relay.stop() }
            let cli = try builtCLI()
            let index = owner.bindingStore.bindingsURL.path
            func run(_ arguments: [String]) async throws -> Int32 {
                try await Task.detached {
                    let child = Process()
                    child.executableURL = cli
                    child.arguments = arguments
                    child.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_BINDINGS_FILE": index, "PATH": "/usr/bin:/bin"]
                    child.standardError = FileHandle.nullDevice
                    child.standardOutput = FileHandle.nullDevice
                    try child.run()
                    child.waitUntilExit()
                    return child.terminationStatus
                }.value
            }
            #expect(try await run(["--restart-codex"]) == 1)
            try Data().write(to: dir.appendingPathComponent("busy"))
            let id = try propose(vm, dir, "target")
            try await until { vm.takeovers.first?.phase == .blocked }
            #expect(try await run(["--restart-codex", "--yes"]) == 2)
            #expect(try await run(["--restart-codex"]) == 0)
            #expect(vm.takeovers.first?.phase == .confirmRestart)
            #expect(try await run(["--restart-codex"]) == 1)
            vm.dismissDesktopRestart(id)
            vm.cancelTakeover(id)
            #expect(owner.bindingStore.activeIDs.isEmpty)
        }
    }

    @MainActor @Test func busyDesktopWaitsForExactThreadWithoutSavingOrInterrupting() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let busy = dir.appendingPathComponent("busy")
        try Data().write(to: busy)
        let vm = GravdexViewModel(engine: owner)
        let tid = UUID().uuidString.lowercased()
        let id = try propose(vm, dir, tid)
        try await until { vm.takeovers.first?.phase == .blocked }
        let request = try #require(vm.takeovers.first)
        #expect(request.desktopURL?.absoluteString == "codex://threads/\(tid)")
        #expect(request.turn == nil && request.id == id)
        vm.forceTakeover(id)
        #expect(vm.takeovers.first?.phase == .blocked)
        #expect(owner.bindingStore.loadDocument().bindings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("gravdex").path))
        vm.waitForTakeover(id)
        #expect(vm.wireEditor == nil && vm.takeovers.first?.phase == .waiting)
        try FileManager.default.removeItem(at: busy)
        try await until { vm.takeovers.isEmpty }
        let wire = try #require(owner.bindingStore.loadDocument().bindings.first)
        #expect(wire.codex_thread_id == tid && wire.rules.discussionText == "Only \(tid)")
        #expect(wire.model == "m" && wire.reasoning_effort == "high" && wire.rules.discussionOnly)
        let log = try String(contentsOf: dir.appendingPathComponent("methods"))
        #expect(!log.contains("interrupt") && !log.contains("turn/start") && !log.contains("unsubscribe"))
    }

    @MainActor @Test func forceStopsOnlyTheSelectedDetachedTurnAndWaitsForItsCompletion() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let old = try connect(owner, "target", dir)
        let sibling = try owner.connectWire(threadId: "sibling", cwd: dir.path) {
            try owner.bindingStore.upsertBinding(agyId: "b", agyTitle: "A", codexId: "sibling", codexTitle: "T",
                                                 cwd: dir.path, model: nil, effort: nil)
        }
        for name in ["hold-target", "hold-sibling", "delay-interrupt"] {
            try Data().write(to: dir.appendingPathComponent(name))
        }
        func ask(_ wire: SessionBinding) -> Task<String, Error> {
            Task {
                // ask is synchronous. Blocking both cooperative executor threads
                // on small runners would prevent the test from releasing either.
                try await withCheckedThrowingContinuation { reply in
                    DispatchQueue.global(qos: .userInitiated).async {
                        reply.resume(with: Result {
                            let result = try owner.ask(prompt: "fixture", cwd: dir.path, model: nil, effort: nil,
                                                       threadId: wire.codex_thread_id, agyId: wire.agy_conversation_id, timeoutSec: 90)
                            return result["text"] as? String ?? ""
                        })
                    }
                }
            }
        }
        let one = ask(old), two = ask(sibling)
        try await until { owner.listActiveJobs().compactMap(\.turn_id).count == 2 }
        try owner.disconnectWire(old)
        let vm = GravdexViewModel(engine: owner)
        let id = try propose(vm, dir, "target")
        try await until { vm.takeovers.first?.phase == .blocked }
        let request = try #require(vm.takeovers.first)
        let turn = try #require(request.turn)
        #expect(!vm.requestDesktopRestart())
        let sessions = dir.appendingPathComponent("agy")
        let moved = dir.appendingPathComponent("new-project")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["conversations": [["id":"a", "project_id":"new", "workspace_path":moved.path]]]).write(to: sessions)
        #expect(throws: Error.self) { try owner.interruptForTakeover(turn, pair: request.pair) }
        try FileManager.default.removeItem(at: sessions)
        var wrong = request.pair.codex
        wrong.id = "other"
        try owner.interruptForTakeover(turn, pair: WireProposal(agy: request.pair.agy, codex: wrong))
        #expect(try !String(contentsOf: dir.appendingPathComponent("targets")).contains("interrupt"))
        vm.forceTakeover(id)
        vm.forceTakeover(id)
        try await until { FileManager.default.fileExists(atPath: dir.appendingPathComponent("interrupted-target").path) }
        #expect(owner.bindingStore.activeIDs == [sibling.id])
        try FileManager.default.removeItem(at: dir.appendingPathComponent("delay-interrupt"))
        try await until { vm.takeovers.isEmpty }
        let current = try #require(owner.bindingStore.loadDocument().bindings.first { $0.codex_thread_id == "target" })
        #expect(current.id != old.id)
        #expect(owner.buildRuntimeSnapshot().activeThreadIds == ["sibling"])
        #expect(await (try? one.value) == nil)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("hold-sibling"))
        #expect(try await two.value == "via owner")
        #expect(owner.bindingStore.listMessages(bindingId: sibling.id).last?.content == "via owner")
        #expect(owner.bindingStore.listMessages(bindingId: current.id).isEmpty)
        let targets = try String(contentsOf: dir.appendingPathComponent("targets")).split(separator: "\n")
        #expect(targets.filter { $0.hasPrefix("turn/interrupt") } == ["turn/interrupt target turn-target"])
        #expect(!targets.contains("thread/unsubscribe sibling -"))
    }

    @MainActor @Test func cancellingDuringResumeReleasesOnlyTheLateClaim() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let keep = try connect(owner, "keep", dir)
        let vm = GravdexViewModel(engine: owner)
        let delay = dir.appendingPathComponent("delay-late")
        try Data().write(to: delay)
        let id = try propose(vm, dir, "late", agyID: "b")
        let log = dir.appendingPathComponent("targets")
        try await until { (try? String(contentsOf: log).contains("thread/resume late")) == true }
        vm.cancelTakeover(id)
        try FileManager.default.removeItem(at: delay)
        try await until { (try? String(contentsOf: log).contains("thread/unsubscribe late")) == true }
        #expect(vm.takeovers.isEmpty && vm.wireEditor == nil)
        #expect(owner.bindingStore.activeIDs == [keep.id])
        #expect(try !String(contentsOf: log).contains("thread/unsubscribe keep"))
    }

    @MainActor @Test func waitingDoesNotBlockAnotherConnectionOrResurrectACancelledOne() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let busy = dir.appendingPathComponent("busy-t")
        try Data().write(to: busy)
        let vm = GravdexViewModel(engine: owner)
        let first = try propose(vm, dir, "t")
        try await until { vm.takeovers.first?.phase == .blocked }
        vm.waitForTakeover(first)
        let log = dir.appendingPathComponent("targets")
        func attempts() -> Int {
            (try? String(contentsOf: log).split(separator: "\n").filter { $0 == "thread/resume t -" }.count) ?? 0
        }
        try await until { attempts() >= 2 }
        _ = try propose(vm, dir, "other", agyID: "b")
        try await until { vm.selectedWire?.codex_thread_id == "other" }
        vm.cancelTakeover(first)
        let atCancellation = attempts()
        try FileManager.default.removeItem(at: busy)
        try await Task.sleep(nanoseconds: 2_200_000_000)
        #expect(vm.takeovers.isEmpty)
        #expect(attempts() == atCancellation)
        #expect(owner.bindingStore.loadDocument().bindings.map(\.codex_thread_id) == ["other"])
    }

    @MainActor @Test func aLateClaimCannotOverwriteANewerWireOrUndoPause() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let vm = GravdexViewModel(engine: owner)
        for tid in ["pause", "replace"] {
            let delay = dir.appendingPathComponent("delay-" + tid)
            try Data().write(to: delay)
            _ = try propose(vm, dir, tid, agyID: tid)
            try await until { (try? String(contentsOf: dir.appendingPathComponent("targets")).contains("thread/resume " + tid)) == true }
            if tid == "pause" {
                try owner.bindingStore.setConversationDisabled(agyId: tid, disabled: true)
            } else {
                _ = try owner.bindingStore.upsertBinding(agyId: tid, agyTitle: "New", codexId: tid, codexTitle: "New",
                                                          cwd: dir.path, model: "new", effort: nil)
            }
            try FileManager.default.removeItem(at: delay)
            try await until { vm.takeovers.isEmpty }
        }
        let current = owner.bindingStore.loadDocument()
        #expect(current.disabled_conversations.contains("pause"))
        #expect(current.bindings.count == 1 && current.bindings.first?.model == "new")
        #expect(current.bindings.first?.rules.delegate == true)
    }

    @MainActor @Test func quitCancelsAClaimStillWaitingForTheRegistryLock() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let vm = GravdexViewModel(engine: owner)
        let fd = open(owner.bindingStore.bindingsURL.path + ".lock", O_CREAT | O_RDWR, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        _ = try propose(vm, dir, "t")
        try await until { owner.ownsThread("t") }
        try await Task.sleep(nanoseconds: 100_000_000)
        vm.stopObserving()
        try #require(flock(fd, LOCK_UN) == 0)
        try await until { !owner.ownsThread("t") || !owner.bindingStore.activeIDs.isEmpty }
        #expect(owner.bindingStore.activeIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("gravdex").path))
    }

    @MainActor @Test func ownershipLostDuringSaveGetsAnotherRecoveryPass() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let close = dir.appendingPathComponent("close-once")
        try Data().write(to: close)
        _ = try owner.connectWire(threadId: "t", cwd: dir.path) {
            try FileManager.default.removeItem(at: close)
            for _ in 0..<500 where owner.ownsThread("t") { Thread.sleep(forTimeInterval: 0.01) }
            try #require(!owner.ownsThread("t"))
            // Run the first empty recovery scan explicitly before committing.
            owner.restoreWireOwnership()
            owner.setMCPListening(true)
            return try owner.bindingStore.upsertBinding(agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
                                                        cwd: dir.path, model: nil, effort: nil)
        }
        try await until { owner.ownsThread("t") }
    }

    @Test func ownershipPrecedesSavingAndOutlivesPause() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = try Self.stub(in: dir)
        let first = engine(dir, "first", binary: exe)
        defer { first.shutdown() }
        let busy = dir.appendingPathComponent("busy")
        try Data().write(to: busy)
        #expect(throws: Error.self) { try connect(first, "t", dir) }
        #expect(first.bindingStore.loadDocument().bindings.isEmpty)
        try FileManager.default.removeItem(at: busy)
        let wire = try connect(first, "t", dir)
        try first.bindingStore.setConversationDisabled(agyId: "a", disabled: true)
        #expect(first.buildRuntimeSnapshot().persistentThreads.map(\.threadId) == ["t"])
        #expect(first.listActiveJobs().isEmpty && first.bindingStore.listMessages(bindingId: wire.id).isEmpty)
        #expect(throws: Error.self) { try first.manageThreads(action: "close", threadId: "t") }
        #expect(throws: Error.self) { try first.manageThreads(action: "reset") }
        first.shutdown()
        let second = engine(dir, "first", binary: exe)
        defer { second.shutdown() }
        second.restoreWireOwnership()
        #expect(second.buildRuntimeSnapshot().persistentThreads.map(\.threadId) == ["t"])
        try second.disconnectWire(wire)
        #expect(second.buildRuntimeSnapshot().persistentThreads.isEmpty)
        #expect(second.bindingStore.loadDocument().bindings.isEmpty)
        #expect(throws: Error.self) {
            try second.connectWire(threadId: "u", cwd: dir.path) { throw POSIXError(.EIO) }
        }
        let methods = try String(contentsOf: dir.appendingPathComponent("methods")).split(separator: "\n")
        #expect(methods.filter { $0 == "thread/unsubscribe" }.count == 2)
        #expect(!methods.contains("turn/start"))
    }

    @Test func inlineCardPrecedesAnswerAndOnlyItsWireCanCollectIt() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let store = owner.bindingStore
        let a = try connect(owner, "t", dir)
        let b = try store.upsertBinding(agyId: "b", agyTitle: "B", codexId: "other", codexTitle: "T",
                                        cwd: dir.path, model: nil, effort: nil)
        let relay = StdioRelay(engine: owner)
        try relay.start()
        defer { relay.stop() }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = try builtCLI()
        child.arguments = ["--mcp-stdio", "--inline-cards"]
        child.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_BINDINGS_FILE": store.bindingsURL.path,
                             "CODEX_BIN": "/usr/bin/false", "PATH": "/usr/bin:/bin"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        let hold = dir.appendingPathComponent("hold-t")
        try Data().write(to: hold)
        defer {
            try? FileManager.default.removeItem(at: hold)
            try? input.fileHandleForWriting.close()
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        var sequence = 0
        func rpc(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
            sequence += 1
            var line = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method, "id": sequence, "params": params])
            line.append(10)
            try input.fileHandleForWriting.write(contentsOf: line)
            let file = output.fileHandleForReading
            var descriptor = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var data = Data()
            repeat {
                try #require(poll(&descriptor, 1, 5000) > 0)
                let chunk = file.availableData
                try #require(!chunk.isEmpty)
                data.append(chunk)
            } while data.last != 10
            let reply = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(reply["id"] as? Int == sequence)
            return try #require(reply["result"] as? [String: Any])
        }
        func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
            try rpc("tools/call", ["name": name, "arguments": args])
        }
        let tools = try #require(rpc("tools/list", [:])["tools"] as? [[String: Any]])
        for tool in tools where WireAccess.turns.contains(tool["name"] as? String ?? "") {
            #expect(tool["_meta"] != nil)
            #expect((tool["description"] as? String)?.contains("codex_wait_task") == true)
        }
        let prompt = "one\n<hello> & 你好"
        let args = try routedArguments(store, a, "codex_ask", ["prompt": prompt])
        var forged = args
        forged["prompt"] = "tampered"
        #expect(try call("codex_ask", forged)["isError"] as? Bool == true)
        let sent = try #require(call("codex_ask", args)["structuredContent"] as? [String: Any])
        #expect(sent["sent_prompt"] as? String == prompt && sent["text"] == nil)
        let ticket = try #require(sent["job_id"] as? String)
        func collect(_ wire: SessionBinding, _ name: String = "codex_wait_task") throws -> [String: Any] {
            try call(name, routedArguments(store, wire, name, ["job_id": ticket]))
        }
        #expect(try collect(b)["isError"] as? Bool == true)
        #expect(try collect(b, "codex_task_status")["isError"] as? Bool == true)
        #expect((try collect(a, "codex_task_status")["structuredContent"] as? [String: Any])?["status"] as? String == "running")
        try FileManager.default.removeItem(at: hold)
        let received = try #require(collect(a)["structuredContent"] as? [String: Any])
        #expect(received["text"] as? String == "via owner" && received["sent_prompt"] == nil)
        #expect(received["reply_to_prompt"] as? String == prompt)
        #expect(received["effective_sandbox"] as? String == "read-only")
        #expect(try collect(a)["isError"] as? Bool == true)
        #expect(store.listMessages(bindingId: a.id).map(\.content) == [prompt, "via owner"])
        #expect(store.listMessages(bindingId: b.id).isEmpty)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        #expect(child.terminationStatus == 0)
    }

    @Test func cardWaitCanResumeAndConcurrentWaitersReceiveOnlyOneCopy() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        let workers = DispatchGroup(), hold = dir.appendingPathComponent("hold-t")
        defer {
            try? FileManager.default.removeItem(at: hold)
            workers.wait()
            owner.shutdown()
        }
        let wire = try connect(owner, "t", dir)
        let cards = InlineCards(engine: owner, workers: workers)
        func request(_ tool: String, _ fields: [String: Any]) throws -> Data {
            let args = try routedArguments(owner.bindingStore, wire, tool, fields)
            return try JSONSerialization.data(withJSONObject: ["id": 1, "jsonrpc": "2.0", "method": "tools/call",
                "params": ["name": tool, "arguments": args] as [String: Any]])
        }
        @Sendable func call(_ data: Data) -> [String: Any] {
            let response = MCPDispatcher.process(data: data, engine: owner, cards: cards) as? [String: Any]
            return response?["result"] as? [String: Any] ?? [:]
        }
        try Data().write(to: hold)
        let send = try request("codex_run_task", ["prompt": "exact prompt", "sandbox": "read-only"])
        let receipt = try #require(call(send)["structuredContent"] as? [String: Any])
        let id = try #require(receipt["job_id"] as? String)
        let wait = try request("codex_wait_task", ["job_id": id, "max_wait_sec": 1])
        let timeout = try #require(call(wait)["structuredContent"] as? [String: Any])
        #expect(timeout["status"] as? String == "running" && timeout["job_id"] as? String == id)
        #expect(timeout["sent_prompt"] == nil && timeout["reply_to_prompt"] == nil)
        try FileManager.default.removeItem(at: hold)
        let winners = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let result = call(wait)
            if result["isError"] as? Bool == false {
                let data = result["structuredContent"] as? [String: Any]
                #expect(data?["text"] as? String == "via owner" && data?["reply_to_prompt"] as? String == "exact prompt")
                winners.signal()
            } else { #expect(result["structuredContent"] == nil) }
        }
        #expect(winners.wait(timeout: .now()) == .success)
        #expect(winners.wait(timeout: .now()) == .timedOut)
        let other = try #require(call(send)["structuredContent"] as? [String: Any])
        let stale = try #require(other["job_id"] as? String)
        workers.wait()
        _ = try owner.bindingStore.updateRules(id: wire.id, rules: WireRules(delegationText: "changed"))
        let refused = try call(request("codex_wait_task", ["job_id": stale]))
        #expect(refused["isError"] as? Bool == true && refused["structuredContent"] == nil)
    }

    @Test func nativeBackgroundCardKeepsItsRealJobAndRetiresTheTemporaryView() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let wire = try connect(owner, "t", dir)
        let cards = InlineCards(engine: owner, workers: DispatchGroup())
        func call(_ tool: String, _ fields: [String: Any]) throws -> [String: Any] {
            let args = try routedArguments(owner.bindingStore, wire, tool, fields)
            let params: [String: Any] = ["name": tool, "arguments": args]
            let envelope = MCPDispatcher.handleMessage(engine: owner, message: ["id": 1, "jsonrpc": "2.0",
                "method": "tools/call", "params": params], cards: cards).response
            return try #require(envelope?["result"] as? [String: Any])
        }
        let start = try call("codex_start_task", ["prompt": "async message", "sandbox": "read-only"])
        let receipt = try #require(start["structuredContent"] as? [String: Any])
        let id = try #require(receipt["job_id"] as? String)
        #expect(!id.hasPrefix("card-") && receipt["sent_prompt"] as? String == "async message")
        #expect(receipt["wait_command"] != nil)
        let result = try call("codex_wait_task", ["job_id": id, "max_wait_sec": 5])
        let pair = try #require(result["structuredContent"] as? [String: Any])
        #expect(pair["reply_to_prompt"] as? String == "async message")
        #expect((pair["result"] as? [String: Any])?["text"] as? String == "via owner")
        let view = try #require(receipt["receipt_view"] as? String)
        let retired = try cards.call(message: [:], name: "gravdex_receipt_view", args: ["view": view])
        #expect(retired["structuredContent"] as? [String: Bool] == ["retired": true])
        #expect(throws: Error.self) { try cards.call(message: [:], name: "gravdex_receipt_view", args: ["job_id": id]) }
        let helper = try #require(InlineCards.tools.first { $0["name"] as? String == "gravdex_receipt_view" })
        let meta = try #require(helper["_meta"] as? [String: Any])
        #expect((meta["ui"] as? [String: [String]])?["visibility"] == ["app"])
    }

    @Test func stdioChildUsesDesktopOwnerExactlyOnce() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = engine(dir, "A", binary: try Self.stub(in: dir))
        defer { owner.shutdown() }
        let wire = try connect(owner, "t", dir)
        let relay = StdioRelay(engine: owner)
        try relay.start()
        defer { relay.stop() }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = try builtCLI()
        child.arguments = ["--mcp-stdio"]
        child.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_BINDINGS_FILE": owner.bindingStore.bindingsURL.path,
                             "CODEX_BIN": "/usr/bin/false", "PATH": "/usr/bin:/bin"]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let args = try routedArguments(owner.bindingStore, wire, "codex_ask", ["prompt": "fixture"])
        var request = try JSONSerialization.data(withJSONObject: ["jsonrpc":"2.0","id":1,"method":"tools/call",
            "params":["name":"codex_ask","arguments":args] as [String:Any]])
        request.append(10)
        try input.fileHandleForWriting.write(contentsOf: request)
        try input.fileHandleForWriting.close()
        let response = try output.fileHandleForReading.readToEnd() ?? Data()
        child.waitUntilExit()
        #expect(child.terminationStatus == 0)
        let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        let result = reply?["result"] as? [String: Any]
        #expect((result?["structuredContent"] as? [String: Any])?["text"] as? String == "via owner")
        let methods = try String(contentsOf: dir.appendingPathComponent("methods")).split(separator: "\n")
        #expect(methods.filter { $0 == "thread/resume" }.count == 1)
        #expect(methods.filter { $0 == "turn/start" }.count == 1)
        try owner.disconnectWire(wire)
    }

    // Set only for an isolated, credential-free real CLI check. No model turns are started.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GRAVDEX_NATIVE_TEST"] == "1"))
    @MainActor func twoNativeServersEnforceExclusiveWriter() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = try #require(CodexDiscovery.findCodexBinary())
        let wrapper = dir.appendingPathComponent("codex-fixture")
        let home = dir.appendingPathComponent("private-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try #require(!cli.contains("'") && !home.path.contains("'"))
        let command = "#!/bin/sh\nexec /usr/bin/env -i PATH=/usr/bin:/bin HOME='\(home.path)' CODEX_HOME='\(home.path)' '\(cli)' \"$@\"\n"
        try Data(command.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let binary = wrapper.path
        let a = engine(dir, "A", binary: binary), b = engine(dir, "B", binary: binary)
        defer { a.shutdown(); b.shutdown() }
        let tid = try a.createCodexThread(cwd: dir.path, name: "Fixture").id
        #expect(a.buildRuntimeSnapshot().persistentThreads.isEmpty)
        let first = try connect(a, tid, dir)
        func requireBusy(_ engine: CodexEngine, _ target: String) {
            do { _ = try connect(engine, target, dir); Issue.record("Two writers acquired the same thread") }
            catch { #expect((error as NSError).code == 409) }
        }
        let other = try a.createCodexThread(cwd: dir.path, name: "Fixture").id
        let sibling = try a.connectWire(threadId: other, cwd: dir.path) {
            try a.bindingStore.upsertBinding(agyId: "b", agyTitle: "A", codexId: other, codexTitle: "T",
                                             cwd: dir.path, model: nil, effort: nil)
        }
        requireBusy(b, tid)
        let vm = GravdexViewModel(engine: b)
        let id = try propose(vm, dir, tid)
        try await until { vm.takeovers.first?.phase == .blocked }
        #expect(vm.takeovers.first?.turn == nil)
        vm.forceTakeover(id)
        vm.waitForTakeover(id)
        requireBusy(b, other)
        try a.disconnectWire(first)
        try await until { vm.takeovers.isEmpty }
        let second = try #require(b.bindingStore.loadDocument().bindings.first)
        #expect(second.codex_thread_id == tid)
        requireBusy(a, tid)
        requireBusy(b, other)
        try b.disconnectWire(second)
        let third = try connect(a, tid, dir)
        #expect(first.id != third.id)
        try a.disconnectWire(third)
        requireBusy(b, other)
        try a.disconnectWire(sibling)
    }
}
