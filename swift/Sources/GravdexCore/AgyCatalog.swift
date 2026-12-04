import Foundation
import SQLite3

// Each read owns its SQLite connection. File stamps include the WAL because its
// contents can change while the main database remains untouched.
final class AgyCatalog {
    let database: URL
    let annotations: URL
    private let lock = NSLock()
    private var cached: (db: FileStamp, wal: FileStamp?, rows: [[String: Any]], excluded: Set<String>)?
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
        let rows: [[String: Any]]
        let excluded: Set<String>
        let notes: [String: Annotation]
    }
    private var metadata: [URL: (FileStamp, Annotation)] = [:]

    struct Annotation {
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

    private func readRows(stamp: FileStamp, wal: FileStamp?) {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(handle) }
        guard rc == SQLITE_OK else { return }
        sqlite3_busy_timeout(handle, 200)
        var rows: [[String: Any]] = []
        var excluded = Set<String>()
        func scan(_ sql: String, _ visit: (OpaquePointer) -> Void) -> Bool {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
            defer { sqlite3_finalize(statement) }
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW { visit(statement); code = sqlite3_step(statement) }
            return code == SQLITE_DONE
        }
        let query = """
        SELECT conversation_id, title, preview, last_modified_time, workspace_uris, status, project_id, not_fully_idle
        FROM conversation_summaries WHERE nesting_depth = 0 ORDER BY last_modified_time DESC LIMIT 100
        """
        guard scan(query, { statement in
            func col(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
            let raw = col(4)
            let uris = (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? [raw]
            let paths = uris.compactMap { value -> String? in
                if value.hasPrefix("/") { return value }
                guard let url = URL(string: value), url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { return nil }
                return url.path
            }
            rows.append(["id": col(0), "title": col(1), "summary": col(2), "update_time": col(3).replacingOccurrences(of: " ", with: "T"),
                         "workspace_path": paths.first ?? "", "workspace_paths": paths, "project_id": col(6),
                         "run_state": col(5) == "CASCADE_RUN_STATUS_RUNNING" || sqlite3_column_int(statement, 7) != 0 ? "RUN_STATE_RUNNING" : "RUN_STATE_IDLE"])
        }), scan("SELECT conversation_id FROM conversation_summaries WHERE nesting_depth != 0 OR project_id IN ('outside-of-project','default-cli-project')", { statement in
            if let id = sqlite3_column_text(statement, 0) { excluded.insert(String(cString: id)) }
        }) else { return }
        cached = (stamp, wal, rows, excluded)
    }

    private static let fields = try! NSRegularExpression(pattern: #"(?m)#[^\n]*|//[^\n]*|"(?:\\.|[^"\\])*"|\b(archived|pinned|title)\s*:\s*(true\b|false\b|"(?:\\.|[^"\\])*")"#)
    private func readAnnotations(_ files: [URL: FileStamp]) -> [String: Annotation] {
        metadata = metadata.filter { files[$0.key] != nil }
        var result: [String: Annotation] = [:]
        for (file, stamp) in files {
            if metadata[file]?.0 != stamp {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let ns = text as NSString
                var note = Annotation()
                for match in Self.fields.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    guard match.range(at: 1).location != NSNotFound else { continue }
                    let value = ns.substring(with: match.range(at: 2))
                    switch ns.substring(with: match.range(at: 1)) {
                    case "archived": note.archived = value == "true"
                    case "pinned": note.pinned = value == "true"
                    default: note.title = (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? note.title
                    }
                }
                metadata[file] = (stamp, note)
            }
            result[file.deletingPathExtension().lastPathComponent] = metadata[file]?.1
        }
        return result
    }
}
