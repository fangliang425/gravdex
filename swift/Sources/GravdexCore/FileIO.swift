import Foundation
import Darwin

struct FileStamp: Equatable {
    let device: dev_t
    let inode: UInt64
    let seconds: Int
    let nanos: Int
    let size: Int64

    init(stat s: stat) {
        device = s.st_dev
        inode = s.st_ino
        seconds = s.st_mtimespec.tv_sec
        nanos = s.st_mtimespec.tv_nsec
        size = s.st_size
    }

    init?(_ url: URL) {
        self.init(path: url.path)
    }

    init?(path: String) {
        var s = stat()
        guard stat(path, &s) == 0 else { return nil }
        self.init(stat: s)
    }

    init?(linkPath: String) {
        var s = stat()
        guard lstat(linkPath, &s) == 0 else { return nil }
        self.init(stat: s)
    }
}

// The owner serializes access. A nonblocking kevent64(KEVENT_FLAG_IMMEDIATE)
// checks every registered vnode in one fast syscall (~200ns). On descriptor
// exhaustion the caller falls back to file stamps.
final class VnodeChanges {
    private struct VnodeKey: Hashable {
        let dev: dev_t
        let ino: UInt64
    }

    // Three indexes can coexist, with old and new subscriptions briefly
    // overlapping during refresh. Reserve plenty of FDs for RPC, SQLite and HTTP,
    // while capping the budget so high RLIMIT_NOFILE cannot open unbounded FDs.
    private static let descriptorBudget: Int = {
        let raw = sysconf(_SC_OPEN_MAX)
        let scaled = raw > 0 ? Int(raw) / 12 : 1
        return min(512, max(1, scaled))
    }()

    private var queue: Int32 = kqueue()
    private var descriptors: [Int32] = []
    private var byInode: [VnodeKey: (fd: Int32, fflags: UInt32)] = [:]
    private var pendingChanges: [kevent64_s] = []
    private(set) var complete = true

    init() {
        complete = queue >= 0
        if complete { _ = fcntl(queue, F_SETFD, FD_CLOEXEC) }
    }

    private func enqueue(fd: Int32, fflags: UInt32) {
        pendingChanges.append(kevent64_s(
            ident: UInt64(fd),
            filter: Int16(EVFILT_VNODE),
            flags: UInt16(EV_ADD | EV_CLEAR),
            fflags: fflags,
            data: 0,
            udata: 0,
            ext: (0, 0)
        ))
    }

    /// Commits all queued EV_ADD registrations in a single kevent64 syscall.
    func flush() {
        guard complete, !pendingChanges.isEmpty else { return }
        let count = Int32(pendingChanges.count)
        let ok = pendingChanges.withUnsafeBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return true }
            while true {
                let rc = kevent64(queue, base, count, nil, 0, 0, nil)
                if rc == 0 { return true }
                if errno == EINTR { continue }
                return false
            }
        }
        pendingChanges.removeAll(keepingCapacity: true)
        if !ok { fallBackToStamps() }
    }

    @discardableResult
    func watch(_ path: String, contents: Bool = true, link: Bool = false, statInfo: stat? = nil, immediate: Bool = true) -> Int32 {
        guard complete else { return -1 }
        var flags = UInt32(NOTE_RENAME | NOTE_DELETE | NOTE_REVOKE | NOTE_ATTRIB)
        if contents { flags |= UInt32(NOTE_WRITE | NOTE_EXTEND) }

        if let info = statInfo {
            let key = VnodeKey(dev: info.st_dev, ino: info.st_ino)
            if let existing = byInode[key] {
                if (existing.fflags & flags) == flags { return existing.fd }
                let merged = existing.fflags | flags
                enqueue(fd: existing.fd, fflags: merged)
                byInode[key] = (existing.fd, merged)
                if immediate { flush() }
                return complete ? existing.fd : -1
            }
        }

        guard descriptors.count < Self.descriptorBudget else { fallBackToStamps(); return -1 }
        let fd = open(path, O_EVTONLY | O_CLOEXEC | (link ? O_SYMLINK : 0))
        guard fd >= 0 else { fallBackToStamps(); return -1 }

        var st = stat()
        let key: VnodeKey?
        if let info = statInfo {
            key = VnodeKey(dev: info.st_dev, ino: info.st_ino)
        } else if fstat(fd, &st) == 0 {
            let k = VnodeKey(dev: st.st_dev, ino: st.st_ino)
            if let existing = byInode[k] {
                close(fd)
                if (existing.fflags & flags) == flags { return existing.fd }
                let merged = existing.fflags | flags
                enqueue(fd: existing.fd, fflags: merged)
                byInode[k] = (existing.fd, merged)
                if immediate { flush() }
                return complete ? existing.fd : -1
            }
            key = k
        } else {
            key = nil
        }

        descriptors.append(fd)
        if let key { byInode[key] = (fd, flags) }
        enqueue(fd: fd, fflags: flags)
        if immediate { flush() }
        return complete ? fd : -1
    }

    private func fallBackToStamps() {
        complete = false
        pendingChanges.removeAll()
        for fd in descriptors { close(fd) }
        descriptors.removeAll()
        byInode.removeAll()
        if queue >= 0 {
            close(queue)
            queue = -1
        }
    }

    func changed() -> Bool {
        if !pendingChanges.isEmpty { flush() }
        guard queue >= 0, complete else { return true }
        var event = kevent64_s()
        while true {
            let rc = kevent64(queue, nil, 0, &event, 1, UInt32(KEVENT_FLAG_IMMEDIATE), nil)
            if rc < 0 && errno == EINTR { continue }
            return rc != 0
        }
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

    @inline(__always)
    private static func parentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        if slash == path.startIndex { return "/" }
        return String(path[..<slash])
    }

    private func watchPath(_ path: String) {
        var part = path
        while part.count > 1 && part.hasSuffix("/") { part.removeLast() }
        while part != "/" && !part.isEmpty && watched.insert(part).inserted {
            let parent = Self.parentPath(of: part)
            var info = stat()
            if lstat(part, &info) == 0 {
                let isLink = (info.st_mode & S_IFMT) == S_IFLNK
                monitor.watch(part, contents: false, link: isLink, statInfo: info, immediate: false)
            } else {
                // Only watch parent when it exists; otherwise keep climbing until
                // we reach the deepest existing ancestor so missing subtrees do not
                // poison the entire kqueue monitor.
                var parentInfo = stat()
                if !parent.isEmpty && lstat(parent, &parentInfo) == 0, missingParents.insert(parent).inserted {
                    let parentIsLink = (parentInfo.st_mode & S_IFMT) == S_IFLNK
                    if parentIsLink {
                        monitor.watch(parent, contents: false, link: true, statInfo: parentInfo, immediate: false)
                        var targetInfo = stat()
                        if stat(parent, &targetInfo) == 0 {
                            monitor.watch(parent, contents: true, link: false, statInfo: targetInfo, immediate: false)
                        }
                    } else {
                        monitor.watch(parent, contents: true, link: false, statInfo: parentInfo, immediate: false)
                    }
                }
            }
            part = parent
        }
    }

    func normalized(_ path: String) -> String? {
        if let known = values[path] { return known.isEmpty ? nil : known }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("~") ? (trimmed as NSString).expandingTildeInPath : trimmed
        if raw.hasPrefix("/") {
            watchPath(raw)
            let norm = GravdexFmt.normPath(raw)
            if norm != raw { watchPath(norm) }
            monitor.flush()
        }
        let value = GravdexFmt.normalizedProjectDirectory(path)
        values[path] = value ?? ""
        return value
    }

    // Register before comparing with the stamp used to build the snapshot.
    // A simultaneous replacement either changes the stamp or queues an event.
    func watchInput(_ path: String, stamp: FileStamp?) {
        watchPath(path)
        let norm = GravdexFmt.normPath(path)
        if norm != path { watchPath(norm) }
        if stamp != nil { monitor.watch(path, contents: true, immediate: false) }
        monitor.flush()
        if FileStamp(path: path) != stamp { inputChanged = true }
    }

    func unchanged() -> Bool {
        guard monitor.complete, !inputChanged else { return false }
        inputChanged = monitor.changed()
        return !inputChanged
    }

    func fallbackDirectoriesMatch() -> Bool {
        guard !monitor.complete, !inputChanged else { return false }
        return values.allSatisfy { (GravdexFmt.normalizedProjectDirectory($0.key) ?? "") == $0.value }
    }
}

// A generation represents both directory membership and in-place file edits.
final class StampedDirectory {
    private let directory: URL
    private let suffix: String
    private let suffixBytes: [UInt8]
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
        self.suffixBytes = Array(suffix.utf8)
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

    private func listMatchingNames() -> [String]? {
        guard let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        var names: [String] = []
        let suffixLen = suffixBytes.count
        while let entry = readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            if nameLen == 0 { continue }
            let matched = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String? in
                let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
                // Skip "." and ".."
                if raw[0] == 46 && (nameLen == 1 || (nameLen == 2 && raw[1] == 46)) { return nil }
                if suffixLen > 0 {
                    // Match URL.pathExtension == suffix: requires '.' at index > 0 followed by exact suffix.
                    guard nameLen > suffixLen + 1 else { return nil }
                    let dotIdx = nameLen - suffixLen - 1
                    guard raw[dotIdx] == 46 else { return nil }
                    for i in 0..<suffixLen where raw[dotIdx + 1 + i] != suffixBytes[i] {
                        return nil
                    }
                }
                return String(decoding: UnsafeBufferPointer(start: raw, count: nameLen), as: UTF8.self)
            }
            if let matched { names.append(matched) }
        }
        return names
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
        var resolvedStamp = current
        if current != nil {
            let dirFd = monitor.watch(path, immediate: true)
            if dirFd >= 0 {
                var dirSt = stat()
                resolvedStamp = fstat(dirFd, &dirSt) == 0 ? FileStamp(stat: dirSt) : FileStamp(path: path)
            } else {
                resolvedStamp = FileStamp(path: path)
            }
            if resolvedStamp != nil {
                guard let names = listMatchingNames() else {
                    if FileStamp(path: path) == nil {
                        changes = VnodeChanges()
                        dirty = false
                        if stamp != nil || !entries.isEmpty { revision &+= 1 }
                        stamp = nil
                        entries = [:]
                        fallbackStamps = []
                        return (revision, entries)
                    }
                    changes = nil
                    return (revision, entries)
                }
                next.reserveCapacity(names.count)
                var opened: [(url: URL, filePath: String, fd: Int32)] = []
                opened.reserveCapacity(names.count)
                for name in names {
                    let url = directory.appendingPathComponent(name)
                    let filePath = url.path
                    let fd = monitor.watch(filePath, immediate: false)
                    opened.append((url, filePath, fd))
                }
                // Register all watched files in one kevent64 syscall BEFORE stamping them.
                monitor.flush()
                if monitor.complete {
                    for item in opened {
                        var st = stat()
                        if item.fd >= 0 && fstat(item.fd, &st) == 0 {
                            next[item.url] = FileStamp(stat: st)
                        } else if let fileStamp = FileStamp(path: item.filePath) {
                            next[item.url] = fileStamp
                        }
                    }
                } else {
                    for item in opened {
                        if let fileStamp = FileStamp(path: item.filePath) {
                            next[item.url] = fileStamp
                        }
                    }
                }
            }
        }
        changes = monitor
        dirty = false
        if resolvedStamp != stamp || next != entries { revision &+= 1 }
        stamp = resolvedStamp
        entries = next
        fallbackStamps = monitor.complete ? [] : next.map { ($0.key.path, $0.value) }
        return (revision, entries)
    }
}

extension GravdexPaths {
    static func withFileLock<T>(url: URL, _ body: () throws -> T) throws -> T {
        let lockPath = url.path + ".lock"
        var fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 && errno == ENOENT {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        }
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

    static func writeAll(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                offset += n
            }
        }
    }

    // Caller serializes writers. Separate a torn final row before appending.
    static func appendJSONLine(_ data: Data, to url: URL, knownBoundary: Bool = false) throws {
        var line = Data()
        if !knownBoundary, let stamp = FileStamp(url), stamp.size > 0 {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            var last: UInt8 = 0
            guard pread(fd, &last, 1, stamp.size - 1) == 1 else { throw POSIXError(.EIO) }
            if last != 10 { line.append(10) }
        }
        line.append(data)
        line.append(10)
        try appendLine(line, to: url)
    }

    static func appendLine(_ data: Data, to url: URL) throws {
        var fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 && errno == ENOENT {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try exclusive(fd)
        try writeAll(data, to: fd)
    }

    /// Reads an entire file and its matching fstat stamp atomically from a single descriptor.
    static func readFileWithStamp(path: String) throws -> (stamp: FileStamp, data: Data)? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let stamp = FileStamp(stat: st)
        let data = try readRemaining(fd: fd, hintSize: Int(clamping: st.st_size))
        return (stamp, data)
    }

    /// Reads a file using a known size hint without an extra fstat syscall.
    static func readFileFast(path: String, sizeHint: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return try? readRemaining(fd: fd, hintSize: sizeHint)
    }

    static func readRemaining(fd: Int32, hintSize: Int = 0) throws -> Data {
        if hintSize > 0 && hintSize <= 16 * 1024 * 1024 {
            var result = Data(count: hintSize)
            var total = 0
            let eofReached = try result.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                while total < hintSize {
                    let n = Darwin.read(fd, base.advanced(by: total), hintSize - total)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(.init(rawValue: errno) ?? .EIO)
                    }
                    if n == 0 { return true }
                    total += n
                }
                return false
            }
            if total < hintSize {
                result.count = total
                return result
            }
            if eofReached { return result }
            // Check whether file grew past hintSize.
            try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 8192) { scratch in
                guard let base = scratch.baseAddress else { return }
                while true {
                    let n = Darwin.read(fd, base, scratch.count)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(.init(rawValue: errno) ?? .EIO)
                    }
                    if n == 0 { break }
                    result.append(base, count: n)
                }
            }
            return result
        }
        var result = Data()
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16384) { scratch in
            guard let base = scratch.baseAddress else { return }
            while true {
                let n = Darwin.read(fd, base, scratch.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }
                result.append(base, count: n)
            }
        }
        return result
    }
}

// The caller holds the sidecar lock through append, refresh and replacement.
final class LineCache<Value> {
    private var stamp: FileStamp?
    private var offset: UInt64 = 0
    private var buffer = Data()
    private var lineStarts: [Int] = []
    private var lineValid: [Bool] = []
    private var values: [Value] = []
    private let decodeBytes: (UnsafeBufferPointer<UInt8>, Range<Int>) -> Value?

    init(_ decode: @escaping (Data) -> Value?) {
        self.decodeBytes = { bytes, range in
            if range.isEmpty { return decode(Data()) }
            guard let base = bytes.baseAddress else { return decode(Data()) }
            let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: range.lowerBound)),
                             count: range.count,
                             deallocator: .none)
            return decode(slice)
        }
    }

    init(decodeBytes: @escaping (UnsafeBufferPointer<UInt8>, Range<Int>) -> Value?) {
        self.decodeBytes = decodeBytes
    }

    func reset() {
        stamp = nil
        offset = 0
        buffer.removeAll(keepingCapacity: false)
        lineStarts.removeAll(keepingCapacity: false)
        lineValid.removeAll(keepingCapacity: false)
        values.removeAll(keepingCapacity: false)
    }

    func read(_ url: URL) throws -> [Value] {
        try readWithStamp(url).values
    }

    func readWithStamp(_ url: URL) throws -> (stamp: FileStamp?, values: [Value]) {
        let path = url.path
        let quick = FileStamp(path: path)
        if quick == stamp { return (stamp, values) }
        guard quick != nil else {
            reset()
            return (nil, [])
        }
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT {
                reset()
                return (nil, [])
            }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let next = FileStamp(stat: st)
        if next == stamp { return (stamp, values) }

        let isAppend = next.device == stamp?.device
            && next.inode == stamp?.inode
            && next.size > (stamp?.size ?? 0)
            && UInt64(next.size) >= offset
        let seekOffset: UInt64 = isAppend ? offset : 0
        if seekOffset > 0 {
            guard lseek(fd, off_t(seekOffset), SEEK_SET) >= 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
        let expectedBytes = max(0, Int(clamping: next.size) - Int(clamping: seekOffset))
        let chunk = try GravdexPaths.readRemaining(fd: fd, hintSize: expectedBytes)

        if !isAppend {
            reset()
        }

        var consumed = 0
        chunk.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return }
            let count = bytes.count
            var start = 0
            let baseOffset = buffer.count
            while start < count {
                guard let found = memchr(base.advanced(by: start), 10, count - start) else { break }
                let nl = UnsafeRawPointer(found) - UnsafeRawPointer(base)
                lineStarts.append(baseOffset + start)
                if let value = decodeBytes(bytes, start..<nl) {
                    values.append(value)
                    lineValid.append(true)
                } else {
                    lineValid.append(false)
                }
                start = nl + 1
            }
            consumed = start
            if consumed > 0 {
                buffer.append(base, count: consumed)
            }
        }
        offset += UInt64(consumed)
        stamp = next
        return (next, values)
    }

    /// Invokes `visit` with the raw UTF-8 line bytes of the last `limit` valid lines in reverse order (newest first).
    func forEachTrailingValidLine(limit: Int, _ visit: (Data) -> Void) {
        guard limit > 0, !lineStarts.isEmpty else { return }
        var remaining = limit
        let totalLines = lineStarts.count
        let bufCount = buffer.count
        buffer.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var idx = totalLines - 1
            while idx >= 0 && remaining > 0 {
                if lineValid[idx] {
                    let start = lineStarts[idx]
                    let end = (idx + 1 < totalLines ? lineStarts[idx + 1] : bufCount) - 1
                    if end >= start {
                        let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: start)),
                                         count: end - start,
                                         deallocator: .none)
                        visit(slice)
                    }
                    remaining -= 1
                }
                idx -= 1
            }
        }
    }

    func append(_ data: Data, to url: URL, maximum: Int) throws {
        let cap = max(0, maximum)
        try GravdexPaths.withFileLock(url: url) {
            let boundary = stamp.map { UInt64($0.size) == offset && FileStamp(url) == $0 } ?? false
            try GravdexPaths.appendJSONLine(data, to: url, knownBoundary: boundary)
            _ = try readWithStamp(url)
            if lineStarts.count > cap {
                if cap == 0 {
                    try GravdexPaths.atomicWrite(Data(), to: url, mode: 0o600)
                    reset()
                    stamp = FileStamp(url)
                } else {
                    let dropLines = lineStarts.count - cap
                    let cutByte = lineStarts[dropLines]
                    let compact = Data(buffer[cutByte..<buffer.count])
                    try GravdexPaths.atomicWrite(compact, to: url, mode: 0o600)
                    var droppedValues = 0
                    for i in 0..<dropLines where lineValid[i] { droppedValues += 1 }
                    if droppedValues > 0 { values.removeFirst(droppedValues) }
                    lineValid.removeFirst(dropLines)
                    lineStarts = lineStarts[dropLines...].map { $0 - cutByte }
                    buffer = compact
                    offset = UInt64(compact.count)
                    stamp = FileStamp(url)
                }
            }
        }
    }
}

final class JobDirectoryWatcher {
    private let kq: Int32
    private let fd: Int32

    init(dir: URL) throws {
        let dirFD = open(dir.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let queue = kqueue()
        guard queue >= 0 else {
            let err = errno
            close(dirFD)
            throw POSIXError(.init(rawValue: err) ?? .EIO)
        }
        _ = fcntl(queue, F_SETFD, FD_CLOEXEC)
        var change = kevent64_s(
            ident: UInt64(dirFD),
            filter: Int16(EVFILT_VNODE),
            flags: UInt16(EV_ADD | EV_CLEAR),
            fflags: UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_DELETE),
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        var rc: Int32 = -1
        var regErr: Int32 = 0
        while true {
            rc = kevent64(queue, &change, 1, nil, 0, 0, nil)
            if rc == 0 { break }
            regErr = errno
            if regErr != EINTR { break }
        }
        guard rc == 0 else {
            close(queue)
            close(dirFD)
            throw POSIXError(.init(rawValue: regErr) ?? .EIO)
        }
        self.kq = queue
        self.fd = dirFD
    }

    func wait(seconds: Double) {
        withExtendedLifetime(self) {
            let clamped = (seconds.isFinite && seconds > 0) ? min(seconds, 86_400) : 0
            let deadline = clamped > 0 ? ProcessInfo.processInfo.systemUptime + clamped : 0
            var event = kevent64_s()
            while true {
                let remaining = clamped > 0 ? max(0, deadline - ProcessInfo.processInfo.systemUptime) : 0
                let whole = floor(remaining)
                let nanos = Int((remaining - whole) * 1_000_000_000)
                var ts = timespec(tv_sec: Int(whole), tv_nsec: max(0, min(999_999_999, nanos)))
                let rc = kevent64(kq, nil, 0, &event, 1, 0, &ts)
                if rc < 0 {
                    let err = errno
                    if err == EINTR {
                        if clamped == 0 || ProcessInfo.processInfo.systemUptime >= deadline { return }
                        continue
                    }
                    // Back off briefly on unexpected kernel error (e.g. EBADF) to prevent busy-spin.
                    if clamped > 0 && remaining > 0 {
                        Thread.sleep(forTimeInterval: min(0.05, remaining))
                    }
                    return
                }
                return
            }
        }
    }

    deinit {
        close(kq)
        close(fd)
    }
}
