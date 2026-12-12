import Foundation
import Darwin
import CryptoKit

/// The caller holds the cross-process bindings lock. Each connection owns its
/// transcript. Project files never authorize routing or choose a deletion path.
final class WireHistory {
    // Keep just routing keys and a checksum in the cross-project registry.
    // The project cannot grant itself a new model, endpoint or access mode.
    private var routes: [String: SessionBinding] = [:]
    private var metadata: [URL: (stamp: FileStamp, wire: SessionBinding, digest: Data)] = [:]
    private var cached: (id: String, stamp: FileStamp, limit: Int, messages: [BridgeMessage])?

    static func check(_ url: URL, directory: Bool) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1 else { throw POSIXError(.EINVAL) }
        return true
    }

    private var stores: [URL: JobFileStore] = [:]

    struct Files {
        let jobs: JobFileStore
        let telemetry: URL
    }

    func files(_ wire: SessionBinding) throws -> Files? {
        guard let folder = try directory(wire) else { return nil }
        let jobs = folder.appendingPathComponent("jobs", isDirectory: true)
        let telemetry = folder.appendingPathComponent("telemetry.jsonl")
        _ = try Self.check(jobs, directory: true)
        _ = try Self.check(telemetry, directory: false)
        _ = try Self.check(telemetry.appendingPathExtension("lock"), directory: false)
        let store = stores[jobs] ?? JobFileStore(dir: jobs)
        stores[jobs] = store
        return Files(jobs: store, telemetry: telemetry)
    }

    func index(_ document: BindingsDocument) -> BindingsDocument {
        var output = document
        output.bindings = document.bindings.map { routes[$0.id] ?? $0 }
        return output
    }

    func restore(_ document: BindingsDocument) -> BindingsDocument {
        routes.removeAll(keepingCapacity: true)
        var restored = document
        restored.bindings = document.bindings.map { route in
            guard let expected = route.historyHash else { return route } // version 1
            routes[route.id] = route
            if let folder = try? directory(route), let entry = metadata[folder], entry.digest == expected {
                return entry.wire
            }
            var unavailable = route
            unavailable.enabled = false
            return unavailable
        }
        let live = Set(restored.bindings.map { $0.id })
        if let cached, !live.contains(cached.id) { self.cached = nil }
        metadata = metadata.filter { live.contains($0.value.wire.id) }
        stores = stores.filter { live.contains($0.key.deletingLastPathComponent().lastPathComponent) }
        return restored
    }

    private func location(_ wire: SessionBinding) throws -> URL {
        guard JobFileStore.validID(wire.id), GravdexFmt.isProjectDirectory(wire.cwd),
              GravdexFmt.normPath(wire.cwd) == wire.cwd else { throw POSIXError(.EINVAL) }
        return URL(fileURLWithPath: wire.cwd, isDirectory: true)
            .appendingPathComponent("gravdex", isDirectory: true)
            .appendingPathComponent(wire.id, isDirectory: true)
    }

    func directory(_ wire: SessionBinding) throws -> URL? {
        let folder = try location(wire)
        guard try Self.check(folder.deletingLastPathComponent(), directory: true),
              try Self.check(folder, directory: true) else { return nil }
        let meta = folder.appendingPathComponent("binding.json")
        guard try Self.check(meta, directory: false) else { throw POSIXError(.EINVAL) }
        if let hit = metadata[folder], hit.stamp == FileStamp(meta) {
            guard hit.wire.sameConnection(as: wire) else { throw POSIXError(.EINVAL) }
        } else {
            guard let loaded = try GravdexPaths.readFileWithStamp(path: meta.path) else { throw POSIXError(.ENOENT) }
            let info = try JSONDecoder().decode(SessionBinding.self, from: loaded.data)
            guard info.sameConnection(as: wire) else { throw POSIXError(.EINVAL) }
            metadata[folder] = (loaded.stamp, info, Data(SHA256.hash(data: loaded.data)))
        }
        return folder
    }

    func ensureDirectory(_ wire: SessionBinding) throws {
        if try directory(wire) == nil {
            guard routes[wire.id] == nil else { throw POSIXError(.ENOENT) }
            try save(wire)
        }
    }

    func save(_ wire: SessionBinding, new: Bool = false) throws {
        guard wire.historyHash == nil else { throw POSIXError(.EBADMSG) }
        let fm = FileManager.default
        let folder = try location(wire)
        let root = folder.deletingLastPathComponent()
        if try !Self.check(root, directory: true) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let exists = try directory(wire) != nil
        guard !new || !exists else { throw POSIXError(.EEXIST) }
        if !exists {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        do {
            let ignore = folder.appendingPathComponent(".gitignore")
            if try !Self.check(ignore, directory: false) {
                try GravdexPaths.atomicWrite(Data("*\n".utf8), to: ignore, mode: 0o600)
            }
            let log = folder.appendingPathComponent("messages.jsonl")
            if try !Self.check(log, directory: false) { try GravdexPaths.atomicWrite(Data(), to: log, mode: 0o600) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(wire)
            let digest = Data(SHA256.hash(data: data))
            let meta = folder.appendingPathComponent("binding.json")
            try GravdexPaths.atomicWrite(data, to: meta, mode: 0o600, createParent: false)
            if let stamp = FileStamp(meta) { metadata[folder] = (stamp, wire, digest) }
            routes[wire.id] = SessionBinding(id: wire.id, agy_conversation_id: wire.agy_conversation_id,
                agy_title: "", codex_thread_id: wire.codex_thread_id, codex_title: "", cwd: wire.cwd,
                enabled: wire.enabled, historyHash: digest)
        } catch {
            if !exists { try? fm.removeItem(at: folder) }
            throw error
        }
    }

    // Commit this intent in the same atomic write that removes the route.
    // A restart can finish an interrupted deletion, never a replacement folder.
    struct Removal: Codable {
        let cwd: String
        let id: String
        let device: dev_t
        let inode: UInt64
    }

    func removal(_ wire: SessionBinding) throws -> Removal? {
        guard let folder = try directory(wire), let stamp = FileStamp(linkPath: folder.path) else { return nil }
        return Removal(cwd: wire.cwd, id: wire.id, device: stamp.device, inode: stamp.inode)
    }

    func remove(_ pending: Removal) throws {
        guard JobFileStore.validID(pending.id), GravdexFmt.normPath(pending.cwd) == pending.cwd else {
            throw POSIXError(.EINVAL)
        }
        let root = URL(fileURLWithPath: pending.cwd).appendingPathComponent("gravdex", isDirectory: true)
        let folder = root.appendingPathComponent(pending.id, isDirectory: true)
        if try Self.check(root, directory: true), try Self.check(folder, directory: true) {
            guard let stamp = FileStamp(linkPath: folder.path), stamp.device == pending.device,
                  stamp.inode == pending.inode else { throw POSIXError(.EINVAL) }
            try FileManager.default.removeItem(at: folder)
        }
        if cached?.id == pending.id { cached = nil }
        metadata.removeValue(forKey: folder)
        routes.removeValue(forKey: pending.id)
        stores.removeValue(forKey: folder.appendingPathComponent("jobs", isDirectory: true))
    }

    func append(_ message: BridgeMessage, to wire: SessionBinding) throws {
        guard let folder = try directory(wire) else { throw POSIXError(.ENOENT) }
        let log = folder.appendingPathComponent("messages.jsonl")
        guard try Self.check(log, directory: false) else { throw POSIXError(.ENOENT) }
        let old = FileStamp(log)
        try GravdexPaths.appendJSONLine(JSONEncoder().encode(message), to: log)
        if cached?.id == wire.id, cached?.stamp == old, let stamp = FileStamp(log) {
            cached?.messages.append(message)
            if let hit = cached, hit.messages.count > hit.limit { cached?.messages.removeFirst() }
            cached?.stamp = stamp
        }
    }

    // Only read enough blocks for the requested tail. The on-disk archive
    // does not lose old messages when another connection gets busy.
    func read(_ wire: SessionBinding, limit: Int) throws -> [BridgeMessage] {
        let id = wire.id
        guard limit > 0, let dir = try directory(wire) else { return [] }
        let log = dir.appendingPathComponent("messages.jsonl")
        guard try Self.check(log, directory: false), let stamp = FileStamp(log) else { return [] }
        if let hit = cached, hit.id == id, hit.stamp == stamp, hit.limit >= limit {
            return hit.limit == limit ? hit.messages : Array(hit.messages.suffix(limit))
        }
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
        var offset = try file.seekToEnd()
        var chunks: [Data] = []
        var lines = 0
        while offset > 0 && lines <= limit {
            let count = min(offset, 65536)
            offset -= count
            try file.seek(toOffset: offset)
            let chunk = try file.read(upToCount: Int(count)) ?? Data()
            guard chunk.count == Int(count) else { throw POSIXError(.EIO) }
            lines += chunk.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            chunks.append(chunk)
        }
        var data = Data()
        for chunk in chunks.reversed() { data.append(chunk) }
        let decoder = JSONDecoder()
        let messages = data.split(separator: 10).suffix(limit).compactMap { line -> BridgeMessage? in
            guard let message = try? decoder.decode(BridgeMessage.self, from: line),
                  message.binding_id == id else { return nil }
            return message
        }
        cached = (id, stamp, limit, messages)
        return messages
    }
}
