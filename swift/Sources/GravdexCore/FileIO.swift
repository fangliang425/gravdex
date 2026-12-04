import Foundation
import Darwin

struct FileStamp: Equatable {
    let device: dev_t
    let inode: UInt64
    let seconds: Int
    let nanos: Int
    let size: Int64

    init?(_ url: URL) {
        self.init(path: url.path)
    }

    init?(path: String) {
        var s = stat()
        guard stat(path, &s) == 0 else { return nil }
        device = s.st_dev
        inode = s.st_ino
        seconds = s.st_mtimespec.tv_sec
        nanos = s.st_mtimespec.tv_nsec
        size = s.st_size
    }
}

// The owner serializes access. A nonblocking kqueue read checks every registered
// vnode in one syscall. On descriptor exhaustion the caller checks file stamps.
final class VnodeChanges {
    // Three indexes can coexist, with old and new subscriptions briefly
    // overlapping during refresh. Reserve the other half for RPC, SQLite and HTTP.
    private static let descriptorBudget = max(1, Int(sysconf(_SC_OPEN_MAX)) / 12)
    private let queue = kqueue()
    private var descriptors: [Int32] = []
    private(set) var complete = true

    init() {
        complete = queue >= 0
        if complete { _ = fcntl(queue, F_SETFD, FD_CLOEXEC) }
    }

    func watch(_ path: String, contents: Bool = true, link: Bool = false) {
        guard complete else { return }
        guard descriptors.count < Self.descriptorBudget else { fallBackToStamps(); return }
        let fd = open(path, O_EVTONLY | O_CLOEXEC | (link ? O_SYMLINK : 0))
        guard fd >= 0 else { fallBackToStamps(); return }
        var flags = UInt32(NOTE_RENAME | NOTE_DELETE | NOTE_REVOKE | NOTE_ATTRIB)
        if contents { flags |= UInt32(NOTE_WRITE | NOTE_EXTEND) }
        var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: flags, data: 0, udata: nil)
        if kevent(queue, &change, 1, nil, 0, nil) == 0 { descriptors.append(fd) }
        else { close(fd); fallBackToStamps() }
    }

    private func fallBackToStamps() {
        complete = false
        for fd in descriptors { close(fd) }
        descriptors.removeAll()
    }

    func changed() -> Bool {
        guard queue >= 0, complete else { return true }
        var event = kevent(), timeout = timespec()
        return kevent(queue, nil, 0, &event, 1, &timeout) != 0
    }

    deinit {
        for fd in descriptors { close(fd) }
        if queue >= 0 { close(queue) }
    }
}

// Track name resolution as well as the leaf. Renaming an ancestor or replacing
// a symlink can change project membership without touching the SQLite database.
final class ProjectDirectorySnapshot {
    private let monitor = VnodeChanges()
    private var watched = Set<String>()
    private var missingParents = Set<String>()
    private var values: [String: String] = [:]
    private var inputChanged = false

    private func watchPath(_ path: String) {
        var part = path
        while part != "/" && !part.isEmpty && watched.insert(part).inserted {
            let parent = (part as NSString).deletingLastPathComponent
            var info = stat()
            if lstat(part, &info) == 0 {
                monitor.watch(part, contents: false, link: info.st_mode & S_IFMT == S_IFLNK)
            } else if missingParents.insert(parent).inserted {
                monitor.watch(parent)
            }
            part = parent
        }
    }

    func normalized(_ path: String) -> String? {
        if let known = values[path] { return known.isEmpty ? nil : known }
        let raw = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if raw.hasPrefix("/") {
            watchPath(raw)
            watchPath(GravdexFmt.normPath(raw))
        }
        let value = GravdexFmt.normalizedProjectDirectory(path)
        values[path] = value ?? ""
        return value
    }

    // Register before comparing with the stamp used to build the snapshot.
    // A simultaneous replacement either changes the stamp or queues an event.
    func watchInput(_ path: String, stamp: FileStamp?) {
        watchPath(path)
        watchPath(GravdexFmt.normPath(path))
        if stamp != nil { monitor.watch(path) }
        if FileStamp(path: path) != stamp { inputChanged = true }
    }

    func unchanged() -> Bool {
        guard monitor.complete, !inputChanged else { return false }
        inputChanged = monitor.changed()
        return !inputChanged
    }

    func fallbackDirectoriesMatch() -> Bool {
        guard !monitor.complete else { return false }
        return values.allSatisfy { (GravdexFmt.normalizedProjectDirectory($0.key) ?? "") == $0.value }
    }
}

// A generation represents both directory membership and in-place file edits.
final class StampedDirectory {
    private let directory: URL
    private let suffix: String
    private let path: String
    private(set) var stamp: FileStamp?
    private var changes: VnodeChanges?
    private var dirty = false
    private var entries: [URL: FileStamp] = [:]
    private var fallbackStamps: [(path: String, stamp: FileStamp)] = []
    private var revision: UInt64 = 0

    init(_ directory: URL, extension suffix: String) {
        self.directory = directory
        self.suffix = suffix
        path = directory.path
    }

    // The caller separately watches the directory path (including its creation).
    // Latch events until snapshot() has sampled the changed file stamps.
    func filesUnchanged(since expected: UInt64) -> Bool {
        guard expected == revision else { return false }
        if stamp == nil { return true }
        guard let changes, changes.complete else { return false }
        if !dirty { dirty = changes.changed() }
        return !dirty
    }

    func snapshot() -> (revision: UInt64, entries: [URL: FileStamp]) {
        let current = FileStamp(path: path)
        if stamp == current {
            if current == nil || filesUnchanged(since: revision) { return (revision, entries) }
            if changes?.complete == false && fallbackStamps.allSatisfy({ FileStamp(path: $0.path) == $0.stamp }) {
                return (revision, entries)
            }
        }
        let monitor = VnodeChanges()
        var next: [URL: FileStamp] = [:]
        if current != nil {
            monitor.watch(path)
            guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                changes = nil
                return (revision, entries)
            }
            for url in urls where url.pathExtension == suffix {
                monitor.watch(url.path)
                next[url] = FileStamp(url)
            }
        }
        changes = monitor
        dirty = false
        if current != stamp || next != entries { revision &+= 1 }
        stamp = current
        entries = next
        fallbackStamps = monitor.complete ? [] : next.map { ($0.key.path, $0.value) }
        return (revision, entries)
    }
}

extension GravdexPaths {
    static func withFileLock<T>(url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try exclusive(fd)
        return try body()
    }

    private static func exclusive(_ fd: Int32) throws {
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    static func appendLine(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try exclusive(fd)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                offset += n
            }
        }
    }
}

// The caller holds the sidecar lock through append, refresh and replacement.
final class LineCache<Value> {
    private var stamp: FileStamp?
    private var offset: UInt64 = 0
    private var lines: [Data] = []
    private var values: [Value] = []
    let decode: (Data) -> Value?

    init(_ decode: @escaping (Data) -> Value?) { self.decode = decode }

    func read(_ url: URL) throws -> [Value] {
        let next = FileStamp(url)
        if next == stamp { return values }
        let append = next?.inode == stamp?.inode && (next?.size ?? 0) > (stamp?.size ?? 0)
        if !append { lines = []; values = []; offset = 0 }
        guard let next else { stamp = nil; return [] }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: offset)
        let data = try file.readToEnd() ?? Data()
        var start = data.startIndex
        for i in data.indices where data[i] == 10 {
            let line = Data(data[start..<i])
            lines.append(line)
            if let value = decode(line) { values.append(value) }
            start = i + 1
        }
        offset += UInt64(start)
        stamp = next
        return values
    }

    func append(_ data: Data, to url: URL, maximum: Int) throws {
        try GravdexPaths.withFileLock(url: url) {
            try GravdexPaths.appendLine(data + Data([10]), to: url)
            _ = try read(url)
            if lines.count > maximum {
                var compact = Data()
                for line in lines.suffix(maximum) { compact.append(line); compact.append(10) }
                try GravdexPaths.atomicWrite(compact, to: url)
                let clean = values.count == lines.count
                lines = Array(lines.suffix(maximum))
                values = clean ? Array(values.suffix(maximum)) : lines.compactMap(decode)
                offset = UInt64(compact.count)
                stamp = FileStamp(url)
            }
        }
    }
}

final class JobDirectoryWatcher {
    private let source: DispatchSourceFileSystemObject
    private let signal = DispatchSemaphore(value: 0)

    init(dir: URL) throws {
        let fd = open(dir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .global())
        let registered = DispatchSemaphore(value: 0)
        source.setRegistrationHandler { registered.signal() }
        source.setEventHandler { [signal] in signal.signal() }
        source.setCancelHandler { close(fd) }
        source.activate()
        registered.wait()
    }

    func wait(seconds: Double) { _ = signal.wait(timeout: .now() + seconds) }
    deinit { source.cancel() }
}
