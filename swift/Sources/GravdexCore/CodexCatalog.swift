// Gravdex — Read-only Codex Local Catalog (state_*.sqlite & .codex-global-state.sqlite/.json)

import Darwin
import Foundation
import SQLite3

final class CodexCatalog {
    struct Project: Equatable {
        let id: String
        let name: String
        let position: Int
        let roots: [String]
    }

    struct StateThread: Equatable {
        let id: String
        let cwd: String
        let projectId: String?
        let archived: Bool
        let attachedToParent: Bool
        let updatedAt: Double
    }

    struct ResolvedThread: Equatable {
        let cwd: String
        let normCwd: String
        let projectName: String
        let updatedAt: Double
        let cwdChangedFromRPC: Bool
    }

    enum ThreadProjectMatch: Equatable {
        case assignedMatch
        case assignedMismatch
        case unassigned
    }

    struct Snapshot {
        let revision: UInt64
        let stateThreads: [String: StateThread]
        let stateProjects: [String: Project]
        let localProjects: [String: Project]
        let legacyToAppServerId: [String: String]
        let globalAssignments: [String: String]
        let projectlessThreadIds: Set<String>
        let primaryRootOwner: [String: String]
        let primaryRootProjectName: [String: String]
        let secondaryRootProjectName: [String: String]
    }

    let codexHome: URL
    let projectlessScratchRoot: String
    private let codexHomePath: String
    private let globalSQLiteURL: URL
    private let globalSQLitePath: String
    private let globalSQLiteWalPath: String
    private let globalJSONURL: URL
    private let globalJSONPath: String
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var stateDirCache: (dirStamp: FileStamp?, url: URL, path: String, walPath: String)?
    private var stateCache: (url: URL, db: FileStamp?, wal: FileStamp?, projects: [String: Project], threads: [String: StateThread])?
    private var globalCache: (
        sqlite: FileStamp?, sqliteWal: FileStamp?, json: FileStamp?,
        localProjects: [String: Project], legacyMap: [String: String],
        assignments: [String: String], projectless: Set<String>
    )?
    private var rootMapsCache: (
        stateProjects: [String: Project],
        localProjects: [String: Project],
        legacyMap: [String: String],
        primaryOwner: [String: String],
        primaryNames: [String: String],
        secondaryNames: [String: String]
    )?
    private var assembled: Snapshot?

    init(
        codexHome: URL,
        projectlessScratchDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Codex", isDirectory: true)
    ) {
        self.codexHome = codexHome
        self.codexHomePath = codexHome.path
        self.globalSQLiteURL = codexHome.appendingPathComponent(".codex-global-state.sqlite")
        self.globalSQLitePath = globalSQLiteURL.path
        self.globalSQLiteWalPath = globalSQLitePath + "-wal"
        self.globalJSONURL = codexHome.appendingPathComponent(".codex-global-state.json")
        self.globalJSONPath = globalJSONURL.path
        self.projectlessScratchRoot = GravdexFmt.normPath(projectlessScratchDir.path)
    }

    private func cachedStateDatabaseTarget() -> (url: URL, path: String, walPath: String) {
        let dirStamp = FileStamp(path: codexHomePath)
        if let hit = stateDirCache, hit.dirStamp == dirStamp {
            return (hit.url, hit.path, hit.walPath)
        }
        let url = Self.resolveStateDatabaseURL(in: codexHome, dirPath: codexHomePath)
        let path = url.path
        let walPath = path + "-wal"
        stateDirCache = (dirStamp, url, path, walPath)
        return (url, path, walPath)
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let stateTarget = cachedStateDatabaseTarget()
            let stateURL = stateTarget.url
            let stateStamp = FileStamp(path: stateTarget.path)
            let stateWalStamp = FileStamp(path: stateTarget.walPath)
            let sameState = stateCache?.url == stateURL
                && stateCache?.db == stateStamp
                && stateCache?.wal == stateWalStamp

            let globalSQLiteStamp = FileStamp(path: globalSQLitePath)
            let globalSQLiteWalStamp = FileStamp(path: globalSQLiteWalPath)
            let globalJSONStamp = FileStamp(path: globalJSONPath)
            let sameGlobal = globalCache?.sqlite == globalSQLiteStamp
                && globalCache?.sqliteWal == globalSQLiteWalStamp
                && globalCache?.json == globalJSONStamp

            if let assembled, sameState && sameGlobal {
                return assembled
            }

            var stateUpdated = false
            if !sameState {
                if stateStamp != nil {
                    let hint = stateCache?.threads.count ?? 64
                    if let parsed = Self.readStateDatabase(atPath: stateTarget.path, threadCapacityHint: hint) {
                        stateCache = (stateURL, stateStamp, stateWalStamp, parsed.projects, parsed.threads)
                        stateUpdated = true
                    }
                } else {
                    stateCache = (stateURL, nil, nil, [:], [:])
                    stateUpdated = true
                }
            }

            var globalUpdated = false
            if !sameGlobal {
                if globalSQLiteStamp == nil && globalJSONStamp == nil {
                    globalCache = (nil, nil, nil, [:], [:], [:], [])
                    globalUpdated = true
                } else if let parsed = Self.readGlobalState(
                    codexHomePath: codexHomePath,
                    sqlitePath: globalSQLitePath,
                    sqliteExists: globalSQLiteStamp != nil,
                    jsonPath: globalJSONPath,
                    jsonExists: globalJSONStamp != nil
                ) {
                    globalCache = (
                        globalSQLiteStamp, globalSQLiteWalStamp, globalJSONStamp,
                        parsed.localProjects, parsed.legacyMap, parsed.assignments, parsed.projectless
                    )
                    globalUpdated = true
                }
            }

            // Do not bump revision or rebuild assembled snapshot if all reads failed transiently.
            if let assembled, !stateUpdated && !globalUpdated {
                return assembled
            }

            let stateProjects = stateCache?.projects ?? [:]
            let stateThreads = stateCache?.threads ?? [:]
            let localProjects = globalCache?.localProjects ?? [:]
            let legacyMap = globalCache?.legacyMap ?? [:]
            let assignments = globalCache?.assignments ?? [:]
            let projectless = globalCache?.projectless ?? []

            let primaryOwner: [String: String]
            let primaryRoots: [String: String]
            let secondaryRoots: [String: String]
            if let cachedMaps = rootMapsCache,
               cachedMaps.stateProjects == stateProjects,
               cachedMaps.localProjects == localProjects,
               cachedMaps.legacyMap == legacyMap {
                primaryOwner = cachedMaps.primaryOwner
                primaryRoots = cachedMaps.primaryNames
                secondaryRoots = cachedMaps.secondaryNames
            } else {
                var ownerMap: [String: String] = [:]
                var primMap: [String: String] = [:]
                var secMap: [String: String] = [:]
                var orderedProjects = stateProjects.values.sorted {
                    $0.position != $1.position ? $0.position < $1.position : $0.id < $1.id
                }
                let mappedStateIds = Set(stateProjects.keys)
                for legacyId in localProjects.keys.sorted() {
                    if let mapped = legacyMap[legacyId], mappedStateIds.contains(mapped) { continue }
                    if let lp = localProjects[legacyId] { orderedProjects.append(lp) }
                }
                for project in orderedProjects {
                    let trimmedName = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    for (index, root) in project.roots.enumerated() {
                        let norm = GravdexFmt.normPath(root)
                        guard !norm.isEmpty else { continue }
                        if index == 0 {
                            if ownerMap[norm] == nil { ownerMap[norm] = project.id }
                            if !trimmedName.isEmpty && primMap[norm] == nil { primMap[norm] = trimmedName }
                        } else if !trimmedName.isEmpty && secMap[norm] == nil {
                            secMap[norm] = trimmedName
                        }
                    }
                }
                rootMapsCache = (stateProjects, localProjects, legacyMap, ownerMap, primMap, secMap)
                primaryOwner = ownerMap
                primaryRoots = primMap
                secondaryRoots = secMap
            }

            revision &+= 1
            let snap = Snapshot(
                revision: revision,
                stateThreads: stateThreads,
                stateProjects: stateProjects,
                localProjects: localProjects,
                legacyToAppServerId: legacyMap,
                globalAssignments: assignments,
                projectlessThreadIds: projectless,
                primaryRootOwner: primaryOwner,
                primaryRootProjectName: primaryRoots,
                secondaryRootProjectName: secondaryRoots
            )
            assembled = snap
            return snap
        }
    }

    func projectName(forCwd cwd: String, fallbackAgyProjects: [String: String] = [:], snapshot snap: Snapshot? = nil) -> String {
        let snap = snap ?? snapshot()
        let norm = GravdexFmt.normPath(cwd)
        return snap.primaryRootProjectName[norm]?.nonempty
            ?? snap.secondaryRootProjectName[norm]?.nonempty
            ?? fallbackAgyProjects[norm]?.nonempty
            ?? GravdexFmt.projectName(cwd)
    }

    func resolveThread(
        id: String,
        rpcCwd: String,
        rpcProjectId: String?,
        rpcProjectName: String?,
        rpcUpdatedAt: Double,
        agyProjectsByNormPath: [String: String],
        snapshot snap: Snapshot? = nil
    ) -> ResolvedThread? {
        let snap = snap ?? snapshot()
        let stateThread = snap.stateThreads[id]
        if stateThread?.archived == true || stateThread?.attachedToParent == true {
            return nil
        }

        let effectiveUpdatedAt = max(rpcUpdatedAt, stateThread?.updatedAt ?? 0)
        let assignedProject = resolveAssignedProject(
            threadId: id,
            rpcProjectId: rpcProjectId,
            stateProjectId: stateThread?.projectId,
            snapshot: snap
        )

        let candidateCwd = stateThread?.cwd.nonempty ?? rpcCwd
        @inline(__always) func cwdChanged(chosenCwd: String, chosenNorm: String) -> Bool {
            if chosenCwd == rpcCwd { return false }
            return chosenNorm != GravdexFmt.normPath(rpcCwd)
        }

        if let project = assignedProject {
            let allowed = allowedRoots(for: project, snapshot: snap)
            guard let primary = allowed.first else {
                // Assigned project's roots no longer exist on disk; fall back to candidateCwd only if valid and not scratch.
                guard !isProjectlessScratchPath(candidateCwd),
                      let norm = GravdexFmt.normalizedProjectDirectory(candidateCwd) else {
                    return nil
                }
                let name = project.name.nonempty
                    ?? rpcProjectName?.nonempty
                    ?? agyProjectsByNormPath[norm]?.nonempty
                    ?? GravdexFmt.projectName(candidateCwd)
                return ResolvedThread(
                    cwd: candidateCwd,
                    normCwd: norm,
                    projectName: name,
                    updatedAt: effectiveUpdatedAt,
                    cwdChangedFromRPC: cwdChanged(chosenCwd: candidateCwd, chosenNorm: norm)
                )
            }

            let chosenCwd: String
            let chosenNorm: String
            if let candidateNorm = GravdexFmt.normalizedProjectDirectory(candidateCwd),
               allowed.contains(where: { $0.norm == candidateNorm }) {
                chosenCwd = candidateCwd
                chosenNorm = candidateNorm
            } else {
                chosenCwd = primary.raw
                chosenNorm = primary.norm
            }

            let name = project.name.nonempty
                ?? rpcProjectName?.nonempty
                ?? agyProjectsByNormPath[chosenNorm]?.nonempty
                ?? GravdexFmt.projectName(chosenCwd)
            return ResolvedThread(
                cwd: chosenCwd,
                normCwd: chosenNorm,
                projectName: name,
                updatedAt: effectiveUpdatedAt,
                cwdChangedFromRPC: cwdChanged(chosenCwd: chosenCwd, chosenNorm: chosenNorm)
            )
        }

        // No explicit project assignment: exclude projectless threads and Codex Desktop scratch folders.
        if snap.projectlessThreadIds.contains(id) || isProjectlessScratchPath(candidateCwd) {
            return nil
        }

        guard let norm = GravdexFmt.normalizedProjectDirectory(candidateCwd) else {
            return nil
        }
        let name = rpcProjectName?.nonempty
            ?? snap.primaryRootProjectName[norm]?.nonempty
            ?? snap.secondaryRootProjectName[norm]?.nonempty
            ?? agyProjectsByNormPath[norm]?.nonempty
            ?? GravdexFmt.projectName(candidateCwd)
        return ResolvedThread(
            cwd: candidateCwd,
            normCwd: norm,
            projectName: name,
            updatedAt: effectiveUpdatedAt,
            cwdChangedFromRPC: cwdChanged(chosenCwd: candidateCwd, chosenNorm: norm)
        )
    }

    func matchThreadProject(threadId: String, targetNormCwd: String) -> (match: ThreadProjectMatch, stateCwdNorm: String?) {
        let snap = snapshot()
        let stateThread = snap.stateThreads[threadId]
        let stateCwdNorm = stateThread?.cwd.nonempty.map(GravdexFmt.normPath)
        guard let project = resolveAssignedProject(
            threadId: threadId,
            rpcProjectId: nil,
            stateProjectId: stateThread?.projectId,
            snapshot: snap
        ) else {
            return (.unassigned, stateCwdNorm)
        }
        let allowed = allowedRoots(for: project, snapshot: snap)
        guard !allowed.isEmpty else {
            return (.unassigned, stateCwdNorm)
        }
        if allowed.contains(where: { $0.norm == targetNormCwd }) {
            return (.assignedMatch, stateCwdNorm)
        }
        return (.assignedMismatch, stateCwdNorm)
    }

    /// Resolves a canonical `state_*.sqlite` project ID for `thread/start` and `thread/metadata/update`
    /// so newly created or rotated threads appear under the right project folder in Codex Desktop.
    func canonicalAppServerProjectId(
        threadId: String? = nil,
        previousThreadIds: [String] = [],
        cwd: String,
        snapshot snap: Snapshot? = nil
    ) -> String? {
        let snap = snap ?? snapshot()
        guard !snap.stateProjects.isEmpty else { return nil }
        let normCwd = GravdexFmt.normPath(cwd)

        func canonical(_ raw: String?) -> String? {
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
            if snap.stateProjects[id] != nil { return id }
            if let mapped = snap.legacyToAppServerId[id], snap.stateProjects[mapped] != nil { return mapped }
            return nil
        }

        func matchesWorkspace(_ projectId: String) -> Bool {
            guard !normCwd.isEmpty, let project = snap.stateProjects[projectId] else { return true }
            let allowed = allowedRoots(for: project, snapshot: snap)
            return allowed.isEmpty || allowed.contains(where: { $0.norm == normCwd })
        }

        // 1. Prefer the thread's (or its newest predecessor's) existing canonical project assignment.
        var candidateThreads: [String] = []
        if let tid = threadId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
            candidateThreads.append(tid)
        }
        for prev in previousThreadIds.reversed() {
            let trimmed = prev.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !candidateThreads.contains(trimmed) {
                candidateThreads.append(trimmed)
            }
        }
        for tid in candidateThreads {
            if let pid = canonical(snap.stateThreads[tid]?.projectId), matchesWorkspace(pid) {
                return pid
            }
            if let pid = canonical(snap.globalAssignments[tid]), matchesWorkspace(pid) {
                return pid
            }
        }

        // 2. Fall back to the canonical project owning this workspace directory.
        guard !normCwd.isEmpty else { return nil }
        if let pid = canonical(snap.primaryRootOwner[normCwd]) {
            return pid
        }
        let orderedProjects = snap.stateProjects.values.sorted {
            $0.position != $1.position ? $0.position < $1.position : $0.id < $1.id
        }
        for project in orderedProjects {
            if project.roots.contains(where: { GravdexFmt.normPath($0) == normCwd }) {
                return project.id
            }
        }
        return nil
    }

    private func allowedRoots(for project: Project, snapshot snap: Snapshot) -> [(raw: String, norm: String)] {
        var valid: [(raw: String, norm: String)] = []
        var seen = Set<String>()
        for (index, root) in project.roots.enumerated() {
            guard let norm = GravdexFmt.normalizedProjectDirectory(root), seen.insert(norm).inserted else { continue }
            let owner = snap.primaryRootOwner[norm]
            if index == 0 || owner == nil || owner == project.id {
                // Allow a secondary root only when no other project claims it as its primary root.
                valid.append((root, norm))
            }
        }
        return valid
    }

    private func resolveAssignedProject(
        threadId: String,
        rpcProjectId: String?,
        stateProjectId: String?,
        snapshot snap: Snapshot
    ) -> Project? {
        for rawId in [rpcProjectId, stateProjectId, snap.globalAssignments[threadId]] {
            guard let pid = rawId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty else { continue }
            if let p = snap.stateProjects[pid] { return p }
            if let mapped = snap.legacyToAppServerId[pid], let p = snap.stateProjects[mapped] { return p }
            if let p = snap.localProjects[pid] { return p }
        }
        return nil
    }

    private func isProjectlessScratchPath(_ path: String) -> Bool {
        guard !projectlessScratchRoot.isEmpty else { return false }
        let norm = GravdexFmt.normPath(path)
        guard !norm.isEmpty else { return false }
        return norm == projectlessScratchRoot || norm.hasPrefix(projectlessScratchRoot + "/")
    }

    // MARK: - SQLite & Legacy JSON Readers

    private static func resolveStateDatabaseURL(in codexHome: URL, dirPath: String) -> URL {
        let fallback = codexHome.appendingPathComponent("state_5.sqlite")
        guard let dir = opendir(dirPath) else { return fallback }
        defer { closedir(dir) }
        var best: (version: Int, name: String)?
        while let entry = readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            // Shortest valid name: "state_0.sqlite" (14 bytes).
            guard nameLen >= 14 else { continue }
            let parsed: (Int, String)? = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
                // Prefix "state_" (6 bytes)
                guard raw[0] == 115 && raw[1] == 116 && raw[2] == 97 && raw[3] == 116 && raw[4] == 101 && raw[5] == 95 else { return nil }
                // Suffix ".sqlite" (7 bytes)
                let s = nameLen - 7
                guard raw[s] == 46 && raw[s + 1] == 115 && raw[s + 2] == 113 && raw[s + 3] == 108
                    && raw[s + 4] == 105 && raw[s + 5] == 116 && raw[s + 6] == 101 else { return nil }
                var ver = 0
                for i in 6..<s {
                    let b = raw[i]
                    guard b >= 48 && b <= 57 else { return nil }
                    let (mul, ov1) = ver.multipliedReportingOverflow(by: 10)
                    let (add, ov2) = mul.addingReportingOverflow(Int(b - 48))
                    guard !ov1 && !ov2 else { return nil }
                    ver = add
                }
                let name = String(decoding: UnsafeBufferPointer(start: raw, count: nameLen), as: UTF8.self)
                return (ver, name)
            }
            guard let (ver, name) = parsed else { continue }
            if best == nil || ver > best!.version {
                let fullPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                var st = stat()
                guard stat(fullPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
                best = (ver, name)
            }
        }
        return best.map { codexHome.appendingPathComponent($0.name) } ?? fallback
    }

    private static func openReadOnly(path: String) -> OpaquePointer? {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(handle, 200)
        return handle
    }

    private static func scan(_ db: OpaquePointer, _ sql: String, _ visit: (OpaquePointer) -> Void) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            visit(stmt)
            rc = sqlite3_step(stmt)
        }
        return rc == SQLITE_DONE
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 32 || (b >= 9 && b <= 13)
    }

    /// Reads a SQLite text column and trims whitespace in-place on raw UTF-8 bytes
    /// before constructing a Swift String (falling back to Unicode trim only for non-ASCII edges).
    @inline(__always)
    private static func trimmedColumnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return "" }
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        var len = Int(sqlite3_column_bytes(stmt, index))
        if len <= 0 { return "" }
        var start = 0
        while start < len && isASCIIWhitespace(ptr[start]) { start += 1 }
        while len > start && isASCIIWhitespace(ptr[len - 1]) { len -= 1 }
        let count = len - start
        if count <= 0 { return "" }
        let s = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: start), count: count), as: UTF8.self)
        if ptr[start] >= 0x80 || ptr[len - 1] >= 0x80 {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    @inline(__always)
    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return "" }
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        let len = Int(sqlite3_column_bytes(stmt, index))
        if len <= 0 { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    /// Checks whether a SQLite text column contains any non-whitespace character without allocating a String.
    @inline(__always)
    private static func columnHasNonWhitespace(_ stmt: OpaquePointer, _ index: Int32) -> Bool {
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return false }
        guard let ptr = sqlite3_column_text(stmt, index) else { return false }
        let len = Int(sqlite3_column_bytes(stmt, index))
        if len <= 0 { return false }
        var i = 0
        while i < len {
            let b = ptr[i]
            if b >= 0x80 {
                return !String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !isASCIIWhitespace(b) { return true }
            i += 1
        }
        return false
    }

    private static func existingTables(in db: OpaquePointer) -> Set<String>? {
        var tables = Set<String>()
        guard scan(db, "SELECT name FROM sqlite_master WHERE type='table'", { stmt in
            tables.insert(columnText(stmt, 0))
        }) else {
            return nil
        }
        return tables
    }

    private static func readStateDatabase(atPath path: String, threadCapacityHint: Int) -> (projects: [String: Project], threads: [String: StateThread])? {
        guard let db = openReadOnly(path: path) else { return nil }
        defer { sqlite3_close(db) }
        // Hold one read transaction across all table scans for MVCC WAL snapshot consistency.
        let inTx = sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK
        defer { if inTx { _ = sqlite3_exec(db, "END", nil, nil, nil) } }

        guard let tables = existingTables(in: db) else { return nil }

        var projectMeta: [String: (name: String, position: Int)] = [:]
        if tables.contains("projects") {
            var projectColumns = Set<String>()
            guard scan(db, "PRAGMA table_info('projects')", { projectColumns.insert(columnText($0, 1)) }) else { return nil }
            if projectColumns.contains("id") && projectColumns.contains("name") {
                let posExpr = projectColumns.contains("position") ? "position" : "0"
                guard scan(db, "SELECT id, name, \(posExpr) FROM projects", { stmt in
                    let id = trimmedColumnText(stmt, 0)
                    guard !id.isEmpty else { return }
                    let name = trimmedColumnText(stmt, 1)
                    let pos = Int(sqlite3_column_int(stmt, 2))
                    projectMeta[id] = (name, pos)
                }) else { return nil }
            }
        }

        var rootsByProject: [String: [String]] = [:]
        if tables.contains("project_roots") {
            var rootColumns = Set<String>()
            guard scan(db, "PRAGMA table_info('project_roots')", { rootColumns.insert(columnText($0, 1)) }) else { return nil }
            if rootColumns.contains("project_id") && rootColumns.contains("path") {
                let orderClause = rootColumns.contains("position") ? "ORDER BY project_id, position ASC" : "ORDER BY project_id"
                guard scan(db, "SELECT project_id, path FROM project_roots \(orderClause)", { stmt in
                    let pid = trimmedColumnText(stmt, 0)
                    let rootPath = trimmedColumnText(stmt, 1)
                    guard !pid.isEmpty, !rootPath.isEmpty else { return }
                    rootsByProject[pid, default: []].append(rootPath)
                }) else { return nil }
            }
        }

        var projects: [String: Project] = [:]
        projects.reserveCapacity(projectMeta.count + rootsByProject.count)
        for (id, meta) in projectMeta {
            projects[id] = Project(id: id, name: meta.name, position: meta.position, roots: rootsByProject[id] ?? [])
        }
        for (pid, roots) in rootsByProject where projects[pid] == nil {
            let fallbackName = roots.first.map { GravdexFmt.projectName($0) } ?? ""
            projects[pid] = Project(id: pid, name: fallbackName, position: Int.max, roots: roots)
        }

        var threads: [String: StateThread] = [:]
        if tables.contains("threads") {
            var columns = Set<String>()
            guard scan(db, "PRAGMA table_info('threads')", { columns.insert(columnText($0, 1)) }) else { return nil }
            if columns.contains("id") && columns.contains("cwd") {
                threads.reserveCapacity(max(64, threadCapacityHint))
                let pidExpr = columns.contains("project_id") ? "project_id" : "NULL"
                let archivedExpr = columns.contains("archived") ? "archived" : "0"
                let parentExpr = columns.contains("attached_thread_parent_id") ? "attached_thread_parent_id" : "NULL"
                let updatedExpr = columns.contains("updated_at") ? "updated_at" : "0"
                let query = "SELECT id, cwd, \(pidExpr), \(archivedExpr), \(parentExpr), \(updatedExpr) FROM threads"
                guard scan(db, query, { stmt in
                    let id = trimmedColumnText(stmt, 0)
                    guard !id.isEmpty else { return }
                    let cwd = trimmedColumnText(stmt, 1)
                    let pid = trimmedColumnText(stmt, 2)
                    let archived = sqlite3_column_int(stmt, 3) != 0
                    let attached = columnHasNonWhitespace(stmt, 4)
                    let updated = sqlite3_column_double(stmt, 5)
                    threads[id] = StateThread(
                        id: id,
                        cwd: cwd,
                        projectId: pid.isEmpty ? nil : pid,
                        archived: archived,
                        attachedToParent: attached,
                        updatedAt: updated
                    )
                }) else { return nil }
            }
        }

        return (projects, threads)
    }

    private static func readGlobalState(
        codexHomePath: String,
        sqlitePath: String,
        sqliteExists: Bool,
        jsonPath: String,
        jsonExists: Bool
    ) -> (localProjects: [String: Project], legacyMap: [String: String], assignments: [String: String], projectless: Set<String>)? {
        var rawValues: [String: Any] = [:]
        var sqliteHasSettings = false

        if sqliteExists {
            guard let db = openReadOnly(path: sqlitePath) else { return nil }
            defer { sqlite3_close(db) }
            let inTx = sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK
            defer { if inTx { _ = sqlite3_exec(db, "END", nil, nil, nil) } }
            guard let tables = existingTables(in: db) else { return nil }
            if tables.contains("settings") {
                let query = """
                SELECT key, value FROM settings
                WHERE scope = 'global'
                  AND key IN ('local-projects', 'thread-project-assignments', 'projectless-thread-ids', 'app-server-project-id-by-legacy-project-id-by-host')
                """
                guard scan(db, query, { stmt in
                    let key = columnText(stmt, 0)
                    guard let ptr = sqlite3_column_text(stmt, 1) else { return }
                    let len = Int(sqlite3_column_bytes(stmt, 1))
                    guard len > 0 else { return }
                    let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none)
                    if let obj = try? JSONSerialization.jsonObject(with: data) {
                        rawValues[key] = obj
                    }
                }) else {
                    return nil
                }
                sqliteHasSettings = true
            }
        }

        // Fall back to legacy JSON only when SQLite global state does not exist or lacks a settings table.
        if !sqliteHasSettings && jsonExists {
            guard let loaded = try? GravdexPaths.readFileWithStamp(path: jsonPath),
                  let root = try? JSONSerialization.jsonObject(with: loaded.data) as? [String: Any] else {
                // Return nil on transient read or partial-write JSON failure so we do not cache empty state.
                return nil
            }
            for key in ["local-projects", "thread-project-assignments", "projectless-thread-ids", "app-server-project-id-by-legacy-project-id-by-host"] {
                if rawValues[key] == nil, let v = root[key] { rawValues[key] = v }
            }
        }

        var localProjects: [String: Project] = [:]
        if let dict = rawValues["local-projects"] as? [String: Any] {
            for (key, value) in dict {
                guard let obj = value as? [String: Any] else { continue }
                let id = ((obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? key
                let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let roots = ((obj["rootPaths"] as? [Any]) ?? [])
                    .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                localProjects[id] = Project(id: id, name: name, position: Int.max, roots: roots)
            }
        }

        var legacyMap: [String: String] = [:]
        if let byHost = rawValues["app-server-project-id-by-legacy-project-id-by-host"] as? [String: Any] {
            let exactHostKeys = Set([
                "local:" + codexHomePath,
                "local:" + GravdexFmt.normPath(codexHomePath),
            ])
            let matchingHosts = byHost.keys.filter { exactHostKeys.contains($0) }.sorted()
            let fallbackLocalHosts = byHost.keys.filter { $0.hasPrefix("local:") && !exactHostKeys.contains($0) }.sorted()
            for hostKey in matchingHosts + fallbackLocalHosts {
                guard let hostMap = byHost[hostKey] as? [String: Any] else { continue }
                for (legacyId, rawAppId) in hostMap {
                    guard let appId = rawAppId as? String, !legacyId.isEmpty, !appId.isEmpty else { continue }
                    if legacyMap[legacyId] == nil { legacyMap[legacyId] = appId }
                }
            }
        }

        var assignments: [String: String] = [:]
        if let dict = rawValues["thread-project-assignments"] as? [String: Any] {
            for (tid, value) in dict where !tid.isEmpty {
                if let obj = value as? [String: Any] {
                    if let kind = (obj["projectKind"] as? String)?.lowercased(), !kind.isEmpty, kind != "local" {
                        continue
                    }
                    if let pid = (obj["projectId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
                        assignments[tid] = pid
                    }
                } else if let pid = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
                    assignments[tid] = pid
                }
            }
        }

        var projectless = Set<String>()
        if let list = rawValues["projectless-thread-ids"] as? [Any] {
            for item in list {
                if let tid = item as? String {
                    let clean = tid.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { projectless.insert(clean) }
                }
            }
        }

        return (localProjects, legacyMap, assignments, projectless)
    }
}
