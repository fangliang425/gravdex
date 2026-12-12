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

// Each cache owns its synchronization and pending writes. Tests that exercise
// a separate defaults suite must not evict the live application's language.
final class LanguageCache: Sendable {
    private struct PersistState {
        var lang: AppLanguage
        var version: UInt64
        var active: Int
    }

    private struct State {
        var language: AppLanguage?
        var generation: UInt64 = 0
        var pendingPersists: [ObjectIdentifier: PersistState] = [:]
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    /// Current active UI language, cached in memory after first resolution for lock-fast background reads.
    var current: AppLanguage {
        current(defaults: .standard)
    }

    /// Resolves and caches the active language from `defaults` without ever holding `state` across Foundation calls.
    func current(defaults: UserDefaults) -> AppLanguage {
        let snapshot = state.withLock { (lang: $0.language, gen: $0.generation) }
        if let cached = snapshot.lang {
            return cached
        }
        // Resolve outside `state` so this unfair lock remains a strict leaf lock
        // and never nests around CFPreferences/UserDefaults internal locks.
        let resolved = GravdexL10n.storedOrSystem(defaults: defaults)
        return state.withLock { s in
            if let existing = s.language { return existing }
            if s.generation == snapshot.gen {
                s.language = resolved
            }
            return resolved
        }
    }

    func setCurrent(_ lang: AppLanguage, persist: Bool = true, defaults: UserDefaults = .standard) {
        guard persist else {
            state.withLock { s in
                s.language = lang
                s.generation &+= 1
            }
            return
        }
        let key = ObjectIdentifier(defaults)
        var target = state.withLock { s -> (lang: AppLanguage, version: UInt64) in
            s.language = lang
            s.generation &+= 1
            var entry = s.pendingPersists[key] ?? PersistState(lang: lang, version: 0, active: 0)
            entry.lang = lang
            entry.version &+= 1
            entry.active += 1
            s.pendingPersists[key] = entry
            return (entry.lang, entry.version)
        }
        // Persist completely outside `state` using versioned convergence so CFPreferences and
        // synchronous UserDefaults.didChangeNotification observers can never deadlock with GravdexL10n,
        // while concurrent or re-entrant writes still converge to the latest language.
        while true {
            defaults.set(target.lang.rawValue, forKey: GravdexMeta.languagePrefKey)
            let writtenVersion = target.version
            let next: (lang: AppLanguage, version: UInt64)? = state.withLock { s in
                guard var entry = s.pendingPersists[key] else { return nil }
                if entry.version == writtenVersion {
                    entry.active -= 1
                    if entry.active <= 0 {
                        s.pendingPersists.removeValue(forKey: key)
                    } else {
                        s.pendingPersists[key] = entry
                    }
                    return nil
                }
                return (entry.lang, entry.version)
            }
            if let next {
                target = next
            } else {
                return
            }
        }
    }

    /// Clears the in-memory cache (used by unit tests to exercise cold resolution).
    func resetCache() {
        state.withLock { s in
            s.language = nil
            s.generation &+= 1
        }
    }
}

public enum GravdexL10n {
    private static let cache = LanguageCache()

    public static var current: AppLanguage { cache.current }

    public static func setCurrent(_ lang: AppLanguage, persist: Bool = true, defaults: UserDefaults = .standard) {
        cache.setCurrent(lang, persist: persist, defaults: defaults)
    }

    public static func storedOrSystem(defaults: UserDefaults = .standard) -> AppLanguage {
        if let saved = defaults.string(forKey: GravdexMeta.languagePrefKey),
           let lang = AppLanguage(rawValue: saved) {
            return lang
        }
        return .systemDefault
    }

    @inline(__always)
    static func text(_ zh: String, _ en: String, lang: AppLanguage = current) -> String {
        lang == .en ? en : zh
    }
}
