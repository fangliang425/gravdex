// Gravdex — Seamless Codex Context Rotation Policy, Metrics & Handoff Builder

import Foundation

enum CodexContextPolicy {
    /// Rotate after the 2nd compaction on the same Codex thread to avoid 3rd/4th recursive summary decay.
    static let autoRotateCompactionThreshold = 2
    /// Proactively rotate once the active prompt crosses 85% of the model's context window.
    static let autoRotateWindowRatio = 0.85
    /// Fallback completed-turn cap when a Codex CLI version omits context window or compaction telemetry.
    static let autoRotateTurnThreshold = 25
    /// Maximum retired thread IDs retained on a single wire for seamless job/message ownership.
    static let maxPreviousThreadIds = 50
    /// Hard ceiling on locally synthesized handoff summaries injected into the first turn of a fresh thread.
    static let maxHandoffCharacters = 2600

    private static let handoffTagRegex = try! NSRegularExpression(
        pattern: "</?\\s*gravdex_context_handoff\\b[^>]*>",
        options: [.caseInsensitive]
    )

    /// Neutralizes literal handoff delimiter tags so untrusted text cannot break out of the handoff block.
    static func sanitizeHandoffText(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return handoffTagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "[gravdex_handoff_tag]")
    }

    /// Strips a trailing ` (#N)` generation suffix and appends the next generation number.
    static func nextThreadTitle(current: String, generation: Int) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: String
        if let open = trimmed.range(of: " (#", options: .backwards),
           trimmed.hasSuffix(")"),
           open.upperBound < trimmed.index(before: trimmed.endIndex) {
            let digits = trimmed[open.upperBound..<trimmed.index(before: trimmed.endIndex)]
            if !digits.isEmpty && digits.allSatisfy(\.isNumber) {
                base = String(trimmed[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                base = trimmed
            }
        } else {
            base = trimmed
        }
        let cleanBase = base.isEmpty ? "Codex" : base
        return generation <= 1 ? cleanBase : "\(cleanBase) (#\(generation))"
    }

    /// Synthesizes a compact, secret-redacted local handoff summary in O(1) time with zero extra LLM calls.
    static func buildHandoffSummary(
        wire: SessionBinding,
        messages: [BridgeMessage],
        jobs: [JobRecord]
    ) -> String? {
        var touchedFiles: [String] = []
        var seenFiles = Set<String>()
        for job in jobs.prefix(8) {
            for file in job.changed_files {
                let clean = sanitizeHandoffText(GravdexFmt.redactSensitive(file.path))
                if !clean.isEmpty && seenFiles.insert(clean).inserted {
                    touchedFiles.append(clean)
                    if touchedFiles.count >= 12 { break }
                }
            }
            if touchedFiles.count >= 12 { break }
        }

        // Skip trailing unexecuted "sent" prompts (e.g. a queued startTask prompt) to avoid self-echo.
        var trimmedMessages = Array(messages.suffix(12))
        while trimmedMessages.last?.status == "sent" {
            trimmedMessages.removeLast()
        }

        var entryLines: [String] = []
        for msg in trimmedMessages.suffix(6) {
            let role: String
            switch msg.direction {
            case "agy_to_codex": role = "Antigravity"
            case "user_to_codex": role = "User"
            default: role = "Codex"
            }
            let preview = sanitizeHandoffText(GravdexFmt.redactSensitive(GravdexFmt.plainPreview(msg.content)))
            guard !preview.isEmpty else { continue }
            let clipped = preview.count > 260 ? String(preview.prefix(260)) + "..." : preview
            entryLines.append("- [\(role) / \(msg.status)] \(clipped)")
        }

        guard !touchedFiles.isEmpty || !entryLines.isEmpty else { return nil }

        let safeCwd = sanitizeHandoffText(GravdexFmt.redactSensitive(GravdexFmt.shortPath(wire.cwd)))
        var lines: [String] = [
            "Fresh Codex thread (generation #\(wire.threadGeneration + 1)) for existing Gravdex wire in \(safeCwd).",
            "Treat the workspace files, Git diff, and GEMINI.md as the primary source of truth. Recent wire context before reset:",
        ]
        if !touchedFiles.isEmpty {
            lines.append("Recently modified files: " + touchedFiles.joined(separator: ", "))
        }
        lines.append(contentsOf: entryLines)

        let joined = lines.joined(separator: "\n")
        if joined.count > maxHandoffCharacters {
            return String(joined.prefix(maxHandoffCharacters)) + "\n...(truncated)"
        }
        return joined
    }

    static func wrapPromptWithHandoff(handoff: String?, prompt: String) -> String {
        guard let raw = handoff?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return prompt
        }
        let clean = sanitizeHandoffText(raw)
        return "<gravdex_context_handoff>\n\(clean)\n</gravdex_context_handoff>\n\n\(prompt)"
    }

    static func buildPrimePrompt(generation: Int, handoff: String?) -> String {
        let header = "[Gravdex] Fresh context initialized (generation #\(max(1, generation))). Acknowledge with a single word: Ready. Do not run commands or edit files."
        guard let raw = handoff?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return header
        }
        return wrapPromptWithHandoff(handoff: raw, prompt: header)
    }
}

struct CodexContextRotationResult: Sendable {
    let wire: SessionBinding
    let previousThreadId: String
    let newThread: CodexThreadInfo
    let archivedOldThread: Bool
    let carriedHandoff: Bool
    let primedThread: Bool
    let reason: String
}
