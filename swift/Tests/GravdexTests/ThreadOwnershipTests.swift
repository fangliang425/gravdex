import Foundation
import Testing
@testable import GravdexCore

struct ThreadOwnershipTests {
    static func stub(in dir: URL) throws -> String {
        let file = dir.appendingPathComponent("fixture-codex")
        let script = #"""
        #!/usr/bin/python3
        import json, sys, pathlib
        root = pathlib.Path(__file__).parent
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            m = req["method"]
            tid = req["params"].get("threadId")
            with (root/"methods").open("a") as log: print(m, file=log)
            r = {}
            if m == "account/read": r = {"account":{"type":"chatgpt"}}
            if m == "thread/resume":
                if (root/"busy").exists():
                    print(json.dumps({"id":req["id"],"error":{"code":-32600,"message":"thread already has an active writer"}}),flush=True)
                    continue
                r = {"thread":{"id":tid,"cwd":str(root)}}
            if m == "thread/unsubscribe": r = {"status":"unsubscribed"}
            if m == "turn/start": r = {"turn":{"id":"turn-id"}}
            print(json.dumps({"id":req["id"],"result":r}),flush=True)
            if m == "turn/start":
                print(json.dumps({"method":"item/completed","params":{"threadId":tid,"item":{"type":"agentMessage","text":"via owner","phase":"final_answer"}}}),flush=True)
                print(json.dumps({"method":"turn/completed","params":{"threadId":tid,"turn":{"id":"turn-id","status":"completed"}}}),flush=True)
            if m == "thread/unsubscribe":
                print(json.dumps({"method":"thread/closed","params":{"threadId":tid}}),flush=True)
        """#
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file.path
    }

    private func engine(_ dir: URL, _ name: String, binary: String) -> CodexEngine {
        let store = BindingStore(bindingsURL: dir.appendingPathComponent(name + "-bindings"),
                                 agySessionsURL: dir.appendingPathComponent("agy"), messagesURL: dir.appendingPathComponent("msg"),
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
        let args = ["cwd": dir.path, "agy_conversation_id": "a", "prompt": "fixture", "thread_id": "t", "binding_id": wire.id]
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
    func twoNativeServersEnforceExclusiveWriter() throws {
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
        func requireBusy(_ engine: CodexEngine) {
            do { _ = try connect(engine, tid, dir); Issue.record("Two writers acquired the same thread") }
            catch { #expect((error as NSError).code == 409) }
        }
        requireBusy(b)
        try a.disconnectWire(first)
        let second = try connect(b, tid, dir)
        requireBusy(a)
        try b.disconnectWire(second)
        let third = try connect(a, tid, dir)
        #expect(first.id != third.id)
        try a.disconnectWire(third)
    }
}
