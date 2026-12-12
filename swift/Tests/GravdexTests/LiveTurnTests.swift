import Foundation
import Testing
@testable import GravdexCore

struct LiveTurnTests {
    @Test func synchronousTimeoutContract() throws {
        for tool in ["codex_ask", "codex_run_task"] {
            let schema = MCPDispatcher.toolsSchema.first { $0["name"] as? String == tool }
            let input = schema?["inputSchema"] as? [String: Any]
            let properties = input?["properties"] as? [String: Any]
            let timeout = try #require(properties?["timeout_sec"] as? [String: Any])
            #expect(timeout["maximum"] as? Int == 7200)
            #expect(timeout["default"] as? Int == 1800)
        }
    }

    private static func request(port: UInt16, tool: String, arguments: [String: Any] = [:]) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        req.httpMethod = "POST"
        req.timeoutInterval = ProcessInfo.processInfo.environment["GRAVDEX_LONG_TEST"] == "1" ? 660 : 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments] as [String: Any]
        ])
        let (data, response) = try await session.data(for: req)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        return data
    }

    private static func result(_ data: Data) throws -> [String: Any] {
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try #require(reply?["result"] as? [String: Any])
    }

    // Keep a genuine stdio request pending while querying the same engine
    // through the dashboard and MCP, without contacting a model.
    @Test(arguments: ["codex_ask", "codex_run_task", "codex_start_task", "progress-only", "deltas", "crash", "partial", "empty"])
    func thinkingTimerFollowsLiveTurn(_ scenario: String) async throws {
        let tool = scenario.hasPrefix("codex_") ? scenario : "codex_ask"
        let failed = ["progress-only", "crash", "partial", "empty"].contains(scenario)
        let longRun = scenario == "codex_ask" && ProcessInfo.processInfo.environment["GRAVDEX_LONG_TEST"] == "1"
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("codex")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        def emit(o):
            print(json.dumps(o), flush=True)
        for raw in sys.stdin:
            r = json.loads(raw)
            if "id" not in r: continue
            method = r.get("method")
            result = {}
            if method == "account/read": result = {"account":{"type":"chatgpt"}}
            if method in ("thread/resume","thread/start"): result = {"thread":{"id":"t","cwd":str(root)}}
            if method == "turn/start": result = {"turn":{"id":"turn-1"}}
            emit({"id":r["id"],"result":result})
            if method != "turn/start": continue
            params = {"threadId":"t","turnId":"turn-1"}
            scenario = r["params"]["input"][0]["text"]
            if scenario != "empty":
                msg = {"type":"agentMessage","id":"p","phase":"commentary","text":"progress"}
                emit({"method":"item/started","params":dict(params,item=msg)})
                emit({"method":"item/agentMessage/delta","params":dict(params,itemId="p",delta="progress")})
                if scenario != "partial": emit({"method":"item/completed","params":dict(params,item=msg)})
            emit({"method":"item/started","params":dict(params, item={"type":"reasoning","id":"r"})})
            (root/"started").touch()
            for i in range(6600):
                if (root/"finish").exists(): break
                if i and i % 300 == 0:
                    emit({"method":"item/started","params":dict(params,item={"type":"reasoning","id":str(i)})})
                time.sleep(.1)
            if scenario == "crash": sys.exit(2)
            if scenario == "deltas":
                emit({"method":"item/agentMessage/delta","params":dict(params,itemId="a",delta="最终答复 ✓")})
            elif scenario not in ("progress-only", "partial", "empty"):
                emit({"method":"item/completed","params":dict(params,item={"type":"agentMessage","id":"a","phase":"final_answer","text":"最终答复 ✓"})})
            emit({"method":"turn/completed","params":dict(params, turn={"id":"turn-1","status":"completed"})})
        """#
        try Data(script.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let bindings = BindingStore(bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"),
                                    runtimeCtxURL: dir.appendingPathComponent("r"),
                                    projectsDir: dir.appendingPathComponent("projects"), databaseURL: dir.appendingPathComponent("db"),
                                    annotationsDir: dir.appendingPathComponent("annotations"), syncEnabled: false)
        let wire = try bindings.upsertBinding(agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
                                              cwd: dir.path, model: "m", effort: "high")
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
                                 bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"),
                                 configURL: dir.appendingPathComponent("config.toml"), binaryLookup: { exe.path })
        defer { engine.shutdown() }
        let server = LocalMCPHTTPServer(engine: engine, port: 0)
        try server.start()
        defer { server.stop() }
        let port = server.boundPort
        let finish = dir.appendingPathComponent("finish")
        defer { try? Data().write(to: finish) }
        let arguments = try routedArguments(bindings, wire, tool, ["prompt": scenario])
        let call = Task.detached {
            try await Self.request(port: port, tool: tool, arguments: arguments)
        }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: dir.appendingPathComponent("started").path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("started").path))
        try #require(engine.buildRuntimeSnapshot().activeThreadIds.contains("t"))
        for _ in 0..<50 where engine.listActiveJobs().first?.orbPhase != .thinking {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initial = engine.listMergedJobs().1
        let observer = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                   telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
                                   bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"),
                                   configURL: dir.appendingPathComponent("config.toml"), binaryLookup: { nil })
        defer { observer.shutdown() }
        #expect(initial.count == 1 && initial.first?.orbPhase == .thinking)
        #expect(engine.listActiveJobs().count == 1)
        let status = try Self.result(await Self.request(port: port, tool: "codex_open_status", arguments: routedArguments(bindings, wire, "codex_open_status")))["structuredContent"] as? [String: Any]
        let tasks = status?["active_tasks"] as? [[String: Any]]
        #expect(tasks?.count == 1 && tasks?.first?["job_id"] as? String == initial.first?.job_id)
        let jobs = try Self.result(await Self.request(port: port, tool: "codex_list_jobs", arguments: routedArguments(bindings, wire, "codex_list_jobs")))["structuredContent"] as? [String: Any]
        #expect(jobs?["running_count"] as? Int == 1)
        try await Task.sleep(nanoseconds: longRun ? 605_000_000_000 : 120_000_000)
        let later = engine.listMergedJobs().1
        #expect((later.first?.elapsed_ms ?? 0) > (initial.first?.elapsed_ms ?? 0))
        let remote = observer.listMergedJobs().1.first
        #expect(remote?.job_id == initial.first?.job_id && remote?.orbPhase == .thinking)
        #expect((remote?.elapsed_ms ?? 0) > (initial.first?.elapsed_ms ?? 0))
        let snapshot = engine.buildRuntimeSnapshot(sampleProcess: false)
        await MainActor.run {
            let vm = GravdexViewModel(engine: engine, language: .zh)
            vm.apply(UIStateSnapshot(stats: TelemetryStats(), jobs: later, quota: nil, sampledProcess: false,
                                     runtime: snapshot, bindings: [wire], sessions: [], messages: []))
            #expect(vm.runningJobs.first?.thread_id == "t" && vm.refreshInterval == 1)
            #expect(vm.runningJob(for: wire)?.canCancel == (tool == "codex_start_task"))
            var reconnected = wire
            reconnected.id = "other"
            #expect(vm.runningJob(for: reconnected) == nil)
            #expect(GravdexFmt.elapsedClock(65_999) == "01:05" && GravdexFmt.elapsedClock(3_600_000) == "1:00:00")
        }
        let jobsFolder = dir.appendingPathComponent("gravdex/\(wire.id)/jobs")
        if tool == "codex_start_task" {
            // The parent wire is still writable. Losing write access to jobs/
            // must not leave the CLI waiting on an obsolete running record.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: jobsFolder.path)
        }
        defer {
            if tool == "codex_start_task" {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: jobsFolder.path)
            }
        }
        try Data().write(to: finish)
        let result = try Self.result(await call.value)
        #expect(result["isError"] as? Bool == failed)
        let text = (result["content"] as? [[String: String]])?.first?["text"] ?? ""
        if !failed && tool != "codex_start_task" {
            let content = result["structuredContent"] as? [String: Any]
            #expect(content?["text"] as? String == "最终答复 ✓")
            #expect(text.hasSuffix("最终答复 ✓") && !text.contains("progress"))
            if longRun { #expect((content?["duration_ms"] as? Int ?? 0) >= 605_000) }
        }
        for _ in 0..<500 where !engine.listActiveJobs().isEmpty || engine.listMergedJobs().0.totalCalls == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<100 where bindings.listMessages(bindingId: wire.id).count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let messages = bindings.listMessages(bindingId: wire.id)
        #expect(messages.count == 2 && messages.last?.direction == "codex_to_agy")
        #expect(messages.last?.status == (failed ? "failed" : "completed"))
        if !failed { #expect(messages.last?.content == "最终答复 ✓") }
        let (stats, history) = engine.listMergedJobs()
        #expect(stats.totalCalls == 1 && history.count == 1 && history.first?.status == (failed ? "failed" : "completed"))
        #expect(initial.first?.job_id == history.first?.job_id)
        #expect(engine.listActiveJobs().isEmpty && engine.buildRuntimeSnapshot().activeThreadIds.isEmpty)
        #expect(engine.buildRuntimeSnapshot().activeWriters.isEmpty)
        if tool == "codex_start_task" {
            let id = try #require(initial.first?.job_id)
            let files = JobFileStore(dir: dir.appendingPathComponent("jobs"), bindings: bindings)
            var reply = ""
            let code = CLISubcommands.runWait(jobId: id, timeout: 1.5, store: files, conversation: "a", binding: wire.id, output: { reply = $0 })
            #expect(code == 0 && reply.contains("最终答复 ✓"))
        }
        #expect(observer.listActiveJobs().isEmpty)
        if scenario == "codex_ask" {
            let finished = try #require(history.first)
            let other = try bindings.upsertBinding(agyId: "b", agyTitle: "B", codexId: "u", codexTitle: "U",
                                                  cwd: dir.path, model: "m", effort: "high")
            let wrong = dir.appendingPathComponent("gravdex/\(other.id)/jobs")
            try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: true)
            try GravdexPaths.atomicWriteJSON(finished, to: wrong.appendingPathComponent(finished.job_id + ".json"))
            try bindings.deleteBinding(id: wire.id)
            #expect(throws: Error.self) { try observer.taskStatus(jobId: finished.job_id) }
            #expect(observer.listMergedJobs().1.isEmpty)
        }
    }
}
