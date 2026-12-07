import Foundation

extension String {
    var nonempty: String? {
        if isEmpty { return nil }
        var needsFallback = false
        let fast = utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            if n == 0 { return nil }
            let first = buf[0]
            let last = buf[n &- 1]
            if first > 32 && first < 127 && last > 32 && last < 127 {
                return self
            }
            var start = 0
            while start < n {
                let b = buf[start]
                if b == 32 || (b >= 9 && b <= 13) { start &+= 1; continue }
                if b >= 128 { needsFallback = true; return nil }
                break
            }
            if start == n { return nil }
            var end = n
            while end > start {
                let b = buf[end &- 1]
                if b == 32 || (b >= 9 && b <= 13) { end &-= 1; continue }
                if b >= 128 { needsFallback = true; return nil }
                break
            }
            if start == 0 && end == n { return self }
            guard let base = buf.baseAddress else { needsFallback = true; return nil }
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end &- start), as: UTF8.self)
        }
        if !needsFallback, let resolved = fast { return resolved }
        let clean = trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }
}

struct CodexServiceTierOption: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let description: String

    static func canonicalID(_ id: String) -> String {
        switch id {
        case "priority", "fast": return "priority"
        case "default", "standard": return "default"
        case "ultrafast": return "ultrafast"
        default:
            guard let trimmed = id.nonempty else { return "" }
            switch trimmed.lowercased() {
            case "fast", "priority": return "priority"
            case "standard", "default": return "default"
            case "ultrafast": return "ultrafast"
            default: return trimmed
            }
        }
    }

    func toDict() -> [String: Any] {
        ["id": id, "name": name, "description": description]
    }

    func label(lang: AppLanguage = GravdexL10n.current) -> String {
        switch Self.canonicalID(id) {
        case "default": return GravdexL10n.text("标准", "Standard", lang: lang)
        case "ultrafast": return "Ultrafast"
        case "priority":
            if name.utf8.contains(120) || name.utf8.contains(88)
                || description.utf8.contains(120) || description.utf8.contains(88) {
                let detail = (name + " " + description).lowercased()
                for multiplier in ["1.5x", "2x"] where detail.contains(multiplier) {
                    return "Fast (\(multiplier))"
                }
            }
            return "Fast"
        default: return name.nonempty ?? id
        }
    }

    var label: String { label() }

    static func displayName(for id: String, options: [CodexModelOption], modelId: String, lang: AppLanguage = GravdexL10n.current) -> String {
        let key = canonicalID(id)
        let option = options.first { $0.id == modelId }?.service_tiers.first { canonicalID($0.id) == key }
        return (option ?? Self(id: key, name: key, description: "")).label(lang: lang)
    }
}

struct CodexModelOption: Codable, Equatable, Identifiable {
    let id: String
    let display_name: String
    let description: String
    let default_reasoning_effort: String
    let supported_reasoning_efforts: [String]
    let default_service_tier: String
    let service_tiers: [CodexServiceTierOption]

    private static let standardTier = CodexServiceTierOption(id: "default", name: "Standard", description: "")

    func toDict() -> [String: Any] {
        [
            "id": id,
            "display_name": display_name,
            "description": description,
            "default_reasoning_effort": default_reasoning_effort,
            "supported_reasoning_efforts": supported_reasoning_efforts,
            "default_service_tier": default_service_tier,
            "service_tiers": service_tiers.map { $0.toDict() },
        ]
    }

    static func parse(_ row: [String: Any]) -> Self? {
        guard let id = (row["id"] as? String ?? row["model"] as? String ?? row["slug"] as? String)?.nonempty else { return nil }
        let rawEfforts = row["supportedReasoningEfforts"] ?? row["supported_reasoning_efforts"] ?? row["supported_reasoning_levels"]
        var efforts: [String] = []
        if let list = rawEfforts as? [Any] {
            for item in list {
                let rawValue: String?
                if let s = item as? String {
                    rawValue = s
                } else if let d = item as? [String: Any] {
                    rawValue = d["reasoningEffort"] as? String ?? d["reasoning_effort"] as? String ?? d["effort"] as? String
                } else {
                    rawValue = nil
                }
                if let value = rawValue?.nonempty, !efforts.contains(value) {
                    efforts.append(value)
                }
            }
        }
        let effort = ((row["defaultReasoningEffort"] ?? row["default_reasoning_effort"] ?? row["default_reasoning_level"]) as? String)?.nonempty ?? "medium"
        if efforts.isEmpty { efforts = [effort] }
        var tiers = [standardTier]
        if let rawTiers = (row["serviceTiers"] ?? row["service_tiers"]) as? [Any] {
            for item in rawTiers {
                let d = item as? [String: Any]
                guard let rawID = (d?["id"] as? String ?? item as? String)?.nonempty else { continue }
                let key = CodexServiceTierOption.canonicalID(rawID)
                guard !key.isEmpty else { continue }
                var duplicate = false
                for existing in tiers where existing.id == key { duplicate = true; break }
                guard !duplicate else { continue }
                let name = (d?["name"] as? String)?.nonempty ?? key
                let desc = d?["description"] as? String ?? ""
                tiers.append(.init(id: key, name: name, description: desc))
            }
        }
        let rawDefaultTier = ((row["defaultServiceTier"] ?? row["default_service_tier"]) as? String)?.nonempty ?? "default"
        let tier = CodexServiceTierOption.canonicalID(rawDefaultTier)
        let displayName = ((row["displayName"] ?? row["display_name"]) as? String)?.nonempty ?? id
        let resolvedEffort: String
        if efforts.contains(effort) {
            resolvedEffort = effort
        } else if let ci = efforts.first(where: { $0.caseInsensitiveCompare(effort) == .orderedSame }) {
            resolvedEffort = ci
        } else {
            resolvedEffort = efforts[0]
        }
        var hasDefaultTier = false
        for existing in tiers where existing.id == tier { hasDefaultTier = true; break }
        return Self(
            id: id,
            display_name: displayName,
            description: row["description"] as? String ?? "",
            default_reasoning_effort: resolvedEffort,
            supported_reasoning_efforts: efforts,
            default_service_tier: hasDefaultTier ? tier : "default",
            service_tiers: tiers
        )
    }

    func selection(effort: String?, tier: String?) -> (effort: String, tier: String) {
        let chosenEffort: String
        if let clean = effort?.nonempty {
            if supported_reasoning_efforts.contains(clean) {
                chosenEffort = clean
            } else if let ci = supported_reasoning_efforts.first(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                chosenEffort = ci
            } else {
                chosenEffort = default_reasoning_effort
            }
        } else {
            chosenEffort = default_reasoning_effort
        }
        let chosenTier: String
        if let clean = tier?.nonempty {
            let key = CodexServiceTierOption.canonicalID(clean)
            chosenTier = service_tiers.contains { $0.id == key } ? key : default_service_tier
        } else {
            chosenTier = default_service_tier
        }
        return (chosenEffort, chosenTier)
    }
}
