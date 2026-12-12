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
}
