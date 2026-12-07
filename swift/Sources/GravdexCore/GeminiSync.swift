import Foundation
import Darwin

enum GeminiSyncOutcome: Equatable {
    case created, updated, removedFile, removedBlock, unchanged, skipped
}

enum GeminiSync {
    static let start = "<!-- GRAVDEX:AUTO-WIRE:START -->"
    static let end = "<!-- GRAVDEX:AUTO-WIRE:END -->"
    private static let separatorNote = "<!-- GRAVDEX:APPENDED -->"

    private static func block(_ wires: [SessionBinding], compact: Bool, appended: Bool) -> String {
        func field(_ s: String?) -> String {
            let value = (s ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            return value.isEmpty ? "默认" : value.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        var lines = [start]
        if appended { lines.append(separatorNote) }
        lines.append("## Gravdex 项目连线")
        for w in wires.sorted(by: { $0.id < $1.id }) {
            lines.append("- Antigravity \(field(w.agy_title)) (\(field(w.agy_conversation_id))) ↔ Codex \(field(w.codex_title)) (\(field(w.codex_thread_id))) · model=\(field(w.model)) · reasoning_effort=\(field(w.reasoning_effort)) · service_tier=\(field(w.service_tier))")
        }
        lines.append("本规则仅对上述已在 Gravdex 建立连线的 Antigravity 会话生效。若当前会话未连线或收到 Gravdex 未连线拦截提示，请停止调用 Codex，改由 Antigravity 自行处理或提醒用户在 Gravdex 连线。")
        if !compact {
            lines.append("Antigravity 负责需求拆解、架构方案设计与独立验收。一切项目源码修改、测试执行、Git/PR 操作全部通过对应的 Gravdex 连线派发给 Codex 完成。各会话只使用自己的连线和当前项目目录。")
            lines.append("使用 codex_start_task 发单，然后在后台挂起 \"/Applications/Gravdex.app/Contents/MacOS/Gravdex\" --wait <job_id>。严禁使用 schedule 轮询。验收时汇报实际返回的 model、reasoning_effort、service_tier 和 thread_id。")
        }
        return (lines + [end]).joined(separator: "\n")
    }

    private static func hasWrittenRules(_ text: String) -> Bool {
        (text.contains("Gravdex") && text.contains("codex_start_task")) || text.contains("Antigravity × Codex")
    }

    private static func markerRange(in text: String) -> Range<String.Index>? {
        guard let a = text.range(of: start), let b = text.range(of: end), a.upperBound <= b.lowerBound,
              text[a.upperBound...].range(of: start) == nil, text[b.upperBound...].range(of: end) == nil else { return nil }
        for range in [a, b] {
            guard range.lowerBound == text.startIndex || text[text.index(before: range.lowerBound)].isNewline,
                  range.upperBound == text.endIndex || text[range.upperBound].isNewline else { return nil }
        }
        return a.lowerBound..<b.upperBound
    }

    private static func hasAppendedMarker(_ slice: Substring) -> Bool {
        slice.hasPrefix(start + "\n" + separatorNote + "\n")
            || slice.hasPrefix(start + "\r\n" + separatorNote + "\r\n")
    }

    private static func stripAppendedSeparator(_ prefix: inout String) {
        let utf8 = prefix.utf8
        if utf8.count >= 2 {
            let i2 = utf8.index(utf8.endIndex, offsetBy: -2)
            let i1 = utf8.index(utf8.endIndex, offsetBy: -1)
            if utf8[i2] == 10 && utf8[i1] == 10 {
                prefix = String(decoding: utf8[..<i2], as: UTF8.self)
                return
            }
        }
        if utf8.count >= 4 {
            let i4 = utf8.index(utf8.endIndex, offsetBy: -4)
            let i3 = utf8.index(utf8.endIndex, offsetBy: -3)
            let i2 = utf8.index(utf8.endIndex, offsetBy: -2)
            let i1 = utf8.index(utf8.endIndex, offsetBy: -1)
            if utf8[i4] == 13 && utf8[i3] == 10 && utf8[i2] == 13 && utf8[i1] == 10 {
                prefix = String(decoding: utf8[..<i4], as: UTF8.self)
            }
        }
    }

    private static func stripLeadingNewline(_ suffix: inout String) {
        let utf8 = suffix.utf8
        guard let first = utf8.first else { return }
        if first == 10 {
            suffix = String(decoding: utf8.dropFirst(1), as: UTF8.self)
        } else if first == 13 && utf8.count >= 2 && utf8[utf8.index(after: utf8.startIndex)] == 10 {
            suffix = String(decoding: utf8.dropFirst(2), as: UTF8.self)
        } else if suffix.first?.isNewline == true {
            suffix.removeFirst()
        }
    }

    static func isCurrent(file: URL, active: [SessionBinding]) -> Bool {
        var st = stat()
        guard !active.isEmpty, lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, let text = try? String(contentsOf: file, encoding: .utf8),
              let range = markerRange(in: text) else { return false }
        let compact = hasWrittenRules(String(text[..<range.lowerBound]) + text[range.upperBound...])
        let existing = text[range]
        return existing == block(active, compact: compact, appended: hasAppendedMarker(existing))
    }

    static func syncProject(cwd: String, bindings: [SessionBinding], disabledConversations: Set<String>) -> GeminiSyncOutcome {
        guard GravdexFmt.isProjectDirectory(cwd) else { return .skipped }
        let project = GravdexFmt.normPath(cwd)
        let url = URL(fileURLWithPath: project).appendingPathComponent("GEMINI.md")
        let wires = bindings.filter { $0.enabled && !disabledConversations.contains($0.agy_conversation_id) && GravdexFmt.normPath($0.cwd) == project }
        do {
            var st = stat()
            let exists = lstat(url.path, &st) == 0
            guard exists ? (st.st_mode & S_IFMT) == S_IFREG : errno == ENOENT else { return .skipped }
            let stamp: FileStamp? = exists ? FileStamp(stat: st) : nil
            let fileMode: mode_t = exists ? (st.st_mode & 0o777) : 0o644
            let original = exists ? try String(contentsOf: url, encoding: .utf8) : ""
            var prefix = original, suffix = ""
            let hasBlock = original.contains(start)
            var appended = false
            if hasBlock || original.contains(end) {
                guard let range = markerRange(in: original) else { return .skipped }
                prefix = String(original[..<range.lowerBound])
                suffix = String(original[range.upperBound...])
                appended = hasAppendedMarker(original[range])
            }
            if wires.isEmpty {
                guard hasBlock else { return .unchanged }
                if appended { stripAppendedSeparator(&prefix) }
                stripLeadingNewline(&suffix)
                let body = prefix + suffix
                // Use lstat-based stamp so a swapped symlink is never followed or overwritten.
                guard FileStamp(linkPath: url.path) == stamp else { return .skipped }
                if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try FileManager.default.removeItem(at: url)
                    return .removedFile
                }
                try GravdexPaths.atomicWrite(Data(body.utf8), to: url, mode: fileMode)
                return .removedBlock
            }
            let body = prefix + suffix
            let compact = hasWrittenRules(body)
            if !hasBlock {
                appended = !prefix.isEmpty
                if appended { prefix += "\n\n" }
                suffix = "\n"
            }
            let output = prefix + block(wires, compact: compact, appended: appended) + suffix
            try excludeIfUntracked(project: project, file: url)
            // Git discovery can overlap an edit or symlink swap in another application.
            guard FileStamp(linkPath: url.path) == stamp else { return .skipped }
            if original == output { return .unchanged }
            if exists {
                try GravdexPaths.atomicWrite(Data(output.utf8), to: url, mode: fileMode)
            } else {
                let stage = url.deletingLastPathComponent().appendingPathComponent(".gravdex-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: stage) }
                try GravdexPaths.atomicWrite(Data(output.utf8), to: stage)
                guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, url.path, UInt32(RENAME_EXCL)) == 0 else { return .skipped }
            }
            return exists ? .updated : .created
        } catch {
            NSLog("Gravdex: failed to sync %@: %@", url.path, error.localizedDescription)
            return .skipped
        }
    }

    private static func stripTrailingNewlines(_ s: String) -> String {
        var out = s
        while out.last == "\n" || out.last == "\r" { out.removeLast() }
        return out
    }

    private static func excludeIfUntracked(project: String, file: URL) throws {
        // Combine --show-toplevel and --git-path info/exclude into a single git invocation.
        let (rc, combined) = GitAudit.runGit(["rev-parse", "--show-toplevel", "--git-path", "info/exclude"], cwd: project)
        guard rc == 0 else { return }
        let parts = stripTrailingNewlines(combined).split(separator: "\n", omittingEmptySubsequences: false)
        let topRaw: String
        let excludeRaw: String
        if parts.count == 2 {
            topRaw = stripTrailingNewlines(String(parts[0]))
            excludeRaw = stripTrailingNewlines(String(parts[1]))
        } else {
            let (rcTop, outTop) = GitAudit.runGit(["rev-parse", "--show-toplevel"], cwd: project)
            guard rcTop == 0 else { return }
            topRaw = stripTrailingNewlines(outTop)
            let (rcEx, outEx) = GitAudit.runGit(["rev-parse", "--git-path", "info/exclude"], cwd: project)
            guard rcEx == 0 else { throw POSIXError(.EIO) }
            excludeRaw = stripTrailingNewlines(outEx)
        }
        let top = GravdexFmt.normPath(topRaw)
        let path = GravdexFmt.normPath(file.path)
        guard !top.isEmpty, path.hasPrefix(top + "/") else { throw POSIXError(.EINVAL) }
        let relative = String(path.dropFirst(top.count + 1))
        let tracked = GitAudit.runGit(["--literal-pathspecs", "ls-files", "--error-unmatch", "--", relative], cwd: top).0
        if tracked == 0 { return }
        guard tracked == 1 else { throw POSIXError(.EIO) }
        let exclude = URL(fileURLWithPath: excludeRaw, relativeTo: URL(fileURLWithPath: project, isDirectory: true)).standardizedFileURL
        guard !relative.contains(where: \.isNewline) else { throw POSIXError(.EINVAL) }
        let pattern = "/" + relative.map { "\\*?[]".contains($0) ? "\\" + String($0) : String($0) }.joined()
        try GravdexPaths.withFileLock(url: exclude) {
            var exStat = stat()
            let exExists = lstat(exclude.path, &exStat) == 0
            let exMode: mode_t = exExists && (exStat.st_mode & S_IFMT) == S_IFREG ? (exStat.st_mode & 0o777) : 0o644
            let contents = exExists ? try String(contentsOf: exclude, encoding: .utf8) : ""
            let lines = contents.split(whereSeparator: \.isNewline)
            guard !lines.contains(Substring(pattern)), !lines.contains(Substring(pattern.dropFirst())) else { return }
            let separator = contents.isEmpty || contents.hasSuffix("\n") ? "" : "\n"
            try GravdexPaths.atomicWrite(Data((contents + separator + pattern + "\n").utf8), to: exclude, mode: exMode)
        }
    }
}
