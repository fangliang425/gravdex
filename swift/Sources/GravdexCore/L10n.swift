// Gravdex — Lightweight Zero-Dependency Bilingual Localization (EN / ZH)

import Foundation

public enum AppLanguage: String, CaseIterable, Equatable, Sendable {
    case zh
    case en

    public static var systemDefault: AppLanguage {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true ? .zh : .en
    }

    /// Label displayed on the language switch button (shows the target language).
    public var toggleLabel: String { self == .zh ? "EN" : "中文" }

    /// The opposite language when toggling.
    public var toggled: AppLanguage { self == .zh ? .en : .zh }
}

public enum GravdexL10n {
    private static let lock = NSLock()
    private static var cachedLanguage: AppLanguage? = nil

    /// Current active UI language, persisted in UserDefaults and defaulting to system locale.
    public static var current: AppLanguage {
        if let cached = lock.withLock({ cachedLanguage }) { return cached }
        return storedOrSystem()
    }

    public static func storedOrSystem(defaults: UserDefaults = .standard) -> AppLanguage {
        if let saved = defaults.string(forKey: GravdexMeta.languagePrefKey),
           let lang = AppLanguage(rawValue: saved) {
            return lang
        }
        return .systemDefault
    }

    public static func setCurrent(_ lang: AppLanguage, persist: Bool = true, defaults: UserDefaults = .standard) {
        lock.withLock { cachedLanguage = lang }
        if persist {
            defaults.set(lang.rawValue, forKey: GravdexMeta.languagePrefKey)
        }
    }

    @inline(__always)
    static func text(_ zh: String, _ en: String, lang: AppLanguage = current) -> String {
        lang == .en ? en : zh
    }
}
