import Foundation
#if canImport(XCTest)
import XCTest
#else
import Testing
#endif
@testable import GravdexCore

final class ProcessStoreTests: TestCase {
    #if !canImport(XCTest)
    @Test
    #endif
    func testIndependentCLIProcessesShareStore() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = try builtCLI()
        let stub = dir.appendingPathComponent("fake-codex")
        let program = #"""
        #!/usr/bin/python3
        import json, sys, pathlib
        for line in sys.stdin:
            msg = json.loads(line)
            if "id" not in msg: continue
            method = msg["method"]
            result = {"account":{"type":"chatgpt"}} if method == "account/read" else {}
            if method in ("thread/start", "thread/resume"): result = {"thread":{"id":"t","cwd":str(pathlib.Path(__file__).parent)}}
            if method == "turn/start": result = {"turn":{"id":str(msg["id"])}}
            print(json.dumps({"id":msg["id"],"result":result}), flush=True)
            if method == "turn/start":
                print(json.dumps({"method":"item/completed","params":{"threadId":"t","item":{"type":"agentMessage","phase":"final_answer","text":"ok"}}}),flush=True)
                print(json.dumps({"method":"turn/completed","params":{"threadId":"t","turn":{"id":str(msg["id"]),"status":"completed"}}}), flush=True)
        """#
        try Data(program.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let store = BindingStore(bindingsURL: dir.appendingPathComponent("gravdex-bindings.json"), agySessionsURL: dir.appendingPathComponent("sessions"), messagesURL: dir.appendingPathComponent("gravdex-messages.jsonl"), runtimeCtxURL: dir.appendingPathComponent("ctx"), projectsDir: dir, databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "", codexId: "t", codexTitle: "", cwd: dir.path, model: "", effort: "")
        var children: [(Process, FileHandle)] = []
        for worker in 0..<6 {
            let task = Process()
            task.executableURL = exe
            task.arguments = ["--mcp-stdio"]
            task.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_AGY_DB_FILE": dir.appendingPathComponent("agy.db").path, "GRAVDEX_ANNOTATIONS_DIR": dir.appendingPathComponent("annotations").path, "GRAVDEX_CODEX_CONFIG_TOML": dir.appendingPathComponent("defaults").path, "CODEX_BIN": stub.path, "PATH": "/usr/bin:/bin"]
            let input = Pipe(), output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            try task.run()
            children.append((task, output.fileHandleForReading))
            for i in 0..<6 {
                let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": i, "method": "tools/call", "params": ["name": "codex_ask", "arguments": ["cwd": dir.path, "prompt": "fixture \(worker) \(i)"]]])
                try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
            }
            try input.fileHandleForWriting.close()
        }
        for (task, output) in children {
            let data = try output.readToEnd() ?? Data()
            task.waitUntilExit()
            try check(task.terminationStatus == 0)
            let lines = data.split(separator: 10)
            try check(lines.count == 6)
            for line in lines {
                let obj = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                try check((obj?["result"] as? [String: Any])?["isError"] as? Bool == false)
            }
        }
        let messages = store.listMessages(bindingId: wire.id, limit: 1000)
        try check(messages.count == 72 && Set(messages.map(\.id)).count == 72)
        try check(store.loadDocument().bindings.first?.message_count == 72)
        let lines = try Data(contentsOf: dir.appendingPathComponent("gravdex/\(wire.id)/telemetry.jsonl")).split(separator: 10)
        try check(lines.count == 36)
        for line in lines {
            let rec = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            try check(rec?["status"] as? String == "completed")
        }
    }
}
