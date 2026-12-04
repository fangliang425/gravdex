import Foundation

extension String {
    var nonempty: String? {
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
        case "fast": return "priority"
        case "standard": return "default"
        default: return id
        }
    }

    func label(lang: AppLanguage = GravdexL10n.current) -> String {
        switch Self.canonicalID(id) {
        case "default": return GravdexL10n.text("标准", "Standard", lang: lang)
        case "ultrafast": return "Ultrafast"
        case "priority":
            let detail = (name + " " + description).lowercased()
            for multiplier in ["1.5x", "2x"] where detail.contains(multiplier) {
                return "Fast (\(multiplier))"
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

    static func parse(_ row: [String: Any]) -> Self? {
        guard let id = (row["id"] as? String ?? row["model"] as? String ?? row["slug"] as? String)?.nonempty else { return nil }
        let rawEfforts = row["supportedReasoningEfforts"] ?? row["supported_reasoning_efforts"] ?? row["supported_reasoning_levels"]
        var efforts: [String] = []
        for item in rawEfforts as? [Any] ?? [] {
            let d = item as? [String: Any]
            if let value = (item as? String ?? d?["reasoningEffort"] as? String ?? d?["reasoning_effort"] as? String ?? d?["effort"] as? String)?.nonempty,
               !efforts.contains(value) { efforts.append(value) }
        }
        let effort = (row["defaultReasoningEffort"] ?? row["default_reasoning_effort"] ?? row["default_reasoning_level"]) as? String ?? "medium"
        if efforts.isEmpty { efforts = [effort] }
        let standard = CodexServiceTierOption(id: "default", name: "Standard", description: "")
        var tiers = [standard]
        for item in (row["serviceTiers"] ?? row["service_tiers"]) as? [Any] ?? [] {
            let d = item as? [String: Any]
            guard let rawID = (d?["id"] as? String ?? item as? String)?.nonempty else { continue }
            let key = CodexServiceTierOption.canonicalID(rawID)
            guard !tiers.contains(where: { $0.id == key }) else { continue }
            tiers.append(.init(id: key, name: d?["name"] as? String ?? key, description: d?["description"] as? String ?? ""))
        }
        let tier = CodexServiceTierOption.canonicalID((row["defaultServiceTier"] ?? row["default_service_tier"]) as? String ?? "default")
        return Self(id: id, display_name: (row["displayName"] ?? row["display_name"]) as? String ?? id,
                    description: row["description"] as? String ?? "", default_reasoning_effort: efforts.contains(effort) ? effort : efforts[0],
                    supported_reasoning_efforts: efforts, default_service_tier: tiers.contains { $0.id == tier } ? tier : "default", service_tiers: tiers)
    }

    func selection(effort: String?, tier: String?) -> (effort: String, tier: String) {
        (effort.flatMap { supported_reasoning_efforts.contains($0) ? $0 : nil } ?? default_reasoning_effort,
         tier.map(CodexServiceTierOption.canonicalID).flatMap { key in service_tiers.contains { $0.id == key } ? key : nil } ?? default_service_tier)
    }
}
