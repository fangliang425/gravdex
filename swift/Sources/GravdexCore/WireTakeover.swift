import Foundation

/// One confirmation pins the pair and settings even if the user switches projects.
struct WireTakeover: Identifiable {
    enum RestartStep: Int, CaseIterable { case verifying, quitting, claiming, reopening }
    enum RestartIssue { case unknownApp, quitRejected, slowQuit, stoppedWaiting, stillBusy }
    enum Phase: Equatable {
        case checking, blocked, interrupting, waiting, confirmRestart, restarting(RestartStep)
        var restarting: Bool {
            if case .restarting = self { return true }
            return false
        }
    }
    enum Outcome { case connected(SessionBinding), occupied(CodexEngine.ThreadConflict) }

    let pair: WireProposal
    let rules: WireRules
    let model: String
    let effort: String
    let tier: String?
    var permissionMode: CodexPermissionMode = .defaultMode
    var phase = Phase.checking
    var restartIssue: RestartIssue?
    var conflict = CodexEngine.ThreadConflict.external
    var turn: CodexEngine.TakeoverTurn? {
        if case .local(let turn) = conflict { return turn }
        return nil
    }
    var id: String { pair.id.uuidString }
    var desktopURL: URL? {
        let tid = pair.codex.id
        guard conflict == .external, UUID(uuidString: tid)?.uuidString.lowercased() == tid.lowercased() else { return nil }
        return URL(string: "codex://threads/" + tid)
    }

    // Copies dispatched to the engine and the visible request share one decision.
    // Never block the UI on a resume RPC or on disk I/O.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = true
        var isOpen: Bool { lock.withLock { open } }
        func close() -> Bool {
            lock.withLock {
                guard open else { return false }
                open = false
                return true
            }
        }
    }
    private let gate = Gate()
    private let writes = DispatchGroup()
    func cancel() -> Bool { gate.close() }
    func finishSavingBeforeExit() { writes.wait() }

    func attemptOffMain(using engine: CodexEngine) async -> Result<Outcome, Error> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try self.attempt(using: engine) })
            }
        }
    }

    func claimAfterQuit(using engine: CodexEngine) async -> Result<Outcome, Error> {
        var result = await attemptOffMain(using: engine)
        for delay in [150, 350, 650, 1100, 1750, 2000] {
            guard case .success(.occupied(.external)) = result else { break }
            do { try await Task.sleep(for: .milliseconds(delay)) }
            catch { return .failure(error) }
            result = await attemptOffMain(using: engine)
        }
        return result
    }

    func attempt(using engine: CodexEngine) throws -> Outcome {
        let store = engine.bindingStore
        let agy = pair.agy, codex = pair.codex
        guard gate.isOpen else { throw CancellationError() }
        if phase == .interrupting, let turn {
            try engine.interruptForTakeover(turn, pair: pair)
        }
        try store.checkAvailable(pair)
        do {
            return .connected(try engine.connectWire(threadId: codex.id, cwd: agy.workspace_path) {
                writes.enter()
                defer { writes.leave() }
                return try store.upsertBinding(agyId: agy.id, agyTitle: agy.title, codexId: codex.id, codexTitle: codex.name,
                                               cwd: agy.workspace_path, model: model, effort: effort, codexCwd: codex.cwd,
                                               serviceTier: tier, permissionMode: permissionMode, rules: rules, commitNewWire: {
                    guard gate.close() else { throw CancellationError() }
                })
            })
        } catch let conflict as CodexEngine.ThreadConflict {
            return .occupied(conflict)
        }
    }
}
