import Foundation
import SQLite3

// Each read owns its SQLite connection. File stamps include the WAL because its
// contents can change while the main database remains untouched.
final class AgyCatalog {
    struct Row {
        let id: String
        let title: String
        let summary: String
        let updateTime: String
        let workspacePath: String
        let workspacePaths: [String]
        let projectId: String
        let runState: String
    }

    let database: URL
    let annotations: URL
    private let lock = NSLock()
    private var cached: (db: FileStamp, wal: FileStamp?, rows: [Row], excluded: Set<String>)?
    private let annotationFiles: StampedDirectory
    private let dbPath: String
    private let walPath: String
    private var assembled: Snapshot?
    private var annotationRevision: UInt64?
    private var notes: [String: Annotation] = [:]
    private var revision: UInt64 = 0

    struct Snapshot {
        let revision: UInt64
        let db: FileStamp?
        let wal: FileStamp?
        let annotationDirectory: FileStamp?
        let rows: [Row]
        let excluded: Set<String>
        let notes: [String: Annotation]
    }
    private var metadata: [URL: (FileStamp, Annotation)] = [:]

    struct Annotation: Equatable {
        var archived = false
        var pinned = false
        var title = ""
    }

    init(database: URL, annotations: URL) {
        self.database = database
        self.annotations = annotations
        annotationFiles = StampedDirectory(annotations, extension: "pbtxt")
        dbPath = database.path
        walPath = database.path + "-wal"
    }

    func filesUnchanged(since revision: UInt64) -> Bool {
        lock.withLock {
            assembled?.revision == revision && annotationFiles.filesUnchanged(since: annotationRevision ?? 0)
        }
    }

    func watchInputs(_ snapshot: Snapshot, in directories: ProjectDirectorySnapshot) {
        directories.watchInput(dbPath, stamp: snapshot.db)
        directories.watchInput(walPath, stamp: snapshot.wal)
        directories.watchInput(annotations.path, stamp: snapshot.annotationDirectory)
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let files = annotationFiles.snapshot()
            let stamp = FileStamp(path: dbPath), wal = FileStamp(path: walPath)
            let sameDB = cached?.db == stamp && cached?.wal == wal
            if let assembled, sameDB && annotationRevision == files.revision { return assembled }
            if annotationRevision != files.revision {
                notes = readAnnotations(files.entries)
                annotationRevision = files.revision
            }
            if !sameDB {
                if let stamp { readRows(stamp: stamp, wal: wal) }
                else { cached = nil }
            }
            revision &+= 1
            let snapshot = Snapshot(revision: revision, db: cached?.db, wal: cached?.wal, annotationDirectory: annotationFiles.stamp,
                                    rows: cached?.rows ?? [], excluded: cached?.excluded ?? [], notes: notes)
            assembled = snapshot
            return snapshot
        }
    }

    /// Parses a local filesystem path or `file://` URI (both percent-encoded and unencoded),
    /// strictly rejecting non-local hosts.
    static func parseLocalFilePath(_ value: String) -> String? {
        if value.hasPrefix("/") { return value }
        let utf8 = value.utf8
        guard utf8.count > 7 else { return nil }
        // Fast-path ASCII "file://" check without ObjC URL bridging for common local workspace URIs.
        let b = utf8.startIndex
        let b1 = utf8.index(after: b), b2 = utf8.index(after: b1), b3 = utf8.index(after: b2)
        let b4 = utf8.index(after: b3), b5 = utf8.index(after: b4), b6 = utf8.index(after: b5)
        let b7 = utf8.index(after: b6)
        guard (utf8[b] == 102 || utf8[b] == 70),   // f/F
              (utf8[b1] == 105 || utf8[b1] == 73), // i/I
              (utf8[b2] == 108 || utf8[b2] == 76), // l/L
              (utf8[b3] == 101 || utf8[b3] == 69), // e/E
              utf8[b4] == 58, utf8[b5] == 47, utf8[b6] == 47 else { // ://
            return nil
        }
        // Fall back to Foundation URL when URI contains query or fragment delimiters.
        if utf8[b7...].contains(63) || utf8[b7...].contains(35) {
            if let url = URL(string: value), url.isFileURL {
                let host = (url.host ?? "").lowercased()
                guard host.isEmpty || host == "localhost" else { return nil }
                return url.path
            }
        }
        let rest = value[b7...]
        var pathSlice: Substring
        if utf8[b7] == 47 {
            pathSlice = rest
        } else if rest.count >= 10, rest.prefix(10).lowercased() == "localhost/" {
            pathSlice = rest.dropFirst(9)
        } else {
            return nil
        }
        // Match URL.path normalization: strip trailing "/" except for root "/".
        while pathSlice.count > 1 && pathSlice.hasSuffix("/") {
            pathSlice = pathSlice.dropLast()
        }
        let rawPath = String(pathSlice)
        if !rawPath.utf8.contains(37) { return rawPath }
        return rawPath.removingPercentEncoding ?? rawPath
    }

    /// Fast JSON string-array parser (`["...","..."]`), falling back to `[raw]` if not a JSON string array.
    static func parseWorkspaceURIs(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [raw] }
        let parsed: [String]? = raw.utf8.withContiguousStorageIfAvailable { buf in
            Self.parseJSONStringArray(buf)
        } ?? Array(raw.utf8).withUnsafeBufferPointer { buf in
            Self.parseJSONStringArray(buf)
        }
        return parsed ?? [raw]
    }

    private static func parseJSONStringArray(_ buf: UnsafeBufferPointer<UInt8>) -> [String]? {
        let n = buf.count
        var i = 0
        @inline(__always) func skipWS() {
            while i < n {
                let b = buf[i]
                if b == 32 || b == 9 || b == 10 || b == 13 { i += 1 } else { break }
            }
        }
        skipWS()
        guard i < n, buf[i] == 91 /* '[' */ else { return nil }
        i += 1
        skipWS()
        var out: [String] = []
        if i < n && buf[i] == 93 /* ']' */ {
            i += 1
            skipWS()
            return i == n ? out : nil
        }
        while i < n {
            guard buf[i] == 34 /* '"' */, let str = parseJSONString(buf, index: &i) else { return nil }
            out.append(str)
            skipWS()
            guard i < n else { return nil }
            if buf[i] == 44 /* ',' */ {
                i += 1
                skipWS()
            } else if buf[i] == 93 /* ']' */ {
                i += 1
                skipWS()
                return i == n ? out : nil
            } else {
                return nil
            }
        }
        return nil
    }

    private static func hexVal(_ b: UInt8) -> UInt32? {
        if b >= 48 && b <= 57 { return UInt32(b - 48) }
        if b >= 65 && b <= 70 { return UInt32(b - 55) }
        if b >= 97 && b <= 102 { return UInt32(b - 87) }
        return nil
    }

    private static func parseHex4(_ buf: UnsafeBufferPointer<UInt8>, at pos: Int) -> UInt32? {
        guard pos + 4 <= buf.count,
              let h0 = hexVal(buf[pos]),
              let h1 = hexVal(buf[pos + 1]),
              let h2 = hexVal(buf[pos + 2]),
              let h3 = hexVal(buf[pos + 3]) else { return nil }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    private static func parseJSONString(_ buf: UnsafeBufferPointer<UInt8>, index i: inout Int) -> String? {
        let n = buf.count
        guard i < n, buf[i] == 34 else { return nil }
        i += 1
        let start = i
        var hasEscape = false
        var closed = false
        while i < n {
            let b = buf[i]
            if b == 34 {
                let end = i
                i += 1
                closed = true
                if !hasEscape {
                    return String(decoding: UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: end - start), as: UTF8.self)
                }
                break
            }
            if b == 92 {
                hasEscape = true
                guard i + 1 < n else { return nil }
                i += 2
                continue
            }
            if b < 0x20 { return nil }
            i += 1
        }
        guard closed && hasEscape else { return nil }
        // Slow path: decode escapes from start ..< (i - 1).
        let end = i - 1
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var p = start
        while p < end {
            let b = buf[p]
            if b != 92 {
                out.append(b)
                p += 1
                continue
            }
            p += 1
            guard p < end else { return nil }
            let esc = buf[p]
            p += 1
            switch esc {
            case 34: out.append(34)
            case 92: out.append(92)
            case 47: out.append(47)
            case 98: out.append(8)
            case 102: out.append(12)
            case 110: out.append(10)
            case 114: out.append(13)
            case 116: out.append(9)
            case 117:
                guard let u1 = parseHex4(buf, at: p) else { return nil }
                p += 4
                let scalarVal: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    guard p + 6 <= end, buf[p] == 92, buf[p + 1] == 117,
                          let u2 = parseHex4(buf, at: p + 2), u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                    p += 6
                    scalarVal = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
                } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                    return nil
                } else {
                    scalarVal = u1
                }
                guard let scalar = UnicodeScalar(scalarVal) else { return nil }
                for u in scalar.utf8 { out.append(u) }
            default:
                return nil
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func readRows(stamp: FileStamp, wal: FileStamp?) {
        if let result = queryRows(path: dbPath, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX) {
            cached = (stamp, wal, result.rows, result.excluded)
            return
        }
        // After the last writer closes, macOS SQLite can require a WAL index
        // even for a fully checkpointed file. Never ignore a live WAL/journal.
        func checkpointIsStable() -> Bool {
            FileStamp(path: dbPath) == stamp && FileStamp(path: walPath) == nil &&
                FileStamp(path: dbPath + "-journal") == nil
        }
        guard wal == nil, checkpointIsStable(),
              let result = queryRows(path: database.absoluteURL.absoluteString + "?immutable=1",
                                     flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI),
              checkpointIsStable() else { return }
        cached = (stamp, nil, result.rows, result.excluded)
    }

    private func queryRows(path: String, flags: Int32) -> (rows: [Row], excluded: Set<String>)? {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard rc == SQLITE_OK, let handle else { return nil }
        sqlite3_busy_timeout(handle, 200)
        // Hold one read transaction across both SELECTs for a consistent WAL snapshot.
        guard sqlite3_exec(handle, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_exec(handle, "END", nil, nil, nil) }

        var rows: [Row] = []
        rows.reserveCapacity(100)
        var excluded = Set<String>()
        func scan(_ sql: String, _ visit: (OpaquePointer) -> Void) -> Bool {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
            defer { sqlite3_finalize(statement) }
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW { visit(statement); code = sqlite3_step(statement) }
            return code == SQLITE_DONE
        }
        @inline(__always) func col(_ statement: OpaquePointer, _ i: Int32) -> String {
            guard let ptr = sqlite3_column_text(statement, i) else { return "" }
            let len = Int(sqlite3_column_bytes(statement, i))
            if len <= 0 { return "" }
            return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        }
        // Some worker runs have depth zero and no parent. Filter by role, not
        // by title: two user conversations may legitimately have the same name.
        var columns = Set<String>()
        guard scan("PRAGMA table_info(conversation_summaries)", { columns.insert(col($0, 1)) }) else { return nil }
        var conditions = ["coalesce(nesting_depth, 1) = 0",
                          "coalesce(project_id, '') NOT IN ('outside-of-project','default-cli-project')"]
        for field in ["agent_name", "parent_conversation_id"] where columns.contains(field) {
            conditions.append("trim(coalesce(\(field), '')) = ''")
        }
        let isMain = conditions.joined(separator: " AND ")
        var uriPathsCache: [String: [String]] = [:]
        uriPathsCache.reserveCapacity(16)
        let query = """
        SELECT conversation_id, title, preview, last_modified_time, workspace_uris, status, project_id, not_fully_idle
        FROM conversation_summaries WHERE \(isMain) ORDER BY last_modified_time DESC
        """
        guard scan(query, { statement in
            let raw = col(statement, 4)
            let paths: [String]
            if let hit = uriPathsCache[raw] {
                paths = hit
            } else {
                let parsed = Self.parseWorkspaceURIs(raw).compactMap(Self.parseLocalFilePath)
                uriPathsCache[raw] = parsed
                paths = parsed
            }
            let updateRaw = col(statement, 3)
            let updateTime = updateRaw.contains(" ") ? updateRaw.replacingOccurrences(of: " ", with: "T") : updateRaw
            let statusStr = col(statement, 5)
            let running = statusStr == "CASCADE_RUN_STATUS_RUNNING" || sqlite3_column_int(statement, 7) != 0
            rows.append(Row(
                id: col(statement, 0),
                title: col(statement, 1),
                summary: col(statement, 2),
                updateTime: updateTime,
                workspacePath: paths.first ?? "",
                workspacePaths: paths,
                projectId: col(statement, 6),
                runState: running ? "RUN_STATE_RUNNING" : "RUN_STATE_IDLE"
            ))
        }), scan("SELECT conversation_id FROM conversation_summaries WHERE NOT (\(isMain))", { statement in
            let id = col(statement, 0)
            if !id.isEmpty { excluded.insert(id) }
        }) else { return nil }
        return (rows, excluded)
    }

    /// Single-pass Protobuf TextFormat scanner for top-level `archived`, `pinned`, and `title` fields.
    /// Tracks message/array nesting so nested fields never clobber top-level annotations, and decodes
    /// Protobuf octal UTF-8 byte escapes, hex/unicode escapes, single-quoted strings, and adjacent literals.
    static func parseAnnotation(_ data: Data) -> Annotation {
        var note = Annotation()
        data.withUnsafeBytes { rawBuf in
            let buf = rawBuf.bindMemory(to: UInt8.self)
            let n = buf.count
            var i = 0
            var depth = 0

            @inline(__always) func isIdentStart(_ b: UInt8) -> Bool {
                (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
            }
            @inline(__always) func isIdentChar(_ b: UInt8) -> Bool {
                isIdentStart(b) || (b >= 48 && b <= 57)
            }
            @inline(__always) func skipSpacesAndComments() {
                while i < n {
                    let b = buf[i]
                    if b == 32 || b == 9 || b == 10 || b == 13 || b == 11 || b == 12 {
                        i += 1
                    } else if b == 35 /* '#' */ {
                        i += 1
                        while i < n && buf[i] != 10 { i += 1 }
                    } else if b == 47 && i + 1 < n && buf[i + 1] == 47 /* '//' */ {
                        i += 2
                        while i < n && buf[i] != 10 { i += 1 }
                    } else {
                        break
                    }
                }
            }
            func skipStringLiteral() {
                let quote = buf[i]
                i += 1
                while i < n {
                    let b = buf[i]
                    if b == 92 {
                        i += 2
                    } else if b == quote {
                        i += 1
                        return
                    } else {
                        i += 1
                    }
                }
            }
            func decodeSingleLiteral(into out: inout [UInt8]) -> Bool {
                guard i < n, buf[i] == 34 || buf[i] == 39 else { return false }
                let quote = buf[i]
                i += 1
                while i < n {
                    let b = buf[i]
                    if b == quote {
                        i += 1
                        return true
                    }
                    if b != 92 {
                        out.append(b)
                        i += 1
                        continue
                    }
                    i += 1
                    guard i < n else { return false }
                    let esc = buf[i]
                    if esc >= 48 && esc <= 55 {
                        // Octal byte escape (1 to 3 octal digits) used by Protobuf TextFormat for UTF-8 bytes.
                        var val = UInt32(esc - 48)
                        i += 1
                        if i < n && buf[i] >= 48 && buf[i] <= 55 {
                            val = (val << 3) | UInt32(buf[i] - 48)
                            i += 1
                            if i < n && buf[i] >= 48 && buf[i] <= 55 {
                                val = (val << 3) | UInt32(buf[i] - 48)
                                i += 1
                            }
                        }
                        out.append(UInt8(val & 0xFF))
                        continue
                    }
                    i += 1
                    switch esc {
                    case 97: out.append(7)    // \a
                    case 98: out.append(8)    // \b
                    case 102: out.append(12)  // \f
                    case 110: out.append(10)  // \n
                    case 114: out.append(13)  // \r
                    case 116: out.append(9)   // \t
                    case 118: out.append(11)  // \v
                    case 92: out.append(92)   // \\
                    case 39: out.append(39)   // \'
                    case 34: out.append(34)   // \"
                    case 63: out.append(63)   // \?
                    case 120, 88: // \xHH
                        guard i < n, let h1 = hexVal(buf[i]) else { return false }
                        var val = h1
                        i += 1
                        if i < n, let h2 = hexVal(buf[i]) {
                            val = (val << 4) | h2
                            i += 1
                        }
                        out.append(UInt8(val & 0xFF))
                    case 117: // \uHHHH
                        guard let u1 = parseHex4(buf, at: i) else { return false }
                        i += 4
                        let scalarVal: UInt32
                        if u1 >= 0xD800 && u1 <= 0xDBFF {
                            guard i + 6 <= n, buf[i] == 92, buf[i + 1] == 117,
                                  let u2 = parseHex4(buf, at: i + 2), u2 >= 0xDC00 && u2 <= 0xDFFF else { return false }
                            i += 6
                            scalarVal = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
                        } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                            return false
                        } else {
                            scalarVal = u1
                        }
                        guard let scalar = UnicodeScalar(scalarVal) else { return false }
                        for u in scalar.utf8 { out.append(u) }
                    case 85: // \UHHHHHHHH
                        guard i + 8 <= n,
                              let hi = parseHex4(buf, at: i),
                              let lo = parseHex4(buf, at: i + 4),
                              let scalar = UnicodeScalar((hi << 16) | lo) else { return false }
                        i += 8
                        for u in scalar.utf8 { out.append(u) }
                    default:
                        return false
                    }
                }
                return false
            }
            func matchKey(_ start: Int, _ len: Int, _ expected: StaticString) -> Bool {
                guard len == expected.utf8CodeUnitCount else { return false }
                return expected.withUTF8Buffer { exp in
                    for k in 0..<len where buf[start + k] != exp[k] { return false }
                    return true
                }
            }

            while i < n {
                skipSpacesAndComments()
                guard i < n else { break }
                let b = buf[i]
                if b == 123 || b == 60 || b == 91 { // '{', '<', '['
                    depth += 1
                    i += 1
                    continue
                }
                if b == 125 || b == 62 || b == 93 { // '}', '>', ']'
                    if depth > 0 { depth -= 1 }
                    i += 1
                    continue
                }
                if b == 34 || b == 39 {
                    skipStringLiteral()
                    continue
                }
                if depth == 0 && isIdentStart(b) {
                    let keyStart = i
                    i += 1
                    while i < n && isIdentChar(buf[i]) { i += 1 }
                    let keyLen = i - keyStart
                    skipSpacesAndComments()
                    guard i < n, buf[i] == 58 /* ':' */ else { continue }
                    i += 1
                    skipSpacesAndComments()
                    guard i < n else { break }

                    if matchKey(keyStart, keyLen, "archived") || matchKey(keyStart, keyLen, "pinned") {
                        let isArchived = matchKey(keyStart, keyLen, "archived")
                        let valStart = i
                        while i < n && isIdentChar(buf[i]) { i += 1 }
                        let valLen = i - valStart
                        let parsedBool: Bool?
                        if matchKey(valStart, valLen, "true") || matchKey(valStart, valLen, "True")
                            || matchKey(valStart, valLen, "t") || matchKey(valStart, valLen, "1") {
                            parsedBool = true
                        } else if matchKey(valStart, valLen, "false") || matchKey(valStart, valLen, "False")
                            || matchKey(valStart, valLen, "f") || matchKey(valStart, valLen, "0") {
                            parsedBool = false
                        } else {
                            parsedBool = nil
                        }
                        if let parsedBool {
                            if isArchived { note.archived = parsedBool } else { note.pinned = parsedBool }
                        }
                    } else if matchKey(keyStart, keyLen, "title") {
                        if buf[i] == 34 || buf[i] == 39 {
                            var decoded: [UInt8] = []
                            var ok = true
                            while i < n && (buf[i] == 34 || buf[i] == 39) {
                                if !decodeSingleLiteral(into: &decoded) {
                                    ok = false
                                    break
                                }
                                skipSpacesAndComments()
                            }
                            if ok {
                                note.title = String(decoding: decoded, as: UTF8.self)
                            }
                        }
                    }
                    continue
                }
                i += 1
            }
        }
        return note
    }

    private func readAnnotations(_ files: [URL: FileStamp]) -> [String: Annotation] {
        metadata = metadata.filter { files[$0.key] != nil }
        var result: [String: Annotation] = [:]
        result.reserveCapacity(files.count)
        for (file, stamp) in files {
            if metadata[file]?.0 != stamp {
                guard let data = GravdexPaths.readFileFast(path: file.path, sizeHint: Int(clamping: stamp.size)) else {
                    metadata.removeValue(forKey: file)
                    continue
                }
                let note = Self.parseAnnotation(data)
                metadata[file] = (stamp, note)
            }
            if let cached = metadata[file]?.1 {
                let filename = file.lastPathComponent
                let key = filename.hasSuffix(".pbtxt") ? String(filename.dropLast(6)) : file.deletingPathExtension().lastPathComponent
                result[key] = cached
            }
        }
        return result
    }
}
