import Foundation

/// Antigravity mounts an MCP App only after tools/call returns. Send the original
/// signed RPC once, then let a second, independently signed call collect its result.
/// A receipt is local to this client. It is never an authority to access a wire.
final class InlineCards {
    typealias Object = [String: Any]

    // The view can retire its temporary copy when the signed waiter takes over.
    // This app-only signal never accepts a wire/job ID or returns conversation data.
    private static let retireTool: Object = [
        "name": "gravdex_receipt_view", "description": "Wait for a temporary send view to be replaced.",
        "_meta": ["ui": ["visibility": ["app"]]],
        "inputSchema": ["type": "object", "properties": ["view": ["type": "string"]],
                        "required": ["view"], "additionalProperties": false]
    ]
    static let tools: [Object] = MCPDispatcher.toolsSchema.map { tool in
        guard let name = tool["name"] as? String, WireAccess.turns.contains(name) else { return tool }
        var copy = tool
        copy["_meta"] = ["ui": ["resourceUri": ReplyCard.uri]]
        let action = name == "codex_ask" ? "Send a read-only question to Codex." : "Send a task to Codex."
        copy["description"] = action + " Returns a send receipt. Immediately call codex_wait_task with the returned job_id to get the reply. Never resend the prompt."
        return copy
    } + [retireTool]

    private final class Pending {
        let done = DispatchGroup()
        let view = UUID().uuidString
        let prompt: String
        let scope: String
        var result: Object? // Written once before done.leave(), read only after a successful wait.

        init(_ wire: SessionBinding, prompt: String) {
            self.prompt = prompt
            scope = WireAccess.digest(wire.cwd + "\n" + wire.instructions)
        }

        func matches(_ wire: SessionBinding) -> Bool {
            scope == WireAccess.digest(wire.cwd + "\n" + wire.instructions)
        }
    }

    private let relay: StdioRelay
    private let store: BindingStore
    private let workers: DispatchGroup
    private let lock = NSCondition()
    private var closing = false
    // At most 16 unanswered sends, including native background jobs.
    private var reserved = 0
    private let viewSlots = DispatchSemaphore(value: 4)
    private var receipts: [String: Pending] = [:]

    init(engine: CodexEngine, workers: DispatchGroup) {
        relay = StdioRelay(engine: engine)
        store = engine.bindingStore
        self.workers = workers
    }

    private static func failure(_ text: String) -> Object {
        ["isError": true, "content": [["type": "text", "text": text]]]
    }

    private static func receipt(_ id: String, pending: Pending? = nil, job: Object = [:]) -> Object {
        var data = job
        data["job_id"] = id
        data["status"] = "running"
        data["sent_prompt"] = pending?.prompt
        data["receipt_view"] = pending?.view
        let message = "Awaiting Codex. Immediately call codex_wait_task with {\"job_id\":\"\(id)\",\"max_wait_sec\":300} for the answer. Do not repeat the question or poll."
        return ["content": [["type": "text", "text": message]], "structuredContent": data, "isError": false]
    }

    // Never hold a stdio process open for a view that disappeared with its host.
    func closeViews() {
        lock.withLock {
            closing = true
            lock.broadcast()
        }
    }

    private func viewStatus(_ args: Object) throws -> Object {
        guard let view = args["view"] as? String, UUID(uuidString: view) != nil, args.count == 1,
              viewSlots.wait(timeout: .now()) == .success else { throw POSIXError(.EINVAL) }
        defer { viewSlots.signal() }
        let deadline = Date().addingTimeInterval(1_500)
        let retired = lock.withLock {
            while !closing && receipts.values.contains(where: { $0.view == view }) {
                if !lock.wait(until: deadline) { return false }
            }
            return true
        }
        return ["content": [], "structuredContent": ["retired": retired]]
    }

    func call(message: Object, name: String, args: Object) throws -> Object {
        if name == "gravdex_receipt_view" { return try viewStatus(args) }
        let request = try JSONSerialization.data(withJSONObject: message)
        if name == "codex_wait_task" || name == "codex_task_status" {
            guard let id = args["job_id"] as? String, JobFileStore.validID(id) else { throw POSIXError(.EINVAL) }
            let wire = try WireAccess.verified(tool: name, args: args, store: store)
            guard let pending = lock.withLock({ receipts[id] }) else {
                if id.hasPrefix("card-") {
                    return Self.failure("No pending reply for this conversation. Check codex_list_jobs before retrying.")
                }
                return forward(request)
            }
            guard pending.matches(wire) else { throw POSIXError(.EACCES) }
            if !id.hasPrefix("card-") {
                let result = forward(request)
                guard let job = result["structuredContent"] as? Object, job["job_id"] as? String == id,
                      job["status"] as? String != "running" else { return result }
                return try pair(result, id: id, pending: pending, wire: wire)
            }
            let seconds = name == "codex_task_status" ? 0 : min(300, max(1, args["max_wait_sec"] as? Double ?? 120))
            guard pending.done.wait(timeout: .now() + seconds) == .success else {
                try checkCurrent(pending, wire: wire)
                return Self.receipt(id)
            }
            guard let result = pending.result else { throw POSIXError(.ENOENT) }
            return try pair(result, id: id, pending: pending, wire: wire)
        }

        guard WireAccess.turns.contains(name) else { return forward(request) }
        let wire = try WireAccess.verified(tool: name, args: args, store: store)
        guard let prompt = args["prompt"] as? String, prompt.nonempty != nil else { throw POSIXError(.EINVAL) }
        try lock.withLock {
            guard reserved < 16 else { throw POSIXError(.EBUSY) }
            reserved += 1
        }
        let pending = Pending(wire, prompt: prompt)
        if name == "codex_start_task" {
            let result = forward(request)
            guard result["isError"] as? Bool == false, let job = result["structuredContent"] as? Object,
                  let jobID = job["job_id"] as? String else {
                lock.withLock { reserved -= 1 }
                return result
            }
            lock.withLock { receipts[jobID] = pending }
            expire(jobID, pending, after: Double(TurnTimeout.maximumSeconds))
            return Self.receipt(jobID, pending: pending, job: job)
        }
        return submit(request, pending)
    }

    private func submit(_ request: Data, _ pending: Pending) -> Object {
        let ticket = "card-" + UUID().uuidString.lowercased()
        let submitted = DispatchSemaphore(value: 0)
        pending.done.enter()
        lock.withLock { receipts[ticket] = pending }
        workers.enter()
        Thread.detachNewThread { [self] in
            defer { workers.leave() }
            pending.result = forward(request) { submitted.signal() }
            pending.done.leave()
            submitted.signal() // Also wake the sender on failure before writing.
            expire(ticket, pending, after: 600)
        }
        submitted.wait()
        if pending.done.wait(timeout: .now()) == .success, let error = pending.result, error["isError"] as? Bool == true {
            discard(ticket, pending)
            return error
        }
        return Self.receipt(ticket, pending: pending)
    }

    private func forward(_ request: Data, submitted: (() -> Void)? = nil) -> Object {
        let response = relay.dispatch(request, submitted: submitted) as? Object
        return response?["result"] as? Object ?? Self.failure("Gravdex connection failed. Check task status before retrying.")
    }

    @discardableResult
    private func discard(_ id: String, _ pending: Pending) -> Bool {
        lock.withLock {
            guard receipts[id] === pending else { return false }
            receipts[id] = nil
            reserved -= 1
            lock.broadcast()
            return true
        }
    }

    private func expire(_ id: String, _ pending: Pending, after seconds: Double) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self, weak pending] in
            if let pending { self?.discard(id, pending) }
        }
    }

    private func checkCurrent(_ pending: Pending, wire: SessionBinding) throws {
        guard let current = try store.resolveBinding(agyId: wire.agy_conversation_id, cwd: wire.cwd),
              current.sameConnection(as: wire), pending.matches(current) else { throw POSIXError(.EACCES) }
    }

    private func pair(_ result: Object, id: String, pending: Pending, wire: SessionBinding) throws -> Object {
        guard discard(id, pending) else { throw POSIXError(.ENOENT) }
        try checkCurrent(pending, wire: wire)
        var paired = result
        var data = result["structuredContent"] as? Object ?? [:]
        data["reply_to_prompt"] = pending.prompt
        paired["structuredContent"] = data
        return paired
    }
}
