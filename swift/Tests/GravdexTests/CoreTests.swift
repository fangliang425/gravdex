import Foundation
#if canImport(XCTest)
import XCTest
typealias TestCase = XCTestCase
#else
import Testing
class TestCase {}
#endif
@testable import GravdexCore

struct TestFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func check(_ value: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    if try !value() { throw TestFailure("\(file):\(line) \(message)") }
}

// Resolve the executable produced alongside this test bundle (also works with --scratch-path).
func builtCLI() throws -> URL {
    let bundle = Bundle(for: CoreTests.self).bundleURL
    let candidates = [
        bundle.deletingLastPathComponent().appendingPathComponent("Gravdex"),
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/Gravdex")
    ]
    guard let result = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        throw TestFailure("Missing SwiftPM Gravdex executable")
    }
    return result
}

func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

final class CoreTests: TestCase {
    #if !canImport(XCTest)
    @Test
    #endif
    func testModels() throws {
        let data = Data(#"{"job_id":"current","status":"completed","summary_text":"answer"}"#.utf8)
        let job = try JSONDecoder().decode(JobRecord.self, from: data)
        try check(job.summary_text == "answer" && job.steps.isEmpty)
        try check(!JobFileStore.validID("../other") && !JobFileStore.validID("a\n") && JobFileStore.validID("job_1-A"))
        try check(GravdexFmt.normPath("/tmp") == "/private/tmp")
        try check(GravdexFmt.normPath("/tmp/gravdex-missing-test/leaf") == "/private/tmp/gravdex-missing-test/leaf")
        for secret in [#""api_key": "test-secret""#, "password='test-secret'", "eyJabc.def.xyz", "AKIA1234567890123456", "https://user:test-secret@localhost"] {
            try check(GravdexFmt.redactSensitive(secret).contains("***"))
        }
        try check(GravdexFmt.parseISO("1970-01-01T01:00:00.5+01:00")?.timeIntervalSince1970 == 0.5)
        try check(GravdexFmt.parseISO("2024-02-31T00:00:00Z") == nil)
        try check(GravdexFmt.resetCountdown(Date().timeIntervalSince1970 + 30, lang: .zh).hasPrefix("<1m"))
        try check(GravdexFmt.resetCountdown(Date().timeIntervalSince1970 + 30, lang: .en) == "Resets in <1m")
    }

    #if !canImport(XCTest)
    @Test
    #endif
    func testBindings() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bindings")
        let store = BindingStore(bindingsURL: file, agySessionsURL: dir.appendingPathComponent("sessions"), runtimeCtxURL: dir.appendingPathComponent("runtime"), projectsDir: dir, databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        func bind(_ id: String) throws {
            _ = try store.upsertBinding(agyId: id, agyTitle: "", codexId: id, codexTitle: "", cwd: dir.path, model: "", effort: "")
        }
        try bind("one")
        try check(try store.resolveBinding(agyId: "one", cwd: dir.path)?.model == nil)
        try check(try store.resolveBinding(agyId: "one", cwd: "/", requireWire: false) == nil)
        try check(try store.resolveBinding(agyId: "two", cwd: dir.path, requireWire: false) == nil)
        try check(try store.resolveBinding(cwd: dir.path, requireWire: false) == nil)
        try store.setConversationDisabled(agyId: "one", disabled: true)
        do { _ = try store.resolveBinding(agyId: "one", cwd: "/"); throw TestFailure("disabled binding accepted") }
        catch let error as NSError where error.code == 403 {}
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: file)
        do { try bind("two"); throw TestFailure("corruption accepted") } catch is DecodingError {}
        try check(try Data(contentsOf: file) == corrupt)
    }

    #if !canImport(XCTest)
    @Test
    #endif
    func testMessageCompactionAndCacheInvalidation() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        func store() -> BindingStore {
            BindingStore(bindingsURL: root.appendingPathComponent("wires"), agySessionsURL: root.appendingPathComponent("sessions"),
                         runtimeCtxURL: root.appendingPathComponent("ctx"), projectsDir: root, databaseURL: root.appendingPathComponent("agy.db"), annotationsDir: root.appendingPathComponent("annotations"))
        }
        let first = store(), other = store()
        let wire = try first.upsertBinding(agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T", cwd: root.path, model: nil, effort: nil)
        let file = root.appendingPathComponent("gravdex/\(wire.id)/messages.jsonl")
        for i in 0...1000 {
            _ = try first.appendMessage(bindingId: wire.id, agyId: "a", codexId: "t", direction: "test", content: String(i))
            if i == 300 { try check(other.listMessages(bindingId: wire.id, limit: 1000).count == 301) }
        }
        let kept = other.listMessages(bindingId: wire.id, limit: 1000)
        try check(kept.count == 1000 && kept.first?.content == "1" && kept.last?.content == "1000")
        try GravdexPaths.atomicWrite(Data(), to: file)
        try check(other.listMessages(bindingId: wire.id).isEmpty)
        let toml = root.appendingPathComponent("config.toml")
        try Data("model = \"m#1\" # comment\r\nservice_tier = 'fast'\r\n".utf8).write(to: toml)
        let defaults = CodexDiscovery.readCodexDefaults(url: toml)
        try check(defaults.model == "m#1" && defaults.serviceTier == "fast")
        let rows = [["id": "a", "codex_thread_id": "a", "cwd": root.path, "updated_at": "2025-01-01"],
                    ["id": "b", "codex_thread_id": "b", "cwd": root.path, "last_activity_at": "2026-01-01"]]
        try JSONSerialization.data(withJSONObject: ["bindings": rows]).write(to: root.appendingPathComponent("wires"))
        try check(try first.resolveBinding(cwd: root.path, requireWire: false) == nil)
    }

    #if !canImport(XCTest)
    @Test
    #endif
    func testPolicyAndGitAudit() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let global = dir.appendingPathComponent("global")
        let local = dir.appendingPathComponent(".codex-mcp-policy.json")
        try Data(#"{"default_model":"a","enforce_pinned_thread":true}"#.utf8).write(to: global)
        try Data(#"{"use_gravdex_bindings":true}"#.utf8).write(to: local)
        let policy = try PolicyEngine.loadPolicy(cwd: dir.path, globalURL: global)
        try check(policy?.default_model == "a" && policy?.use_gravdex_bindings == true)
        try Data(#"{"use_gravdex_bindings":true,"pinned_thread_id":"old","default_model":"","default_reasoning_effort":""}"#.utf8).write(to: local)
        let effective = try PolicyEngine.apply(cwd: dir.path, model: nil, effort: nil, sandbox: "read-only", threadId: "wired", globalURL: global)
        try check(effective.threadId == "wired" && effective.model == nil && effective.effort == nil)
        try Data("broken".utf8).write(to: local)
        do { _ = try PolicyEngine.loadPolicy(cwd: dir.path, globalURL: global); throw TestFailure("invalid policy accepted") } catch is DecodingError {}
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.currentDirectoryURL = dir
            p.arguments = args
            p.standardError = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            try check(p.terminationStatus == 0)
        }
        try git("init", "-q")
        let sub = dir.appendingPathComponent("子 目录")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = sub.appendingPathComponent("测 试")
        try Data("base".utf8).write(to: file)
        // Intent-to-add gives diff a baseline in an unborn repository. Removing
        // the index entries restores a clean status while preserving both files.
        try Data("/global\n/.codex-mcp-policy.json\n/子 目录/测 试\n".utf8).write(to: dir.appendingPathComponent(".git/info/exclude"))
        try git("add", "-N", "-f", "--", ".codex-mcp-policy.json", "子 目录/测 试")
        try Data("edit".utf8).write(to: local)
        let before = GitAudit.snapshotStatus(cwd: sub.path)
        try Data("changed".utf8).write(to: file)
        let (delta, stat) = GitAudit.computeDelta(cwd: sub.path, before: before)
        try check(delta.map(\.path) == ["子 目录/测 试"] && !stat.contains(".codex-mcp-policy"))
        let dirty = GitAudit.snapshotStatus(cwd: sub.path)
        try git("rm", "--cached", "-f", "--", ".codex-mcp-policy.json", "子 目录/测 试")
        let restored = GitAudit.computeDelta(cwd: sub.path, before: dirty).0
        try check(restored.contains(ChangedFile(path: "子 目录/测 试", status: "reverted_or_committed")))
        for i in 0..<900 { try Data().write(to: sub.appendingPathComponent(String(repeating: "x", count: 120) + String(i))) }
        try check(GitAudit.snapshotStatus(cwd: sub.path)?.count == 900)
    }

    #if !canImport(XCTest)
    @Test
    #endif
    func testStorageAndTimings() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("telemetry")
        let store = TelemetryStore(fileURL: url)
        func append(_ target: TelemetryStore, id: Int) {
            target.appendRecord(tool: "test", status: "completed", model: "model", effort: "", sandbox: "read-only", cwd: dir.path, threadId: nil, jobId: String(id), durationMs: 1, tokenUsage: nil, promptPreview: "", summaryPreview: "", steps: [], changedFiles: [], diffStat: "", error: nil)
        }
        let stores = (0..<8).map { _ in TelemetryStore(fileURL: url) }
        DispatchQueue.concurrentPerform(iterations: 240) { append(stores[$0 % 8], id: $0) }
        let all = store.computeStatsAndHistory(limit: 300)
        try check(all.0.totalCalls == 240 && Set(all.1.map(\.job_id)).count == 240)
        for i in 240...2000 { append(store, id: i) }
        try check(store.computeStatsAndHistory(limit: -1).0.totalCalls == 2000)
        let channel = ThreadEventChannel()
        for i in 0..<10000 { channel.push(["id": i]) }
        for i in 0..<10000 { try check(channel.pop(timeout: 0).event?["id"] as? Int == i) }
        channel.push(nil)
        try check(!channel.pop(timeout: 0).timedOut)
        func bench(_ name: String, count: Int, _ body: () -> Void) {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<count { body() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            print("BENCH \(name) count=\(count) ns/op=\(elapsed / UInt64(count)) total_ms=\(Double(elapsed) / 1e6)")
        }
        try check((GravdexPaths.processRssMB(getpid()) ?? 0) > 0)
        bench("baseline_ps", count: 8) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/ps")
            proc.arguments = ["-o", "rss=", "-p", String(getpid())]
            let pipe = Pipe()
            proc.standardOutput = pipe
            if (try? proc.run()) != nil {
                _ = try? pipe.fileHandleForReading.readToEnd()
                proc.waitUntilExit()
            }
        }
        bench("telemetry_cold", count: 5) { _ = TelemetryStore(fileURL: url).computeStatsAndHistory(limit: 60) }
        _ = store.computeStatsAndHistory(limit: 60)
        bench("baseline_parseISO", count: 100) {
            let first = ISO8601DateFormatter()
            first.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if first.date(from: "2026-12-04T12:00:00+08:00") == nil {
                _ = ISO8601DateFormatter().date(from: "2026-12-04T12:00:00+08:00")
            }
        }
        bench("proc_pidinfo", count: 10000) { _ = GravdexPaths.processRssMB(getpid()) }
        bench("telemetry_hot", count: 1000) { _ = store.computeStatsAndHistory(limit: 60) }
        bench("parseISO", count: 10000) { _ = GravdexFmt.parseISO("2026-12-04T12:00:00+08:00") }
        bench("clockTime", count: 10000) { _ = GravdexFmt.clockTime("2026-12-04T12:00:00+08:00") }
    }
}
