import Darwin
import Foundation
import os
import Testing
@testable import GravdexCore

private final class RawHTTPClient {
    let fd: Int32
    var buffer = Data()

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var addr = sockaddr_in()
        addr.sin_family = UInt8(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try check(rc == 0, "connect failed")
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(fd) }

    func send(_ text: String) throws {
        try sendBytes(Array(text.utf8))
    }

    func sendBytes(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                try check(n > 0, "send failed")
                sent += n
            }
        }
    }

    func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 8192)
        let n = recv(fd, &chunk, chunk.count, 0)
        try check(n > 0, "unexpected EOF or timeout")
        buffer.append(contentsOf: chunk.prefix(n))
    }

    func readResponse() throws -> (head: String, body: String) {
        let marker = Data([13, 10, 13, 10])
        while buffer.range(of: marker) == nil { try fill() }
        let stop = buffer.range(of: marker)!.upperBound
        let head = String(decoding: buffer[..<stop], as: UTF8.self)
        buffer = Data(buffer[stop...])
        let size = head.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        while buffer.count < size { try fill() }
        let body = String(decoding: buffer.prefix(size), as: UTF8.self)
        buffer = Data(buffer.dropFirst(size))
        return (head, body)
    }

    func expectClosedWithoutResponse() throws {
        shutdown(fd, SHUT_WR)
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, 0)
        try check(n == 0 || (n < 0 && errno == ECONNRESET), "expected connection closed without response")
    }
}

@Suite struct EngineAuditPerfTests {
    // MARK: - 1. Models.swift Regression Tests (B1-B7)

    @Test func testModelsBugFixes() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // B1: normPath on nonexistent paths containing ".." must terminate cleanly without infinite loop.
        let missingTag = "gravdex-nonexistent-audit-\(UUID().uuidString)"
        let missingDotDot = "/tmp/\(missingTag)/sub/.."
        #expect(GravdexFmt.normPath(missingDotDot) == "/private/tmp/\(missingTag)")
        #expect(GravdexFmt.normPath("/tmp/gravdex-missing-audit-a/b/c/../..") == "/private/tmp/gravdex-missing-audit-a")
        #expect(GravdexFmt.normPath("/gravdex-missing-root-audit/..") == "/")

        // B2: Cached real directory moved & replaced by symlink (same dev/ino) must invalidate cache.
        let orig = dir.appendingPathComponent("proj-orig", isDirectory: true)
        let moved = dir.appendingPathComponent("proj-moved", isDirectory: true)
        try FileManager.default.createDirectory(at: orig, withIntermediateDirectories: true)
        let firstNorm = try #require(GravdexFmt.normalizedProjectDirectory(orig.path))
        #expect(firstNorm == GravdexFmt.normPath(orig.path))
        try FileManager.default.moveItem(at: orig, to: moved)
        try FileManager.default.createSymbolicLink(at: orig, withDestinationURL: moved)
        let afterMove = try #require(GravdexFmt.normalizedProjectDirectory(orig.path))
        #expect(afterMove == GravdexFmt.normPath(moved.path))
        #expect(GravdexFmt.normPath(orig.path) == GravdexFmt.normPath(moved.path))

        // If moved into an excluded orca-agent-check path and symlinked back, must be rejected.
        let probeMoved = dir.appendingPathComponent("orca-agent-check-moved", isDirectory: true)
        try FileManager.default.removeItem(at: orig)
        try FileManager.default.moveItem(at: moved, to: probeMoved)
        try FileManager.default.createSymbolicLink(at: orig, withDestinationURL: probeMoved)
        #expect(GravdexFmt.normalizedProjectDirectory(orig.path) == nil)

        // B3: plainPreview handles indented table dividers and CRLF tables without mis-slicing header.
        #expect(GravdexFmt.plainPreview("Header | Col\n  |---|---|\n| A | B |") == "Header Col A B")
        #expect(GravdexFmt.plainPreview("| A | B |\r\n|---|---|\r\n| 1 | 2 |") == "A B 1 2")

        // B4: relativeTime & resetCountdown reject non-finite values.
        #expect(GravdexFmt.relativeTime(iso: nil, epoch: .infinity) == "—")
        #expect(GravdexFmt.relativeTime(iso: nil, epoch: .nan) == "—")
        #expect(GravdexFmt.resetCountdown(.infinity, lang: .en) == "—")
        #expect(GravdexFmt.resetCountdown(.nan, lang: .zh) == "—")

        // B5: parseISO exact leap-year calendar validation, pre-1970 epoch, fractional precision, lowercase t/z.
        #expect(GravdexFmt.parseISO("2024-02-29T00:00:00Z") != nil)
        #expect(GravdexFmt.parseISO("2023-02-29T00:00:00Z") == nil)
        #expect(GravdexFmt.parseISO("2100-02-29T00:00:00Z") == nil)
        #expect(GravdexFmt.parseISO("2000-02-29T00:00:00Z") != nil)
        #expect(GravdexFmt.parseISO("1969-12-31T23:59:59Z")?.timeIntervalSince1970 == -1.0)
        let frac = try #require(GravdexFmt.parseISO("1970-01-01t00:00:00.125z"))
        #expect(frac.timeIntervalSince1970 == 0.125)
        #expect(GravdexFmt.parseISO("2026-12-04T12:00:00+0800") == GravdexFmt.parseISO("2026-12-04T12:00:00+08:00"))
        #expect(GravdexFmt.parseISO("2026-12-04T24:00:00Z") == nil)
        #expect(GravdexFmt.parseISO("2026-12-04T12:00:00+08:00extra") == nil)

        // nowISO / todayString / clockTime format sanity.
        let now = GravdexFmt.nowISO()
        #expect(now.count == 25 && GravdexFmt.parseISO(now) != nil)
        #expect(GravdexFmt.todayString().count == 10)
        let ct = GravdexFmt.clockTime(now)
        #expect(ct.count == 8 && ct == String(now.dropFirst(11).prefix(8)))

        // B6: redactSensitive covers all 7 secret patterns including Unicode surroundings and preserves benign text.
        let secrets = [
            "Bearer abcdef123456",
            "csrf_token=xyz987",
            #"{"api_key": "supersecret"}"#,
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig12345",
            "AKIAIOSFODNN7EXAMPLE",
            "https://alice:s3cr3t@example.com/repo",
            "key is sk-abcdefghijklmnop",
            "token ghp_1234567890abcdef1234",
            "中文前缀 password=my_secret_pw 后缀",
        ]
        for s in secrets {
            let redacted = GravdexFmt.redactSensitive(s)
            #expect(redacted.contains("***"), "Failed to redact: \(s)")
        }
        let benign = "Started job abc123 (effective_sandbox=danger-full-access, Gravdex)"
        #expect(GravdexFmt.redactSensitive(benign) == benign)

        // B7: JobRecord resilient decode when legacy "result" is not an object; AgySession normCwd round-trip; TokenUsage Double support.
        let nonObjResult = Data(#"{"job_id":"j1","status":"completed","result":"plain-string"}"#.utf8)
        let decodedJob = try JSONDecoder().decode(JobRecord.self, from: nonObjResult)
        #expect(decodedJob.job_id == "j1" && decodedJob.summary_text == "")

        let sess = AgySession(
            pinned: true, normCwd: "/private/tmp/p", id: "s1", title: "T", summary: "S",
            project_id: "p1", project_name: "P", workspace_path: "/tmp/p", run_state: "IDLE", update_time: ""
        )
        let roundTrip = try JSONDecoder().decode(AgySession.self, from: JSONEncoder().encode(sess))
        #expect(roundTrip.normCwd == "/private/tmp/p")

        let tok = try #require(TokenUsage.fromAny(["input_tokens": 120.0, "output_tokens": "30"]))
        #expect(tok.input_tokens == 120 && tok.output_tokens == 30 && tok.total_tokens == 150)

        // projectName edge cases.
        #expect(GravdexFmt.projectName("/") == "/")
        #expect(GravdexFmt.projectName("///") == "/")
        #expect(GravdexFmt.projectName("/a/b/my-proj/") == "my-proj")
        #expect(GravdexFmt.projectName("   ", lang: .en) == "General")
    }

    // MARK: - 2. ModelCatalog.swift Regression Tests (B8-B9)

    @Test func testModelCatalogBugFixes() throws {
        // String.nonempty edge cases (ASCII and Unicode whitespace).
        #expect("".nonempty == nil)
        #expect("  \t\r\n  ".nonempty == nil)
        #expect("  hello  ".nonempty == "hello")
        #expect("gpt-6.2-sol".nonempty == "gpt-6.2-sol")
        #expect("\u{3000}中文标题\u{3000}".nonempty == "中文标题")
        #expect("\u{00A0}  \u{3000}".nonempty == nil)

        // B8: Case & whitespace normalization in canonicalID.
        #expect(CodexServiceTierOption.canonicalID("Fast") == "priority")
        #expect(CodexServiceTierOption.canonicalID(" FAST ") == "priority")
        #expect(CodexServiceTierOption.canonicalID("Priority") == "priority")
        #expect(CodexServiceTierOption.canonicalID("Standard") == "default")
        #expect(CodexServiceTierOption.canonicalID(" DEFAULT ") == "default")
        #expect(CodexServiceTierOption.canonicalID("UltraFast") == "ultrafast")
        #expect(CodexServiceTierOption.canonicalID("   ") == "")
        #expect(CodexServiceTierOption.canonicalID("  flex  ") == "flex")

        // B9: Blank defaultReasoningEffort / displayName / tier name must not poison parsed options.
        let opt = try #require(CodexModelOption.parse([
            "id": "m-edge",
            "displayName": "   ",
            "defaultReasoningEffort": "   ",
            "supportedReasoningEfforts": [],
            "defaultServiceTier": "FAST",
            "serviceTiers": [["id": "Fast", "name": "  ", "description": "2x speed"]],
        ]))
        #expect(opt.display_name == "m-edge")
        #expect(opt.default_reasoning_effort == "medium")
        #expect(opt.supported_reasoning_efforts == ["medium"])
        #expect(opt.default_service_tier == "priority")
        #expect(opt.service_tiers.first { $0.id == "priority" }?.name == "priority")
        #expect(opt.service_tiers.first { $0.id == "priority" }?.label(lang: .en) == "Fast (2x)")

        // selection(effort:tier:) handles whitespace and case-insensitive matching.
        let opt2 = try #require(CodexModelOption.parse([
            "slug": "m-select",
            "default_reasoning_level": "medium",
            "supported_reasoning_levels": ["low", "medium", "high"],
            "service_tiers": [["id": "priority", "name": "Fast", "description": ""]],
        ]))
        let picked = opt2.selection(effort: " HIGH ", tier: " Fast ")
        #expect(picked.effort == "high" && picked.tier == "priority")

        // toDict matches Codable JSON structure.
        let dictData = try JSONSerialization.data(withJSONObject: opt2.toDict(), options: [.sortedKeys])
        let codableData = try JSONEncoder().encode(opt2)
        let fromDict = try JSONDecoder().decode(CodexModelOption.self, from: dictData)
        let fromCodable = try JSONDecoder().decode(CodexModelOption.self, from: codableData)
        #expect(fromDict == fromCodable)
    }

    // MARK: - 3. MCPServer.swift Protocol & Security Regression Tests (B10-B15)

    @Test func testMCPServerProtocolAndSecurityFixes() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            messagesURL: dir.appendingPathComponent("m"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { nil }
        )
        defer { engine.shutdown() }

        // B10 & B11: Start, stop, restart cleanly without deadlock and capture correct bound port.
        let server = LocalMCPHTTPServer(engine: engine, port: 0)
        try server.start()
        let firstPort = server.boundPort
        #expect(firstPort > 0)
        server.stop()
        #expect(server.boundPort == 0)
        try server.start()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        // B13: Multi-value headers (duplicate Accept), underscore custom header, case-insensitive Host/Origin.
        let client = try RawHTTPClient(port: port)
        try client.send(
            "GET /api/ping HTTP/1.1\r\n" +
            "Host: LOCALHOST:\(port)\r\n" +
            "Origin: HTTPS://127.0.0.1:\(port)\r\n" +
            "Accept: application/json\r\n" +
            "Accept: text/event-stream\r\n" +
            "X_Custom_Header: ok\r\n\r\n"
        )
        let (pingHead, pingBody) = try client.readResponse()
        let pingJSON = try JSONSerialization.jsonObject(with: Data(pingBody.utf8)) as? [String: Any]
        #expect(pingHead.hasPrefix("HTTP/1.1 200") && pingJSON?["mcp_endpoint"] as? String == "http://127.0.0.1:\(port)/mcp")

        // B13: Chunked transfer encoding with BWS before extension and RFC 9112 trailer header.
        let rpcPing = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#
        let chunkHex = String(rpcPing.utf8.count, radix: 16)
        try client.send(
            "POST /mcp HTTP/1.1\r\n" +
            "Host: localhost\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Mcp-Session-Id: custom-session-42\r\n\r\n" +
            "\(chunkHex) ;ext=1\r\n\(rpcPing)\r\n0\r\nX-Trailer: trailing-val\r\n\r\n"
        )
        let (chunkHead, chunkBody) = try client.readResponse()
        #expect(chunkHead.hasPrefix("HTTP/1.1 200"))
        #expect(chunkHead.contains("Mcp-Session-Id: custom-session-42"))
        #expect(chunkBody.contains(#""id":7"#))

        // B12: Unsafe Mcp-Session-Id (spaces/invalid chars) must fall back to default session ID.
        try client.send(
            "POST /mcp HTTP/1.1\r\n" +
            "Host: localhost\r\n" +
            "Mcp-Session-Id: bad session id\r\n" +
            "Content-Length: \(rpcPing.utf8.count)\r\n\r\n" +
            rpcPing
        )
        let (sessHead, _) = try client.readResponse()
        #expect(sessHead.contains("Mcp-Session-Id: gravdex-local-session"))

        // B14: JSON-RPC 2.0 invalid id types & invalid params rejected with -32600 / -32602.
        for badId in [
            #"{"jsonrpc":"2.0","id":[1,2],"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}"#,
        ] {
            let reply = try #require(MCPDispatcher.process(data: Data(badId.utf8), engine: engine) as? [String: Any])
            let code = (reply["error"] as? [String: Any])?["code"] as? Int
            #expect(code == -32600, "Expected -32600 for \(badId)")
        }
        let badParams = #"{"jsonrpc":"2.0","id":9,"method":"initialize","params":123}"#
        let badParamsReply = try #require(MCPDispatcher.process(data: Data(badParams.utf8), engine: engine) as? [String: Any])
        #expect((badParamsReply["error"] as? [String: Any])?["code"] as? Int == -32602)
        #expect(badParamsReply["id"] as? Int == 9)

        let nullParams = #"{"jsonrpc":"2.0","id":10,"method":"ping","params":null}"#
        let nullParamsReply = try #require(MCPDispatcher.process(data: Data(nullParams.utf8), engine: engine) as? [String: Any])
        #expect(nullParamsReply["result"] != nil && nullParamsReply["error"] == nil)

        // B13: Forbidden Origin with Expect: 100-continue must immediately return 403 without 100 Continue.
        let forbiddenExpect = try RawHTTPClient(port: port)
        try forbiddenExpect.send(
            "POST /mcp HTTP/1.1\r\n" +
            "Host: localhost\r\n" +
            "Origin: https://evil.invalid\r\n" +
            "Expect: 100-continue\r\n" +
            "Content-Length: 2\r\n\r\n"
        )
        let (forbHead, _) = try forbiddenExpect.readResponse()
        #expect(forbHead.hasPrefix("HTTP/1.1 403") && !forbHead.contains("100 Continue"))

        // Out-of-range port in Host must return 403.
        let badPortClient = try RawHTTPClient(port: port)
        try badPortClient.send("GET /api/ping HTTP/1.1\r\nHost: localhost:65536\r\n\r\n")
        #expect(try badPortClient.readResponse().head.hasPrefix("HTTP/1.1 403"))

        // B12 & B13: Embedded bare CR, double spaces in request line, and duplicate Host must close cleanly without reply.
        let bareCR = try RawHTTPClient(port: port)
        try bareCR.send("GET /api/ping HTTP/1.1\r\nHost: localhost\r\nMcp-Session-Id: a\rb\r\n\r\n")
        try bareCR.expectClosedWithoutResponse()

        let doubleSpace = try RawHTTPClient(port: port)
        try doubleSpace.send("GET  /api/ping HTTP/1.1\r\nHost: localhost\r\n\r\n")
        try doubleSpace.expectClosedWithoutResponse()

        let dupHost = try RawHTTPClient(port: port)
        try dupHost.send("GET /api/ping HTTP/1.1\r\nHost: localhost\r\nHost: localhost\r\n\r\n")
        try dupHost.expectClosedWithoutResponse()
    }

    // MARK: - 4. CodexEngine Concurrency, Protocol & Zero-Traffic Regression Tests (B16-B22)

    @Test func testCodexEngineFixesAndZeroDuplicateRPCs() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let proj = dir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        // B21: Disk model deduplication.
        let cacheURL = dir.appendingPathComponent("models_cache.json")
        let dupModels: [[String: Any]] = [
            ["slug": "dup-model", "display_name": "First"],
            ["slug": "dup-model", "display_name": "Second"],
            ["slug": "unique-model", "display_name": "Unique"],
        ]
        try JSONSerialization.data(withJSONObject: ["models": dupModels]).write(to: cacheURL)

        let rpcLog = dir.appendingPathComponent("rpc.jsonl")
        let stub = dir.appendingPathComponent("codex-audit-stub")
        let script = #"""
        #!/usr/bin/python3
        import json, sys, time, pathlib
        root = pathlib.Path(__file__).parent
        proj = str(root / "proj")
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            params = req.get("params") or {}
            with (root / "rpc.jsonl").open("a") as f:
                print(json.dumps(req), file=f)
            if method == "account/read":
                print(json.dumps({"id": req["id"], "result": {"account": {"type": "chatgpt"}}}), flush=True)
            elif method == "thread/list":
                if params.get("useStateDbOnly"):
                    print(json.dumps({"id": req["id"], "error": {"code": -32602, "message": "unsupported"}}), flush=True)
                else:
                    time.sleep(0.08)
                    print(json.dumps({"id": req["id"], "result": {"data": [{"id": "t1", "name": "Thread 1", "cwd": proj, "updatedAt": 100}]}}), flush=True)
            elif method in ("thread/start", "thread/resume"):
                print(json.dumps({"id": req["id"], "result": {"thread": {"id": "t1", "cwd": proj}}}), flush=True)
            elif method == "turn/start":
                prompt = params["input"][0]["text"]
                tid = params["threadId"]
                turn_id = "turn-" + str(req["id"])
                print(json.dumps({"id": req["id"], "result": {"turn": {"id": turn_id}}}), flush=True)
                if prompt == "retryable-ok":
                    print(json.dumps({"method": "error", "params": {"threadId": tid, "turnId": turn_id, "willRetry": True, "error": {"message": "transient rate limit"}}}), flush=True)
                    print(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": turn_id, "delta": "recovered answer"}}), flush=True)
                    print(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}}), flush=True)
                elif prompt == "fatal-fail":
                    print(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "failed", "error": {"message": "boom"}}}}), flush=True)
                elif prompt == "crash-now":
                    sys.exit(1)
                elif prompt == "slow-cancel":
                    pass
                else:
                    print(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": turn_id, "delta": "ok"}}), flush=True)
                    print(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}}), flush=True)
            elif method == "account/rateLimits/read":
                time.sleep(0.06)
                print(json.dumps({"id": req["id"], "error": {"code": -32000, "message": "temporary quota failure"}}), flush=True)
            elif method == "turn/interrupt":
                time.sleep(0.15)
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": params["threadId"], "turn": {"id": params["turnId"], "status": "interrupted"}}}), flush=True)
            else:
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b.json"),
            agySessionsURL: dir.appendingPathComponent("a.json"),
            messagesURL: dir.appendingPathComponent("m.jsonl"),
            runtimeCtxURL: dir.appendingPathComponent("r.json"),
            projectsDir: dir.appendingPathComponent("projects"),
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        let wire = try bindings.upsertBinding(
            agyId: "agy-1", agyTitle: "Agy", codexId: "t1", codexTitle: "Codex",
            cwd: proj.path, model: "gpt-6.2-sol", effort: "low", codexCwd: proj.path, serviceTier: "priority"
        )
        let jobs = JobFileStore(dir: dir.appendingPathComponent("jobs"))
        let engine = CodexEngine(
            jobStore: jobs,
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t.jsonl")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q.json"),
            configURL: dir.appendingPathComponent("config.toml"),
            binaryLookup: { stub.path }
        )
        defer { engine.shutdown() }

        // B21: Disk models deduplicated.
        let diskModels = engine.listModelOptions()
        #expect(diskModels.map(\.id) == ["dup-model", "unique-model"])

        // B21: runTask fails fast on nonexistent directory without spawning codex.
        let standaloneRoot = dir.appendingPathComponent("standalone", isDirectory: true)
        try FileManager.default.createDirectory(at: standaloneRoot, withIntermediateDirectories: true)
        try Data(#"{"use_gravdex_bindings":false}"#.utf8).write(to: standaloneRoot.appendingPathComponent(".codex-mcp-policy.json"))
        let missingDir = standaloneRoot.appendingPathComponent("does-not-exist").path
        do {
            _ = try engine.runTask(prompt: "hi", cwd: missingDir, model: nil, effort: nil, threadId: nil)
            Issue.record("Expected missing directory error")
        } catch let err as NSError {
            #expect(err.code == 400)
        }
        #expect(!FileManager.default.fileExists(atPath: rpcLog.path))

        // B22: Concurrent listCodexThreads coalesces into 1 legacy fallback sequence, and next force call remembers capability (only 1 RPC).
        let group = DispatchGroup()
        let threadCounts = OSAllocatedUnfairLock<[Int]>(initialState: [])
        for _ in 0..<4 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let items = engine.listCodexThreads(limit: 10, force: true)
                threadCounts.withLock { $0.append(items.count) }
            }
        }
        try #require(group.wait(timeout: .now() + 15) == .success)
        #expect(threadCounts.withLock { $0 } == [1, 1, 1, 1])

        let logAfterFirst = try String(contentsOf: rpcLog).split(separator: "\n").filter { $0.contains("\"thread/list\"") }
        // 1 rejected useStateDbOnly + 1 fallback = 2 total across all 4 concurrent callers.
        #expect(logAfterFirst.count == 2)

        _ = engine.listCodexThreads(limit: 10, force: true)
        let logAfterSecond = try String(contentsOf: rpcLog).split(separator: "\n").filter { $0.contains("\"thread/list\"") }
        // Cached legacy capability: only 1 additional RPC (3 total, NOT 4!).
        #expect(logAfterSecond.count == 3)

        // B19: Retryable error (willRetry: true) does not discard completed response.
        let retryRes = try engine.ask(prompt: "retryable-ok", cwd: proj.path, model: nil, effort: nil, threadId: nil, agyId: "agy-1")
        #expect(retryRes["text"] as? String == "recovered answer")

        // B19: Failed synchronous runTask records a "failed" bridge message matching the earlier "sent" message.
        do {
            _ = try engine.runTask(prompt: "fatal-fail", cwd: proj.path, model: nil, effort: nil, threadId: nil, agyId: "agy-1")
            Issue.record("Expected fatal-fail error")
        } catch {}
        let msgs = bindings.listMessages(bindingId: wire.id, limit: 20)
        #expect(msgs.last?.status == "failed" && msgs.last?.direction == "codex_to_agy")

        // B16: cancelTask persists cancelled status with elapsed_ms and listActiveJobs tracks active jobs cleanly.
        let slowJob = try engine.startTask(prompt: "slow-cancel", cwd: proj.path, agyId: "agy-1")
        let waitDeadline = ProcessInfo.processInfo.systemUptime + 5
        while try engine.taskStatus(jobId: slowJob.job_id).turn_id == nil && ProcessInfo.processInfo.systemUptime < waitDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(engine.listActiveJobs().contains { $0.job_id == slowJob.job_id })
        let cancelled = try engine.cancelTask(jobId: slowJob.job_id)
        #expect(cancelled.status == "cancelled" && jobs.readJob(slowJob.job_id)?.status == "cancelled")
        let clearDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !engine.buildRuntimeSnapshot(sampleProcess: false).activeWriters.isEmpty && ProcessInfo.processInfo.systemUptime < clearDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(engine.listActiveJobs().isEmpty)

        // B18: refreshQuota records completion uptime so failure backoff prevents immediate retry storms.
        let failedQuota = engine.refreshQuota(force: true)
        #expect(!failedQuota.available)
        let quotaCalls1 = try String(contentsOf: rpcLog).split(separator: "\n").filter { $0.contains("\"account/rateLimits/read\"") }
        #expect(quotaCalls1.count == 1)
        let backedOffQuota = engine.refreshQuota(force: false)
        #expect(!backedOffQuota.available)
        let quotaCalls2 = try String(contentsOf: rpcLog).split(separator: "\n").filter { $0.contains("\"account/rateLimits/read\"") }
        #expect(quotaCalls2.count == 1)

        // B21: sendDirectMessage preserves binding service_tier and completes cleanly.
        let dmJob = try engine.sendDirectMessage(bindingId: wire.id, prompt: "hello password=fixture-only", sandbox: "read-only")
        let dmDone = try engine.waitTask(jobId: dmJob.job_id, maxWaitSec: 5)
        #expect(dmDone.status == "completed" && dmDone.service_tier == "priority")
        #expect(dmJob.prompt_preview == "hello password=***")
        #expect(try String(contentsOf: rpcLog).contains("hello password=fixture-only"))
        #expect(try !String(contentsOf: proj.appendingPathComponent("gravdex/\(wire.id)/telemetry.jsonl")).contains("fixture-only"))
        #expect(jobs.readJob(dmJob.job_id)?.prompt_preview == "hello password=***")

        let detached = try engine.startTask(prompt: "slow-cancel", cwd: proj.path, agyId: "agy-1")
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while try engine.taskStatus(jobId: detached.job_id).turn_id == nil && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        try bindings.deleteBinding(id: wire.id)
        let remaining = try #require(engine.listActiveJobs().first { $0.job_id == detached.job_id })
        #expect(remaining.prompt_preview.isEmpty && remaining.cwd.isEmpty && remaining.thread_id == nil)
        #expect(try engine.cancelTask(jobId: detached.job_id).status == "cancelled")
        #expect(throws: Error.self) { try engine.cancelTask(jobId: detached.job_id) }
        #expect(!FileManager.default.fileExists(atPath: proj.appendingPathComponent("gravdex/\(wire.id)").path))
        _ = try bindings.upsertBinding(agyId: wire.agy_conversation_id, agyTitle: wire.agy_title,
                                       codexId: wire.codex_thread_id, codexTitle: wire.codex_title,
                                       cwd: wire.cwd, model: wire.model, effort: wire.reasoning_effort)

        // B17: Unexpected subprocess crash clears persistentThreads (no ghost resident threads) and wakes callers.
        do {
            _ = try engine.ask(prompt: "crash-now", cwd: proj.path, model: nil, effort: nil, threadId: nil, agyId: "agy-1")
            Issue.record("Expected crash disconnect error")
        } catch {}
        let exitDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !engine.buildRuntimeSnapshot(sampleProcess: false).persistentThreads.isEmpty && ProcessInfo.processInfo.systemUptime < exitDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(engine.buildRuntimeSnapshot(sampleProcess: false).persistentThreads.isEmpty)

        // B17: readLines handles multi-chunk lines, empty lines, and truncation limit cleanly.
        let pipe = Pipe()
        let bigLine = String(repeating: "a", count: 100) + "\n" + String(repeating: "b", count: 20) + "\n\ntail"
        try pipe.fileHandleForWriting.write(contentsOf: Data(bigLine.utf8))
        try pipe.fileHandleForWriting.close()
        var lines: [String] = []
        CodexEngine.readLines(from: pipe.fileHandleForReading, limit: 32) { data in
            lines.append(String(decoding: data, as: UTF8.self))
        }
        try? pipe.fileHandleForReading.close()
        #expect(lines == [String(repeating: "a", count: 32), String(repeating: "b", count: 20), "tail"])
    }

    @MainActor @Test func testNotifyUICoalescesWithoutStarving() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            messagesURL: dir.appendingPathComponent("m"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { nil }
        )
        defer { engine.shutdown() }
        var deliveries: [TimeInterval] = []
        engine.onStateChanged = { deliveries.append(ProcessInfo.processInfo.systemUptime) }
        // A loaded main actor may take seconds to run 13 iterations. Verify
        // the actual 200 ms throttle windows, not an assumed total loop time.
        for i in 0..<13 {
            for j in 0..<8 {
                engine.recordDiag(source: "codex", level: "info", message: "burst-\(i)-\(j)")
            }
            if i == 12 { #expect(!deliveries.isEmpty) } // must deliver during the burst
            try await Task.sleep(nanoseconds: 35_000_000)
        }
        for (previous, next) in zip(deliveries, deliveries.dropFirst()) {
            #expect(next - previous >= 0.18)
        }
    }

    @Test func testShutdownAbortsHungStartupHandshakePromptly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let startedFlag = dir.appendingPathComponent("started")
        let stub = dir.appendingPathComponent("codex-hang-init")
        let script = #"""
        #!/usr/bin/python3
        import pathlib, sys, time
        sys.stdin.readline()
        pathlib.Path(sys.argv[0]).parent.joinpath("started").write_text("1")
        time.sleep(30)
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            messagesURL: dir.appendingPathComponent("m"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { stub.path }
        )

        let startDone = DispatchGroup()
        let startFailed = OSAllocatedUnfairLock<Bool>(initialState: false)
        startDone.enter()
        Thread.detachNewThread {
            defer { startDone.leave() }
            do {
                try engine.ensureStarted()
            } catch {
                startFailed.withLock { $0 = true }
            }
        }

        // Wait deterministically until the stub process has started and received `initialize`.
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 5.0
        while !FileManager.default.fileExists(atPath: startedFlag.path) && ProcessInfo.processInfo.systemUptime < readyDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(FileManager.default.fileExists(atPath: startedFlag.path))

        let t0 = ProcessInfo.processInfo.systemUptime
        engine.shutdown()
        let shutdownElapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(startDone.wait(timeout: .now() + 5) == .success)
        #expect(startFailed.withLock { $0 } == true)
        // Must abort immediately instead of stalling on the 20s initialize timeout.
        #expect(shutdownElapsed < 3.0)
    }

    // MARK: - 5. Reproducible Micro-Benchmarks

    @Test func microBenchmarks() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func bench(_ name: String, count: Int, _ body: () -> Void) {
            for _ in 0..<min(16, count) { body() }
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<count { body() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            print(String(format: "BENCH %@ count=%d ns/op=%llu total_ms=%.3f", name, count, elapsed / UInt64(count), Double(elapsed) / 1e6))
        }

        // 1. parseISO distinct (2000 unique timestamps — real telemetry load pattern)
        let distinctISOs = (0..<2000).map { i in
            let sec = i % 60
            let min = (i / 60) % 60
            let hr = (i / 3600) % 24
            return String(format: "2026-12-04T%02d:%02d:%02d.%03d+08:00", hr, min, sec, i % 1000)
        }
        let startColdISO = DispatchTime.now().uptimeNanoseconds
        var validISO = 0
        for s in distinctISOs {
            if GravdexFmt.parseISO(s) != nil { validISO += 1 }
        }
        let elapsedColdISO = DispatchTime.now().uptimeNanoseconds - startColdISO
        #expect(validISO == 2000)
        print(String(format: "BENCH parseISO_distinct_2000 count=2000 ns/op=%llu total_ms=%.3f", elapsedColdISO / 2000, Double(elapsedColdISO) / 1e6))

        // 2. clockTime distinct
        let startColdClock = DispatchTime.now().uptimeNanoseconds
        var clockCount = 0
        for s in distinctISOs {
            if !GravdexFmt.clockTime(s).isEmpty { clockCount += 1 }
        }
        let elapsedColdClock = DispatchTime.now().uptimeNanoseconds - startColdClock
        #expect(clockCount == 2000)
        print(String(format: "BENCH clockTime_distinct_2000 count=2000 ns/op=%llu total_ms=%.3f", elapsedColdClock / 2000, Double(elapsedColdClock) / 1e6))

        // 3. nowISO & todayString
        bench("nowISO", count: 5000) { _ = GravdexFmt.nowISO() }
        bench("todayString", count: 5000) { _ = GravdexFmt.todayString() }

        // 4. redactSensitive (benign log line vs secret log line)
        let benignLine = "Started job a1b2c3d4e5 (effective_sandbox=danger-full-access, Gravdex) running swift test in workspace"
        let secretLine = "Authorization: Bearer super_secret_token_value_12345 and api_key=\"sk-1234567890abcdef\""
        bench("redact_benign", count: 5000) { _ = GravdexFmt.redactSensitive(benignLine) }
        bench("redact_secret", count: 1000) { _ = GravdexFmt.redactSensitive(secretLine) }

        // 5. normPath & normalizedProjectDirectory
        let existingDir = dir.appendingPathComponent("bench-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let canonPath = GravdexFmt.normPath(existingDir.path)
        bench("normPath_hot", count: 5000) { _ = GravdexFmt.normPath(canonPath) }
        bench("normalizedProjectDir_hot", count: 5000) { _ = GravdexFmt.normalizedProjectDirectory(canonPath) }

        // 6. stableID
        let payload = Data(repeating: 0x61, count: 256)
        bench("stableID_256B", count: 10000) { _ = GravdexFmt.stableID(payload) }

        // 7. plainPreview (with pipe and without pipe)
        let previewWithPipe = "Build summary | 35/35 passed | all green"
        let previewPlain = "Completed task successfully without warnings or errors"
        bench("plainPreview_pipe", count: 2000) { _ = GravdexFmt.plainPreview(previewWithPipe) }
        bench("plainPreview_plain", count: 5000) { _ = GravdexFmt.plainPreview(previewPlain) }

        // 8. String.nonempty & CodexModelOption.parse
        let sampleStr = "gpt-6.2-astra"
        bench("string_nonempty", count: 20000) { _ = sampleStr.nonempty }
        let rawModel: [String: Any] = [
            "slug": "gpt-6.2-sol",
            "display_name": "GPT 6.2 Sol",
            "description": "Flagship coding model",
            "default_reasoning_level": "high",
            "supported_reasoning_levels": [["effort": "low"], ["effort": "medium"], ["effort": "high"], ["effort": "xhigh"]],
            "default_service_tier": "priority",
            "service_tiers": [
                ["id": "priority", "name": "Fast", "description": "2x speed"],
                ["id": "ultrafast", "name": "Ultrafast", "description": "Ultra speed"],
            ],
        ]
        bench("modelOption_parse", count: 2000) { _ = CodexModelOption.parse(rawModel) }

        // 9. ThreadEventChannel push/pop throughput
        let ch = ThreadEventChannel()
        let event: [String: Any] = ["method": "item/agentMessage/delta", "params": ["delta": "hello"]]
        bench("eventChannel_push_pop", count: 10000) {
            ch.push(event)
            _ = ch.pop(timeout: 0)
        }

        // 10. CodexEngine.buildRuntimeSnapshot & recordDiag
        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"),
            agySessionsURL: dir.appendingPathComponent("a"),
            messagesURL: dir.appendingPathComponent("m"),
            runtimeCtxURL: dir.appendingPathComponent("r"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { nil }
        )
        bench("runtimeSnapshot_noSample", count: 2000) { _ = engine.buildRuntimeSnapshot(sampleProcess: false) }
        bench("recordDiag", count: 2000) { engine.recordDiag(source: "codex", level: "info", message: benignLine) }
    }
}
