import Foundation
import Testing
@testable import GravdexCore

func wireText(_ wire: SessionBinding) throws -> String {
    try String(contentsOf: URL(fileURLWithPath: wire.cwd).appendingPathComponent("gravdex/\(wire.id)/rules.md"))
}

func routedArguments(_ store: BindingStore, _ wire: SessionBinding, _ tool: String,
                     _ args: [String: Any] = [:], eager: Bool = false) throws -> [String: Any] {
    let wrapped: [String: Any] = ["ServerName": "codex", "ToolName": tool, "Arguments": args]
    let call: [String: Any] = ["name": eager ? "mcp_codex_" + tool : "call_mcp_tool", "args": eager ? args : wrapped]
    _ = try store.changedInstructions(conversation: wire.agy_conversation_id, cwd: wire.cwd)
    let reply = CLISubcommands.handlePreToolAutoWire(
        payload: ["conversationId": wire.agy_conversation_id, "cwd": wire.cwd, "toolCall": call], store: store)
    guard let overwrite = reply["overwrite"] as? [String: Any],
          let result = eager ? overwrite : overwrite["Arguments"] as? [String: Any] else { throw POSIXError(.EACCES) }
    return result
}

struct WireIsolationTests {
    @Test func fastClientAndAppUseTheSameRegistry() {
        let privateName = "/private/tmp/gravdex-bindings.json"
        let appName = URL(fileURLWithPath: privateName).standardizedFileURL.path
        #expect(RelaySocket.path(for: privateName) == RelaySocket.path(for: appName))
        #expect(RelaySocket.path(for: privateName) != RelaySocket.path(for: appName + ".other"))
    }

    @Test func conversationCardIsStaticAndOnlyRendersResults() throws {
        let uri = "ui://gravdex/codex-reply.html"
        for tool in MCPDispatcher.toolsSchema {
            let name = try #require(tool["name"] as? String)
            let meta = tool["_meta"] as? [String: Any]
            let view = meta?["ui"] as? [String: String]
            if ["codex_ask", "codex_run_task", "codex_wait_task", "codex_task_status"].contains(name) {
                #expect(view?["resourceUri"] == uri)
            } else { #expect(view == nil) }
        }
        func resource(_ url: String) -> [String: Any] {
            MCPDispatcher.handleMessage(engine: .shared, message: ["id": 1, "method": "resources/read",
                "jsonrpc": "2.0", "params": ["uri": url]]).response ?? [:]
        }
        #expect(resource("file:///tmp/wire")["error"] != nil)
        let result = try #require(resource(uri)["result"] as? [String: Any])
        let item = try #require((result["contents"] as? [[String: Any]])?.first)
        #expect(item["mimeType"] as? String == "text/html;profile=mcp-app")
        let html = try #require(item["text"] as? String)
        #expect(html.contains("ui/notifications/tool-result"))
        #expect(!html.contains("innerHTML") && !html.contains("fetch(") && !html.contains("wire_proof"))
    }

    @Test func twoMatchingProjectsReturnOnlyTheCallersReply() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = try ThreadOwnershipTests.stub(in: dir)
        let store = BindingStore(bindingsURL: dir.appendingPathComponent("bindings"), agySessionsURL: dir.appendingPathComponent("sessions"),
                                 runtimeCtxURL: dir.appendingPathComponent("receipts"),
                                 projectsDir: dir, databaseURL: dir.appendingPathComponent("db"), annotationsDir: dir.appendingPathComponent("notes"))
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")), bindingStore: store,
                                 quotaURL: dir.appendingPathComponent("q"), configURL: dir.appendingPathComponent("defaults"), binaryLookup: { binary })
        defer { engine.shutdown() }
        func pair(_ id: String) throws -> SessionBinding {
            try store.upsertBinding(agyId: id, agyTitle: "same", codexId: "thread-" + id, codexTitle: "same",
                                    cwd: dir.path, model: nil, effort: nil, rules: WireRules(delegationText: "private-" + id))
        }
        let a = try pair("a"), b = try pair("b")
        func call(_ tool: String, _ args: [String: Any]) throws -> [String: Any] {
            let request: [String: Any] = ["jsonrpc": "2.0", "method": "tools/call", "id": 42, "params": ["name": tool, "arguments": args]]
            let data = try JSONSerialization.data(withJSONObject: request)
            let rpc = try #require(MCPDispatcher.process(data: data, engine: engine) as? [String: Any])
            return try #require(rpc["result"] as? [String: Any])
        }
        #expect(Set(MCPDispatcher.toolsSchema.compactMap { $0["name"] as? String }) == WireAccess.scoped)
        for tool in WireAccess.scoped {
            #expect(try call(tool, [:])["isError"] as? Bool == true)
        }
        let question = try routedArguments(store, a, "codex_ask", ["prompt": "only-a"], eager: true)
        #expect(question["thread_id"] as? String == a.codex_thread_id)
        for field in ["prompt","agy_conversation_id","binding_id","cwd","wire_proof","thread_id"] {
            var bad = question
            bad[field] = "b"
            #expect(try call("codex_ask", bad)["isError"] as? Bool == true)
        }
        #expect(try call("codex_run_task", question)["isError"] as? Bool == true)
        try Data().write(to: dir.appendingPathComponent("hold-thread-b"))
        defer { try? FileManager.default.removeItem(at: dir.appendingPathComponent("hold-thread-b")) }
        let start = try call("codex_start_task", routedArguments(store, b, "codex_start_task", ["prompt": "only-b", "sandbox": "read-only"]))
        let job = try #require((start["structuredContent"] as? [String: Any])?["job_id"] as? String)
        let reply = try call("codex_ask", question)
        let result = try #require(reply["structuredContent"] as? [String: Any])
        #expect(result["text"] as? String == "via owner" && result["thread_id"] as? String == a.codex_thread_id)
        for tool in WireAccess.jobs {
            #expect(try call(tool, routedArguments(store, a, tool, ["job_id": job]))["isError"] as? Bool == true)
        }
        for tool in ["codex_list_jobs","codex_open_status","codex_open_monitor","codex_manage_threads"] {
            let res = try call(tool, routedArguments(store, a, tool, tool == "codex_manage_threads" ? ["action": "list"] : [:]))
            #expect(res["isError"] as? Bool == false)
            let string = String(decoding: try JSONSerialization.data(withJSONObject: res), as: UTF8.self)
            #expect(!string.contains("only-b") && !string.contains("private-b") && !string.contains(b.id) && !string.contains(job))
        }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("hold-thread-b"))
        let wait = try call("codex_wait_task", routedArguments(store, b, "codex_wait_task", ["job_id": job, "max_wait_sec": 5]))
        let finished = try #require(wait["structuredContent"] as? [String: Any])
        #expect(finished["status"] as? String == "completed" && finished["thread_id"] as? String == b.codex_thread_id)
        #expect((finished["result"] as? [String: Any])?["text"] as? String == "via owner")
        let files = JobFileStore(dir: dir.appendingPathComponent("jobs"), bindings: store)
        #expect(CLISubcommands.runWait(jobId: job, timeout: 1, store: files, output: { _ in }) == 2)
        #expect(CLISubcommands.runWait(jobId: job, timeout: 1, store: files, conversation: "a", binding: b.id, output: { _ in }) == 2)
        #expect(store.listMessages(bindingId: a.id).filter { $0.content.hasPrefix("only-") }.map(\.content) == ["only-a"])
        #expect(store.listMessages(bindingId: b.id).filter { $0.content.hasPrefix("only-") }.map(\.content) == ["only-b"])
        _ = try store.updateRules(id: a.id, rules: WireRules(delegationText: "revised"))
        #expect(try call("codex_ask", question)["isError"] as? Bool == true)
        let stale = try routedArguments(store, a, "codex_open_status")
        try store.deleteBinding(id: a.id)
        let again = try pair("a")
        #expect(again.id != a.id)
        #expect(try call("codex_open_status", stale)["isError"] as? Bool == true)
        #expect(try call("codex_open_status", routedArguments(store, again, "codex_open_status"))["isError"] as? Bool == false)
    }

    @Test func changingModelEffortAndSpeedIsSeamlessAcrossHooksAndInlineCards() throws {
        // 1. MCP tool schemas (both base and inline-cards) must accept newer Codex reasoning efforts such as "persistent".
        for catalog in [MCPDispatcher.toolsSchema, InlineCards.tools] {
            for tool in WireAccess.turns {
                let def = try #require(catalog.first { $0["name"] as? String == tool })
                let input = try #require(def["inputSchema"] as? [String: Any])
                let props = try #require(input["properties"] as? [String: Any])
                let effortSchema = try #require(props["reasoning_effort"] as? [String: Any])
                #expect(effortSchema["type"] as? String == "string")
                #expect(effortSchema["minLength"] as? Int == 1)
                #expect(effortSchema["enum"] == nil)
            }
        }
        #expect(EffortSignalBars.barLevel(for: "none") == 0)
        #expect(EffortSignalBars.barLevel(for: "minimal") == 1)
        #expect(EffortSignalBars.barLevel(for: "low") == 1)
        #expect(EffortSignalBars.barLevel(for: "medium") == 2)
        #expect(EffortSignalBars.barLevel(for: "high") == 3)
        #expect(EffortSignalBars.barLevel(for: "persistent") == 4)

        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("turns.jsonl")
        let exe = dir.appendingPathComponent("codex-stub")
        let program = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        turn_count = 0
        def emit(o):
            print(json.dumps(o), flush=True)
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            result = {}
            if method == "account/read": result = {"account": {"type": "chatgpt"}}
            if method in ("thread/resume", "thread/start"): result = {"thread": {"id": "t", "cwd": str(root)}}
            if method == "turn/start":
                turn_count += 1
                with (root / "turns.jsonl").open("a") as f:
                    print(json.dumps(req["params"]), file=f)
                (root / f"started-{turn_count}").touch()
                result = {"turn": {"id": str(req["id"])}}
            emit({"id": req["id"], "result": result})
            if method == "turn/start":
                hold = root / "hold-turn"
                deadline = time.monotonic() + 10
                while hold.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                emit({"method": "item/completed", "params": {"threadId": "t", "item": {"type": "agentMessage", "phase": "final_answer", "text": "reply-" + str(req["id"])}}})
                emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": str(req["id"]), "status": "completed"}}})
        """#
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = BindingStore(
            bindingsURL: dir.appendingPathComponent("bindings"),
            agySessionsURL: dir.appendingPathComponent("sessions"),
            runtimeCtxURL: dir.appendingPathComponent("receipts"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("db"),
            annotationsDir: dir.appendingPathComponent("notes")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
            bindingStore: store,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { exe.path }
        )
        final class CancelFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func cancel() { lock.withLock { value = true } }
            var isCancelled: Bool { lock.withLock { value } }
        }
        let workers = DispatchGroup()
        let scheduled = DispatchGroup()
        let cancelScheduled = CancelFlag()
        defer {
            cancelScheduled.cancel()
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("hold-turn"))
            scheduled.wait()
            workers.wait()
            engine.shutdown()
        }

        func waitForFile(_ url: URL, timeout: TimeInterval = 5) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while !FileManager.default.fileExists(atPath: url.path) && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            try #require(FileManager.default.fileExists(atPath: url.path))
        }

        func scheduleTracked(after delay: TimeInterval, _ block: @escaping @Sendable () -> Void) {
            scheduled.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                defer { scheduled.leave() }
                if !cancelScheduled.isCancelled { block() }
            }
        }

        let wire = try store.upsertBinding(
            agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
            cwd: dir.path, model: "gpt-6.2-sol", effort: "high", serviceTier: "default"
        )
        // Initial PreInvocation registers the wire instructions once.
        let initialInstructions = try store.changedInstructions(conversation: "a", cwd: dir.path)
        #expect(initialInstructions != nil)

        func preTool(_ tool: String, _ args: [String: Any], eager: Bool = true) -> [String: Any] {
            let call: [String: Any] = eager
                ? ["name": "mcp_codex_" + tool, "args": args]
                : ["name": "call_mcp_tool", "args": ["ServerName": "codex", "ToolName": tool, "Arguments": args]]
            return CLISubcommands.handlePreToolAutoWire(
                payload: ["conversationId": "a", "cwd": dir.path, "toolCall": call],
                store: store
            )
        }

        let cards = InlineCards(engine: engine, workers: workers)
        func mcpCall(_ tool: String, _ args: [String: Any], useCards: Bool = true) throws -> [String: Any] {
            let msg: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": tool, "arguments": args] as [String: Any]
            ]
            let data = try JSONSerialization.data(withJSONObject: msg)
            let rpc = try #require(MCPDispatcher.process(data: data, engine: engine, cards: useCards ? cards : nil) as? [String: Any])
            return try #require(rpc["result"] as? [String: Any])
        }

        // 2. Mid-turn config change (without a new PreInvocation): PreToolUse must still allow seamlessly.
        _ = try store.updateBindingConfig(id: wire.id, model: "gpt-6.3-astra", effort: "xhigh", serviceTier: "priority")
        let midTurnHook = preTool("codex_ask", ["prompt": "mid-turn"])
        #expect(midTurnHook["decision"] as? String == "allow")
        #expect(try store.changedInstructions(conversation: "a", cwd: dir.path) == nil)
        let midTurnArgs = try #require(midTurnHook["overwrite"] as? [String: Any])
        #expect(midTurnArgs["model"] as? String == "gpt-6.3-astra")
        #expect(midTurnArgs["reasoning_effort"] as? String == "xhigh")
        #expect(midTurnArgs["service_tier"] as? String == "priority")

        // Post-hook tampering of signed model/effort/tier fields must still fail HMAC verification.
        for (field, forged) in [("model", "tampered"), ("reasoning_effort", "low"), ("service_tier", "default")] {
            var bad = midTurnArgs
            bad[field] = forged
            #expect(try mcpCall("codex_ask", bad, useCards: false)["isError"] as? Bool == true)
        }

        // 3. Config change between PreToolUse signing and MCP WireAccess.verified must NOT fail with 403.
        _ = try store.updateBindingConfig(id: wire.id, model: "gpt-6.3-astra", effort: "persistent", serviceTier: "default")
        let inTransitResult = try mcpCall("codex_ask", midTurnArgs, useCards: false)
        #expect(inTransitResult["isError"] as? Bool == false)
        let inTransitContent = try #require(inTransitResult["structuredContent"] as? [String: Any])
        #expect(inTransitContent["model"] as? String == "gpt-6.3-astra")
        #expect(inTransitContent["reasoning_effort"] as? String == "persistent")
        #expect(inTransitContent["service_tier"] as? String == "default")

        // 4. Config change while an InlineCards codex_ask turn is in flight must NOT break codex_wait_task.
        let hold = dir.appendingPathComponent("hold-turn")
        try Data().write(to: hold)
        let askHook = preTool("codex_ask", ["prompt": "in-flight-ask"])
        #expect(askHook["decision"] as? String == "allow")
        let askArgs = try #require(askHook["overwrite"] as? [String: Any])
        let askReceipt = try mcpCall("codex_ask", askArgs, useCards: true)
        #expect(askReceipt["isError"] as? Bool == false)
        let cardJobId = try #require((askReceipt["structuredContent"] as? [String: Any])?["job_id"] as? String)
        try waitForFile(dir.appendingPathComponent("started-2"))

        // User changes model, effort, and speed while Codex is still working.
        _ = try store.updateBindingConfig(id: wire.id, model: "gpt-6.2-astra", effort: "max", serviceTier: "priority")

        // PreToolUse for codex_wait_task must succeed without a new PreInvocation.
        let waitHook = preTool("codex_wait_task", ["job_id": cardJobId, "max_wait_sec": 5])
        #expect(waitHook["decision"] as? String == "allow")
        let waitArgs = try #require(waitHook["overwrite"] as? [String: Any])

        // Even a second config change while codex_wait_task is actively waiting must succeed when pair() runs.
        scheduleTracked(after: 0.08) {
            _ = try? store.updateBindingConfig(id: wire.id, model: "gpt-6.3-astra", effort: "persistent", serviceTier: "priority")
            try? FileManager.default.removeItem(at: hold)
        }
        let waitResult = try mcpCall("codex_wait_task", waitArgs, useCards: true)
        scheduled.wait()
        #expect(waitResult["isError"] as? Bool == false)
        let waitContent = try #require(waitResult["structuredContent"] as? [String: Any])
        #expect(waitContent["reply_to_prompt"] as? String == "in-flight-ask")
        #expect((waitContent["text"] as? String)?.hasPrefix("reply-") == true)

        // 5. Same seamless behavior for async codex_start_task + codex_wait_task across config edits.
        try Data().write(to: hold)
        let startHook = preTool("codex_start_task", ["prompt": "in-flight-start", "sandbox": "read-only"], eager: false)
        #expect(startHook["decision"] as? String == "allow")
        let startArgs = try #require((startHook["overwrite"] as? [String: Any])?["Arguments"] as? [String: Any])
        let startReceipt = try mcpCall("codex_start_task", startArgs, useCards: true)
        #expect(startReceipt["isError"] as? Bool == false)
        let asyncJobId = try #require((startReceipt["structuredContent"] as? [String: Any])?["job_id"] as? String)
        try waitForFile(dir.appendingPathComponent("started-3"))
        _ = try store.updateBindingConfig(id: wire.id, model: "gpt-6.2-sol", effort: "low", serviceTier: "default")
        let asyncWaitHook = preTool("codex_wait_task", ["job_id": asyncJobId, "max_wait_sec": 5])
        #expect(asyncWaitHook["decision"] as? String == "allow")
        let asyncWaitArgs = try #require(asyncWaitHook["overwrite"] as? [String: Any])
        scheduleTracked(after: 0.05) {
            try? FileManager.default.removeItem(at: hold)
        }
        let asyncWaitResult = try mcpCall("codex_wait_task", asyncWaitArgs, useCards: true)
        scheduled.wait()
        #expect(asyncWaitResult["isError"] as? Bool == false)
        #expect((asyncWaitResult["structuredContent"] as? [String: Any])?["reply_to_prompt"] as? String == "in-flight-start")
        let drainDeadline = ProcessInfo.processInfo.systemUptime + 3
        while !engine.listActiveJobs().isEmpty && ProcessInfo.processInfo.systemUptime < drainDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }

        // Verify all three turns executed with the expected authoritative configs.
        let turnLines = try Data(contentsOf: log).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        #expect(turnLines.count == 3)
        #expect(turnLines[0]["model"] as? String == "gpt-6.3-astra" && turnLines[0]["effort"] as? String == "persistent" && turnLines[0]["serviceTier"] as? String == "default")
        #expect(turnLines[1]["model"] as? String == "gpt-6.3-astra" && turnLines[1]["effort"] as? String == "persistent" && turnLines[1]["serviceTier"] as? String == "default")
        #expect(turnLines[2]["model"] as? String == "gpt-6.3-astra" && turnLines[2]["effort"] as? String == "persistent" && turnLines[2]["serviceTier"] as? String == "priority")

        // 6. Security boundary remains intact: changing collaboration rules STILL requires PreInvocation refresh.
        _ = try store.updateRules(id: wire.id, rules: WireRules(delegate: false, discuss: true))
        #expect(preTool("codex_ask", ["prompt": "after-rule-change"])["decision"] as? String == "deny")
        #expect(try store.changedInstructions(conversation: "a", cwd: dir.path) != nil)
        #expect(preTool("codex_ask", ["prompt": "after-rule-refresh"])["decision"] as? String == "allow")
        #expect(preTool("codex_run_task", ["prompt": "blocked-in-discuss"], eager: false)["decision"] as? String == "deny")
    }

    @Test func stdioInlineCardsProcessHotSwapsConfigWithoutRestart() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("turns.jsonl")
        let exe = dir.appendingPathComponent("codex-stub")
        let program = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        turn_count = 0
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            result = {}
            if method == "account/read": result = {"account": {"type": "chatgpt"}}
            if method in ("thread/resume", "thread/start"): result = {"thread": {"id": "t", "cwd": str(root)}}
            if method == "turn/start":
                turn_count += 1
                with (root / "turns.jsonl").open("a") as f:
                    print(json.dumps(req["params"]), file=f)
                (root / f"started-{turn_count}").touch()
                result = {"turn": {"id": str(req["id"])}}
            print(json.dumps({"id": req["id"], "result": result}), flush=True)
            if method == "turn/start":
                hold = root / f"hold-{turn_count}"
                deadline = time.monotonic() + 10
                while hold.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                print(json.dumps({"method": "item/completed", "params": {"threadId": "t", "item": {"type": "agentMessage", "phase": "final_answer", "text": "ok-" + str(req["id"])}}}), flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": str(req["id"]), "status": "completed"}}}), flush=True)
        """#
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = BindingStore(
            bindingsURL: dir.appendingPathComponent("bindings"),
            agySessionsURL: dir.appendingPathComponent("sessions"),
            runtimeCtxURL: dir.appendingPathComponent("receipts"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("db"),
            annotationsDir: dir.appendingPathComponent("notes")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
            bindingStore: store,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { exe.path }
        )
        defer { engine.shutdown() }
        let wire = try engine.connectWire(threadId: "t", cwd: dir.path) {
            try store.upsertBinding(
                agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
                cwd: dir.path, model: "gpt-6.2-sol", effort: "high", serviceTier: "default"
            )
        }
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)

        let relay = StdioRelay(engine: engine)
        try relay.start()
        defer { relay.stop() }

        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = try builtCLI()
        child.arguments = ["--mcp-stdio", "--inline-cards"]
        child.environment = [
            "GRAVDEX_CONFIG_DIR": dir.path,
            "GRAVDEX_BINDINGS_FILE": store.bindingsURL.path,
            "CODEX_BIN": "/usr/bin/false",
            "PATH": "/usr/bin:/bin",
        ]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        let reader = output.fileHandleForReading
        var buffer = Data()
        func sendAndRead(_ obj: [String: Any]) throws -> [String: Any] {
            let expectedId = obj["id"] as? Int
            var line = try JSONSerialization.data(withJSONObject: obj)
            line.append(10)
            try input.fileHandleForWriting.write(contentsOf: line)
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            while true {
                if let nl = buffer.firstIndex(of: 10) {
                    let row = buffer[..<nl]
                    buffer.removeSubrange(...nl)
                    let reply = try #require(try JSONSerialization.jsonObject(with: row) as? [String: Any])
                    if let expectedId { #expect(reply["id"] as? Int == expectedId) }
                    return reply
                }
                let remainingMs = Int32(max(1, min(5000, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))))
                try #require(ProcessInfo.processInfo.systemUptime < deadline)
                descriptor.revents = 0
                let ready = poll(&descriptor, 1, remainingMs)
                if ready < 0 && errno == EINTR { continue }
                try #require(ready > 0)
                let chunk = reader.availableData
                guard !chunk.isEmpty else { throw POSIXError(.EPIPE) }
                buffer.append(chunk)
            }
        }

        // Verify live tools/list from --mcp-stdio --inline-cards exposes unbounded reasoning_effort.
        let listReply = try sendAndRead(["jsonrpc": "2.0", "id": 100, "method": "tools/list", "params": [:]])
        let listedTools = try #require((listReply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        for toolName in WireAccess.turns {
            let toolDef = try #require(listedTools.first { $0["name"] as? String == toolName })
            let props = try #require((toolDef["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
            let effort = try #require(props["reasoning_effort"] as? [String: Any])
            #expect(effort["minLength"] as? Int == 1 && effort["enum"] == nil)
        }

        func hookArgs(_ tool: String, _ args: [String: Any]) throws -> [String: Any] {
            let reply = CLISubcommands.handlePreToolAutoWire(
                payload: ["conversationId": "a", "cwd": dir.path, "toolCall": ["name": "mcp_codex_" + tool, "args": args]],
                store: store
            )
            #expect(reply["decision"] as? String == "allow")
            return try #require(reply["overwrite"] as? [String: Any])
        }

        // Turn 1 through the long-lived --mcp-stdio --inline-cards child.
        let hold1 = dir.appendingPathComponent("hold-1")
        let started1 = dir.appendingPathComponent("started-1")
        try Data().write(to: hold1)
        defer { try? FileManager.default.removeItem(at: hold1) }
        let send1 = try sendAndRead([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "codex_ask", "arguments": try hookArgs("codex_ask", ["prompt": "first"])] as [String: Any]
        ])
        let res1 = try #require(send1["result"] as? [String: Any])
        #expect(res1["isError"] as? Bool == false)
        let job1 = try #require((res1["structuredContent"] as? [String: Any])?["job_id"] as? String)

        // Wait until turn 1 has deterministically started on the old config, then hot-swap while it is in flight.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !FileManager.default.fileExists(atPath: started1.path) && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        try #require(FileManager.default.fileExists(atPath: started1.path))

        // Hot-swap model, effort ("persistent"), and speed WHILE the first inline card is pending in the child process.
        _ = try store.updateBindingConfig(id: wire.id, model: "gpt-6.3-astra", effort: "persistent", serviceTier: "priority")
        try? FileManager.default.removeItem(at: hold1)

        let wait1 = try sendAndRead([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "codex_wait_task", "arguments": try hookArgs("codex_wait_task", ["job_id": job1, "max_wait_sec": 5])] as [String: Any]
        ])
        let wait1Res = try #require(wait1["result"] as? [String: Any])
        #expect(wait1Res["isError"] as? Bool == false)
        #expect((wait1Res["structuredContent"] as? [String: Any])?["reply_to_prompt"] as? String == "first")

        // Turn 2 through the SAME child process without restarting or re-running PreInvocation.
        let send2 = try sendAndRead([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "codex_ask", "arguments": try hookArgs("codex_ask", ["prompt": "second"])] as [String: Any]
        ])
        let res2 = try #require(send2["result"] as? [String: Any])
        #expect(res2["isError"] as? Bool == false)
        let job2 = try #require((res2["structuredContent"] as? [String: Any])?["job_id"] as? String)
        let wait2 = try sendAndRead([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "codex_wait_task", "arguments": try hookArgs("codex_wait_task", ["job_id": job2, "max_wait_sec": 5])] as [String: Any]
        ])
        let wait2Res = try #require(wait2["result"] as? [String: Any])
        #expect(wait2Res["isError"] as? Bool == false)
        let wait2Data = try #require(wait2Res["structuredContent"] as? [String: Any])
        #expect(wait2Data["model"] as? String == "gpt-6.3-astra")
        #expect(wait2Data["reasoning_effort"] as? String == "persistent")
        #expect(wait2Data["service_tier"] as? String == "priority")

        try input.fileHandleForWriting.close()
        let exitDeadline = ProcessInfo.processInfo.systemUptime + 5
        while child.isRunning && ProcessInfo.processInfo.systemUptime < exitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        try #require(!child.isRunning)
        child.waitUntilExit()
        #expect(child.terminationStatus == 0)

        let turns = try Data(contentsOf: log).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        #expect(turns.count == 2)
        #expect(turns[0]["model"] as? String == "gpt-6.2-sol")
        #expect(turns[0]["effort"] as? String == "high")
        #expect(turns[0]["serviceTier"] as? String == "default")
        #expect(turns[1]["model"] as? String == "gpt-6.3-astra")
        #expect(turns[1]["effort"] as? String == "persistent")
        #expect(turns[1]["serviceTier"] as? String == "priority")
    }
}
