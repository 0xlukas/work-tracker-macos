import Foundation

/// UI language. `.system` follows the macOS language; the others force a language
/// regardless of system settings.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case de

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return tr("System")
        case .en: return "English"
        case .de: return "Deutsch"
        }
    }
}

/// Tiny localization layer over the String Catalog (`Localizable.xcstrings`) in the
/// package's resource bundle. The English source text is the lookup key, so a missing
/// translation falls back to English. Plural keys (`%lld …`) use the catalog's plural
/// variations.
enum Localization {
    static let storageKey = "appLanguage"

    /// Strings ship in the packaged app under `Contents/Resources/<lang>.lproj`
    /// (`Bundle.main`); when running from `swift run`/tests they live in the SwiftPM
    /// resource bundle (`Bundle.module`). Prefer whichever actually has them.
    private static let baseBundle: Bundle = {
        #if SWIFT_PACKAGE
        Bundle.main.path(forResource: "de", ofType: "lproj") != nil ? .main : .module
        #else
        // Xcode app target: the catalog is compiled straight into the app bundle.
        .main
        #endif
    }()

    private final class Cache: @unchecked Sendable {
        struct Snapshot {
            let language: AppLanguage
            let generation: UInt64
            let effectiveLanguageCode: String
            let locale: Locale
            let stringBundle: Bundle
            var standaloneMonthSymbols: [String]?
            var standaloneWeekdaySymbols: [String]?
            var mondayFirstWeekdaySymbols: [String]?
        }

        private let lock = NSLock()
        private var lprojBundles: [String: Bundle] = [:]
        private var generation: UInt64 = 0
        private var snapshot: Snapshot?
        private var observersInstalled = false

        private func installObserversIfNeeded() {
            guard !observersInstalled else { return }
            observersInstalled = true
            let center = NotificationCenter.default
            center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.invalidate()
            }
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.invalidate()
            }
        }

        func invalidate() {
            lock.lock()
            generation &+= 1
            snapshot = nil
            lock.unlock()
        }

        private func lprojBundleLocked(for code: String) -> Bundle {
            if let cached = lprojBundles[code] { return cached }
            let resolved: Bundle
            if let path = baseBundle.path(forResource: code, ofType: "lproj"), let bundle = Bundle(path: path) {
                resolved = bundle
            } else {
                resolved = baseBundle
            }
            lprojBundles[code] = resolved
            return resolved
        }

        func lprojBundle(for code: String) -> Bundle {
            lock.lock()
            defer { lock.unlock() }
            return lprojBundleLocked(for: code)
        }

        private func resolvedLocked(for language: AppLanguage) -> Snapshot {
            installObserversIfNeeded()
            if let snapshot, snapshot.language == language, snapshot.generation == generation {
                return snapshot
            }
            let code: String
            switch language {
            case .en: code = "en"
            case .de: code = "de"
            case .system:
                code = Bundle.preferredLocalizations(from: ["en", "de"], forPreferences: Locale.preferredLanguages).first ?? "en"
            }
            let system = Locale.autoupdatingCurrent
            let locale: Locale
            if language == .system, system.language.languageCode?.identifier == code {
                locale = system
            } else {
                let region = system.region?.identifier ?? "CH"
                locale = Locale(identifier: "\(code)_\(region)")
            }
            let stringBundle = language == .system ? baseBundle : lprojBundleLocked(for: code)
            let built = Snapshot(
                language: language,
                generation: generation,
                effectiveLanguageCode: code,
                locale: locale,
                stringBundle: stringBundle
            )
            snapshot = built
            return built
        }

        func snapshot(for language: AppLanguage) -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            return resolvedLocked(for: language)
        }

        func standaloneMonthSymbols(for language: AppLanguage) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let current = resolvedLocked(for: language)
            if let cached = current.standaloneMonthSymbols { return cached }
            let formatter = DateFormatter()
            formatter.locale = current.locale
            let symbols = (formatter.standaloneMonthSymbols ?? []).map { $0.capitalized(with: current.locale) }
            snapshot?.standaloneMonthSymbols = symbols
            return symbols
        }

        func standaloneWeekdaySymbols(for language: AppLanguage) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let current = resolvedLocked(for: language)
            if let cached = current.standaloneWeekdaySymbols { return cached }
            let formatter = DateFormatter()
            formatter.locale = current.locale
            let symbols = (formatter.standaloneWeekdaySymbols ?? []).map { $0.capitalized(with: current.locale) }
            snapshot?.standaloneWeekdaySymbols = symbols
            return symbols
        }

        func mondayFirstWeekdaySymbols(for language: AppLanguage) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let current = resolvedLocked(for: language)
            if let cached = current.mondayFirstWeekdaySymbols { return cached }
            let raw: [String]
            if let cached = current.standaloneWeekdaySymbols {
                raw = cached
            } else {
                let formatter = DateFormatter()
                formatter.locale = current.locale
                raw = (formatter.standaloneWeekdaySymbols ?? []).map { $0.capitalized(with: current.locale) }
                snapshot?.standaloneWeekdaySymbols = raw
            }
            let ordered = (0..<7).map { raw.isEmpty ? "\($0)" : raw[($0 + 1) % 7] }
            snapshot?.mondayFirstWeekdaySymbols = ordered
            return ordered
        }
    }

    private static let cache = Cache()

    static var current: AppLanguage {
        get { AppLanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
            cache.invalidate()
        }
    }

    /// The language actually shown: the forced one, or the best system match.
    static var effectiveLanguageCode: String {
        cache.snapshot(for: current).effectiveLanguageCode
    }

    /// Locale for dates and numbers: the UI language with the user's region, so
    /// month and weekday names match the UI language — also when the system language
    /// is one the app isn't translated into (the UI then falls back to English).
    static var locale: Locale {
        cache.snapshot(for: current).locale
    }

    /// Capitalized standalone month names (January…December) in `Localization.locale`.
    static var standaloneMonthSymbols: [String] {
        cache.standaloneMonthSymbols(for: current)
    }

    /// Capitalized standalone weekday names (Sunday…Saturday) in `Localization.locale`.
    static var standaloneWeekdaySymbols: [String] {
        cache.standaloneWeekdaySymbols(for: current)
    }

    /// Capitalized standalone weekday names (Monday…Sunday) in `Localization.locale`.
    static var mondayFirstWeekdaySymbols: [String] {
        cache.mondayFirstWeekdaySymbols(for: current)
    }

    private static func bundle(for code: String) -> Bundle {
        cache.lprojBundle(for: code)
    }

    static func string(_ key: String) -> String {
        cache.snapshot(for: current).stringBundle.localizedString(forKey: key, value: key, table: nil)
    }

    /// Every translation of `key`, for matching user input against built-in names in
    /// any language.
    static func allTranslations(of key: String) -> Set<String> {
        Set(["en", "de"].map { bundle(for: $0).localizedString(forKey: key, value: key, table: nil) } + [key])
    }
}

/// Localize a UI string. The key is the English source text.
func tr(_ key: String) -> String {
    Localization.string(key)
}

/// Localize a format string and substitute arguments (e.g. `tr("of %@ expected", h)`).
/// Integer arguments pick the catalog's plural variation.
func tr(_ key: String, _ args: CVarArg...) -> String {
    String(format: Localization.string(key), locale: Localization.locale, arguments: args)
}
