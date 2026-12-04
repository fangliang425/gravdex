// Gravdex — Read-only Codex Local Catalog (state_*.sqlite & .codex-global-state.sqlite/.json)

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
        let primaryRootProjectName: [String: String]
        let secondaryRootProjectName: [String: String]
    }

    let codexHome: URL
    let projectlessScratchRoot: String
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var stateCache: (url: URL, db: FileStamp?, wal: FileStamp?, projects: [String: Project], threads: [String: StateThread])?
    private var globalCache: (
        sqlite: FileStamp?, sqliteWal: FileStamp?, json: FileStamp?,
        localProjects: [String: Project], legacyMap: [String: String],
        assignments: [String: String], projectless: Set<String>
    )?
    private var assembled: Snapshot?

    init(
        codexHome: URL,
        projectlessScratchDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Codex", isDirectory: true)
    ) {
        self.codexHome = codexHome
        self.projectlessScratchRoot = GravdexFmt.normPath(projectlessScratchDir.path)
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let stateURL = Self.resolveStateDatabaseURL(in: codexHome)
            let stateStamp = FileStamp(stateURL)
            let stateWalStamp = FileStamp(path: stateURL.path + "-wal")
            let sameState = stateCache?.url == stateURL
                && stateCache?.db == stateStamp
                && stateCache?.wal == stateWalStamp

            let globalSQLiteURL = codexHome.appendingPathComponent(".codex-global-state.sqlite")
            let globalJSONURL = codexHome.appendingPathComponent(".codex-global-state.json")
            let globalSQLiteStamp = FileStamp(globalSQLiteURL)
            let globalSQLiteWalStamp = FileStamp(path: globalSQLiteURL.path + "-wal")
            let globalJSONStamp = FileStamp(globalJSONURL)
            let sameGlobal = globalCache?.sqlite == globalSQLiteStamp
                && globalCache?.sqliteWal == globalSQLiteWalStamp
                && globalCache?.json == globalJSONStamp

            if let assembled, sameState && sameGlobal {
                return assembled
            }

            if !sameState {
                if stateStamp != nil {
                    if let parsed = Self.readStateDatabase(at: stateURL) {
                        stateCache = (stateURL, stateStamp, stateWalStamp, parsed.projects, parsed.threads)
                    }
                } else {
                    stateCache = (stateURL, nil, nil, [:], [:])
                }
            }

            if !sameGlobal {
                if globalSQLiteStamp == nil && globalJSONStamp == nil {
                    globalCache = (nil, nil, nil, [:], [:], [:], [])
                } else if let parsed = Self.readGlobalState(
                    codexHome: codexHome,
                    sqliteURL: globalSQLiteURL,
                    sqliteExists: globalSQLiteStamp != nil,
                    jsonURL: globalJSONURL,
                    jsonExists: globalJSONStamp != nil
                ) {
                    globalCache = (
                        globalSQLiteStamp, globalSQLiteWalStamp, globalJSONStamp,
                        parsed.localProjects, parsed.legacyMap, parsed.assignments, parsed.projectless
                    )
                }
            }

            let stateProjects = stateCache?.projects ?? [:]
            let stateThreads = stateCache?.threads ?? [:]
            let localProjects = globalCache?.localProjects ?? [:]
            let legacyMap = globalCache?.legacyMap ?? [:]
            let assignments = globalCache?.assignments ?? [:]
            let projectless = globalCache?.projectless ?? []

            var primaryRoots: [String: String] = [:]
            var secondaryRoots: [String: String] = [:]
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
                guard !trimmedName.isEmpty else { continue }
                for (index, root) in project.roots.enumerated() {
                    let norm = GravdexFmt.normPath(root)
                    guard !norm.isEmpty else { continue }
                    if index == 0 {
                        if primaryRoots[norm] == nil { primaryRoots[norm] = trimmedName }
                    } else if secondaryRoots[norm] == nil {
                        secondaryRoots[norm] = trimmedName
                    }
                }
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
        let normRpcCwd = GravdexFmt.normPath(rpcCwd)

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
                    cwdChangedFromRPC: norm != normRpcCwd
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
                cwdChangedFromRPC: chosenNorm != normRpcCwd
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
            cwdChangedFromRPC: norm != normRpcCwd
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

    private func allowedRoots(for project: Project, snapshot snap: Snapshot) -> [(raw: String, norm: String)] {
        var valid: [(raw: String, norm: String)] = []
        var seen = Set<String>()
        for (index, root) in project.roots.enumerated() {
            guard let norm = GravdexFmt.normalizedProjectDirectory(root), seen.insert(norm).inserted else { continue }
            if index == 0 || snap.primaryRootProjectName[norm] == nil {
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

    private static func resolveStateDatabaseURL(in codexHome: URL) -> URL {
        let fallback = codexHome.appendingPathComponent("state_5.sqlite")
        guard let entries = try? FileManager.default.contentsOfDirectory(at: codexHome, includingPropertiesForKeys: nil) else {
            return fallback
        }
        var best: (version: Int, url: URL)?
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { continue }
            let middle = name.dropFirst("state_".count).dropLast(".sqlite".count)
            guard let ver = Int(middle) else { continue }
            if best == nil || ver > best!.version {
                best = (ver, entry)
            }
        }
        return best?.url ?? fallback
    }

    private static func openReadOnly(_ url: URL) -> OpaquePointer? {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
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

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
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

    private static func readStateDatabase(at url: URL) -> (projects: [String: Project], threads: [String: StateThread])? {
        guard let db = openReadOnly(url) else { return nil }
        defer { sqlite3_close(db) }
        guard let tables = existingTables(in: db) else { return nil }

        var projectMeta: [String: (name: String, position: Int)] = [:]
        if tables.contains("projects") {
            var projectColumns = Set<String>()
            guard scan(db, "PRAGMA table_info('projects')", { projectColumns.insert(columnText($0, 1)) }) else { return nil }
            let posExpr = projectColumns.contains("position") ? "position" : "0"
            guard scan(db, "SELECT id, name, \(posExpr) FROM projects", { stmt in
                let id = columnText(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return }
                let name = columnText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                let pos = Int(sqlite3_column_int(stmt, 2))
                projectMeta[id] = (name, pos)
            }) else { return nil }
        }

        var rootsByProject: [String: [String]] = [:]
        if tables.contains("project_roots") {
            var rootColumns = Set<String>()
            guard scan(db, "PRAGMA table_info('project_roots')", { rootColumns.insert(columnText($0, 1)) }) else { return nil }
            let orderClause = rootColumns.contains("position") ? "ORDER BY project_id, position ASC" : "ORDER BY project_id"
            guard scan(db, "SELECT project_id, path FROM project_roots \(orderClause)", { stmt in
                let pid = columnText(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
                let path = columnText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pid.isEmpty, !path.isEmpty else { return }
                rootsByProject[pid, default: []].append(path)
            }) else { return nil }
        }

        var projects: [String: Project] = [:]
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
                let pidExpr = columns.contains("project_id") ? "project_id" : "NULL"
                let archivedExpr = columns.contains("archived") ? "archived" : "0"
                let parentExpr = columns.contains("attached_thread_parent_id") ? "attached_thread_parent_id" : "NULL"
                let updatedExpr = columns.contains("updated_at") ? "updated_at" : "0"
                let query = "SELECT id, cwd, \(pidExpr), \(archivedExpr), \(parentExpr), \(updatedExpr) FROM threads"
                guard scan(db, query, { stmt in
                    let id = columnText(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !id.isEmpty else { return }
                    let cwd = columnText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                    let pid = columnText(stmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
                    let archived = sqlite3_column_int(stmt, 3) != 0
                    let parent = columnText(stmt, 4).trimmingCharacters(in: .whitespacesAndNewlines)
                    let updated = sqlite3_column_double(stmt, 5)
                    threads[id] = StateThread(
                        id: id,
                        cwd: cwd,
                        projectId: pid.isEmpty ? nil : pid,
                        archived: archived,
                        attachedToParent: !parent.isEmpty,
                        updatedAt: updated
                    )
                }) else { return nil }
            }
        }

        return (projects, threads)
    }

    private static func readGlobalState(
        codexHome: URL,
        sqliteURL: URL,
        sqliteExists: Bool,
        jsonURL: URL,
        jsonExists: Bool
    ) -> (localProjects: [String: Project], legacyMap: [String: String], assignments: [String: String], projectless: Set<String>)? {
        var rawValues: [String: Any] = [:]
        var sqliteHasSettings = false

        if sqliteExists {
            guard let db = openReadOnly(sqliteURL) else { return nil }
            defer { sqlite3_close(db) }
            guard let tables = existingTables(in: db) else { return nil }
            if tables.contains("settings") {
                let query = """
                SELECT key, value FROM settings
                WHERE scope = 'global'
                  AND key IN ('local-projects', 'thread-project-assignments', 'projectless-thread-ids', 'app-server-project-id-by-legacy-project-id-by-host')
                """
                guard scan(db, query, { stmt in
                    let key = columnText(stmt, 0)
                    let val = columnText(stmt, 1)
                    if let obj = try? JSONSerialization.jsonObject(with: Data(val.utf8)) {
                        rawValues[key] = obj
                    }
                }) else {
                    return nil
                }
                sqliteHasSettings = true
            }
        }

        // Fall back to legacy JSON only when SQLite global state does not exist or lacks a settings table.
        if !sqliteHasSettings && jsonExists,
           let data = try? Data(contentsOf: jsonURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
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
                let roots = ((obj["rootPaths"] as? [String]) ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                localProjects[id] = Project(id: id, name: name, position: Int.max, roots: roots)
            }
        }

        var legacyMap: [String: String] = [:]
        if let byHost = rawValues["app-server-project-id-by-legacy-project-id-by-host"] as? [String: Any] {
            let exactHostKeys = Set([
                "local:" + codexHome.path,
                "local:" + GravdexFmt.normPath(codexHome.path),
            ])
            let matchingHosts = byHost.keys.filter { exactHostKeys.contains($0) }.sorted()
            let fallbackLocalHosts = byHost.keys.filter { $0.hasPrefix("local:") && !exactHostKeys.contains($0) }.sorted()
            for hostKey in matchingHosts + fallbackLocalHosts {
                guard let hostMap = byHost[hostKey] as? [String: String] else { continue }
                for (legacyId, appId) in hostMap where !legacyId.isEmpty && !appId.isEmpty {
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
        if let list = rawValues["projectless-thread-ids"] as? [String] {
            for tid in list {
                let clean = tid.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { projectless.insert(clean) }
            }
        }

        return (localProjects, legacyMap, assignments, projectless)
    }
}
