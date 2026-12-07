// Gravdex — Lightweight Zero-Dependency Bilingual Localization (EN / ZH)

import Foundation
import os

public enum AppLanguage: String, CaseIterable, Equatable, Sendable {
    case zh
    case en

    public static var systemDefault: AppLanguage {
        Locale.preferredLanguages.first?.range(of: "zh", options: [.anchored, .caseInsensitive]) != nil ? .zh : .en
    }

    /// Label displayed on the language switch button (shows the target language).
    public var toggleLabel: String { self == .zh ? "EN" : "中文" }

    /// The opposite language when toggling.
    public var toggled: AppLanguage { self == .zh ? .en : .zh }
}

public enum GravdexL10n {
    private static let state = OSAllocatedUnfairLock<AppLanguage?>(initialState: nil)
    private static let persistLock = NSLock()

    /// Current active UI language, cached in memory after first resolution for lock-fast background reads.
    public static var current: AppLanguage {
        state.withLock { cached in
            if let cached { return cached }
            let resolved = storedOrSystem()
            cached = resolved
            return resolved
        }
    }

    public static func storedOrSystem(defaults: UserDefaults = .standard) -> AppLanguage {
        if let saved = defaults.string(forKey: GravdexMeta.languagePrefKey),
           let lang = AppLanguage(rawValue: saved) {
            return lang
        }
        return .systemDefault
    }

    public static func setCurrent(_ lang: AppLanguage, persist: Bool = true, defaults: UserDefaults = .standard) {
        persistLock.withLock {
            state.withLock { $0 = lang }
            if persist {
                defaults.set(lang.rawValue, forKey: GravdexMeta.languagePrefKey)
            }
        }
    }

    /// Clears the in-memory cache (used by unit tests to exercise cold resolution).
    static func resetCache() {
        state.withLock { $0 = nil }
    }

    @inline(__always)
    static func text(_ zh: String, _ en: String, lang: AppLanguage = current) -> String {
        lang == .en ? en : zh
    }
}
