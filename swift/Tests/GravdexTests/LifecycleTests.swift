import Foundation
#if canImport(XCTest)
import XCTest
#else
import Testing
#endif
@testable import GravdexCore

final class LifecycleTests: TestCase {
    #if !canImport(XCTest)
    @Test
    #endif
    func testCancelAndShutdown() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("fixture")
        let program = #"""
        #!/usr/bin/python3
        import json, sys, time
        from pathlib import Path
        root = Path(__file__).parent
        def emit(value):
            print(json.dumps(value), flush=True)
        for raw in sys.stdin:
            msg = json.loads(raw)
            if "id" not in msg: continue
            method = msg["method"]
            result = {}
            if method == "account/read": result = {"account":{"type":"chatgpt"}}
            if method in ("thread/start", "thread/resume"): result = {"thread":{"id":"thread", "cwd":str(root)}}
            if method == "turn/start":
                turn = msg["params"]["input"][0]["text"]
                if turn == "early":
                    (root / "starting").touch()
                    deadline = time.monotonic() + 8
                    while not (root / "resume").exists() and time.monotonic() < deadline:
                        time.sleep(0.005)
                result = {"turn":{"id":turn}}
            emit({"id":msg["id"],"result":result})
            if method == "turn/start" and turn == "progress":
                for _ in range(5):
                    time.sleep(.13)
                    emit({"method":"item/started","params":{"threadId":"thread","turnId":turn,"item":{"type":"reasoning"}}})
                emit({"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":turn,"delta":"done"}})
                emit({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":turn,"status":"completed"}}})
            if method == "turn/interrupt":
                time.sleep(0.35)
                interrupted = msg["params"]["turnId"]
                (root / (interrupted + ".stopped")).touch()
                emit({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":interrupted,"status":"interrupted"}}})
        """#
        try Data(program.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let bindings = BindingStore(bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"), runtimeCtxURL: dir.appendingPathComponent("r"), projectsDir: dir, databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        _ = try bindings.upsertBinding(agyId: "a", agyTitle: "", codexId: "thread", codexTitle: "", cwd: dir.path, model: nil, effort: nil)
        let jobs = JobFileStore(dir: dir.appendingPathComponent("jobs"))
        let engine = CodexEngine(jobStore: jobs, telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")), bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"), configURL: dir.appendingPathComponent("defaults"), binaryLookup: { stub.path })
        defer { engine.shutdown() }
        func until(_ condition: () throws -> Bool) throws {
            let stop = ProcessInfo.processInfo.systemUptime + 8
            while try !condition() {
                try check(ProcessInfo.processInfo.systemUptime < stop, "transition timed out")
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        func start() throws -> JobRecord {
            let job = try engine.startTask(prompt: "fixture", cwd: dir.path, model: nil, effort: nil, threadId: nil, agyId: "a")
            try until { try engine.taskStatus(jobId: job.job_id).turn_id != nil }
            return job
        }
        let first = try start()
        let other = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")), bindingStore: bindings,
                                quotaURL: dir.appendingPathComponent("q"), configURL: dir.appendingPathComponent("defaults"),
                                binaryLookup: { nil })
        defer { other.shutdown() }
        do {
            _ = try other.startTask(prompt: "second writer", cwd: dir.path, agyId: "a")
            try check(false, "another engine acquired the workspace")
        } catch {
            try check((error as NSError).code == 409, "the workspace writer lock must span processes")
        }
        try check(try engine.cancelTask(jobId: first.job_id).status == "cancelled")
        try check(!engine.buildRuntimeSnapshot().activeWriters.isEmpty)
        try until { engine.buildRuntimeSnapshot().activeWriters.isEmpty }
        try check(try engine.cancelTask(jobId: first.job_id).status == "cancelled")
        // Cancellation can also win while the server is still assigning a turn ID.
        let early = try engine.startTask(prompt: "early", cwd: dir.path, agyId: "a")
        try until { FileManager.default.fileExists(atPath: dir.appendingPathComponent("starting").path) }
        try check(try engine.cancelTask(jobId: early.job_id).status == "cancelled")
        try Data().write(to: dir.appendingPathComponent("resume"))
        try until { engine.buildRuntimeSnapshot().activeWriters.isEmpty }
        try check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("early.stopped").path),
                  "writer released before Codex finished stopping the cancelled turn")
        let live = try engine.runTask(prompt: "progress", cwd: dir.path, model: nil, effort: nil,
                                      threadId: nil, timeoutSec: 0.5, agyId: "a")
        try check(live.text == "done" && live.durationMs >= 600)
        do {
            _ = try engine.runTask(prompt: "idle", cwd: dir.path, model: nil, effort: nil,
                                   threadId: nil, timeoutSec: 0.35, agyId: "a")
            try check(false, "an idle turn must time out")
        } catch {
            try check((error as NSError).code == 504)
        }
        try check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("idle.stopped").path),
                  "idle timeout released the writer before the turn actually stopped")
        let next = try start()
        engine.shutdown()
        try until { engine.buildRuntimeSnapshot().activeWriters.isEmpty }
        try check(jobs.readJob(next.job_id)?.status == "interrupted")
        try check(!engine.buildRuntimeSnapshot().logs.contains { $0.source == "job" && $0.level == "error" })
    }

    #if !canImport(XCTest)
    @Test
    #endif
    func testCLIAndWatcher() throws {
        let exe = try builtCLI()
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func launch(_ flags: [String], input: Data = Data()) throws -> (Process, FileHandle) {
            let task = Process()
            task.executableURL = exe
            task.arguments = flags
            task.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_AGY_DB_FILE": dir.appendingPathComponent("agy.db").path, "GRAVDEX_ANNOTATIONS_DIR": dir.appendingPathComponent("annotations").path, "GRAVDEX_CODEX_CONFIG_TOML": dir.appendingPathComponent("defaults").path, "CODEX_JOBS_DIR": dir.path, "PATH": "/usr/bin:/bin"]
            let stdin = Pipe(), stdout = Pipe()
            task.standardInput = stdin
            task.standardOutput = stdout
            task.standardError = FileHandle.nullDevice
            try task.run()
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
            return (task, stdout.fileHandleForReading)
        }
        func finish(_ pair: (Process, FileHandle)) throws -> (Int32, Data) {
            let data = try pair.1.readToEnd() ?? Data()
            pair.0.waitUntilExit()
            return (pair.0.terminationStatus, data)
        }
        try check(try finish(launch(["--typo"])).0 == 2)
        for (input, decision) in [("broken", "allow"), (#"{"toolCall":{"name":"schedule","args":{"Prompt":"check codex progress"}}}"#, "deny")] {
            let result = try finish(launch(["--hook-no-poll"], input: Data(input.utf8)))
            let obj = try JSONSerialization.jsonObject(with: result.1) as? [String: String]
            try check(result.0 == 0 && obj?["decision"] == decision)
        }
        let reply = try finish(launch(["--mcp-stdio"], input: Data("bad\n[]".utf8)))
        let messages = String(decoding: reply.1, as: UTF8.self)
        try check(reply.0 == 0 && messages.contains("-32700") && messages.contains("-32600"))
        let ctx = dir.appendingPathComponent("gravdex-runtime-ctx.json")
        try Data(#"{"by_cwd":{"/old":{"conversation_id":"expired","updated_at_ts":10}}}"#.utf8).write(to: ctx)
        var hooks: [(Process, FileHandle)] = []
        for i in 0..<12 {
            let payload: [String: Any] = ["hookEventName": "PreToolUse", "cwd": dir.appendingPathComponent("project-\(i)").path, "conversationId": "id-\(i)",
                "toolCall": ["name": "call_mcp_tool", "args": ["ServerName": "codex", "ToolName": "codex_ask", "Arguments": ["cwd": ""]]]]
            hooks.append(try launch(["--hook-sync"], input: JSONSerialization.data(withJSONObject: payload)))
        }
        for hook in hooks {
            let result = try finish(hook)
            let reply = try JSONSerialization.jsonObject(with: result.1) as? [String: Any]
            try check(result.0 == 0 && reply?["decision"] as? String == "deny")
        }
        let contexts = try JSONSerialization.jsonObject(with: Data(contentsOf: ctx)) as? [String: [String: Any]]
        try check(contexts?["by_cwd"]?.count == 1 && contexts?["by_cwd"]?["/old"] != nil)
        let session = #"{"hookEventName":"SessionStart","conversationId":"new-session","workspacePaths":["/example"]}"#
        _ = try finish(launch(["--hook-sync"], input: Data(session.utf8)))
        let sessions = try Data(contentsOf: dir.appendingPathComponent("gravdex-agy-sessions.json"))
        try check(String(decoding: sessions, as: UTF8.self).contains("new-session"))
        try check(try finish(launch(["--wait", "sample"])).0 == 2)
        let store = BindingStore(bindingsURL: dir.appendingPathComponent("gravdex-bindings.json"), agySessionsURL: dir.appendingPathComponent("a"),
                                 runtimeCtxURL: ctx, projectsDir: dir,
                                 databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "", codexId: "t", codexTitle: "", cwd: dir.path, model: nil, effort: nil)
        let jobs = try store.withHistory(wire.id) { $0.jobs.dir }
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        let wait = try launch(["--wait", "sample", "--conversation-id", "a", "--binding-id", wire.id, "--timeout", "3"])
        Thread.sleep(forTimeInterval: 0.15)
        let start = DispatchTime.now().uptimeNanoseconds
        let job = ["binding_id": wire.id, "job_id": "sample", "thread_id": "t", "cwd": dir.path, "status": "completed"]
        try GravdexPaths.atomicWriteJSON(job, to: jobs.appendingPathComponent("sample.json"))
        let bytes = try wait.1.read(upToCount: 8192) ?? Data()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("BENCH --wait event_to_stdout ms=\(elapsed)")
        wait.0.waitUntilExit()
        try check(wait.0.terminationStatus == 0 && !bytes.isEmpty && elapsed < 200)
        let watch = try JobDirectoryWatcher(dir: dir)
        let t = DispatchTime.now().uptimeNanoseconds
        try Data().write(to: dir.appendingPathComponent("trigger"))
        watch.wait(seconds: 1)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        print("BENCH vnode write_to_wakeup ms=\(ms)")
        try check(ms < 100)
    }
}
