import Foundation
import Darwin

struct FileStamp: Equatable {
    let inode: UInt64
    let seconds: Int
    let nanos: Int
    let size: Int64

    init?(_ url: URL) {
        var s = stat()
        guard stat(url.path, &s) == 0 else { return nil }
        inode = s.st_ino
        seconds = s.st_mtimespec.tv_sec
        nanos = s.st_mtimespec.tv_nsec
        size = s.st_size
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
