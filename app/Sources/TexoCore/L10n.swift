import Foundation

///
public enum UILanguage: String, CaseIterable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    public static let defaultsKey = "TexoUILanguage"

    public static let appleLanguagesKey = "AppleLanguages"
}

///
///
///
public enum L10n {
    public enum EffectiveLanguage: String, Sendable {
        case simplifiedChinese = "zh-Hans"
        case english = "en"
    }

    public static let didChangeNotification = Notification.Name("TexoL10nDidChange")

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var effective: EffectiveLanguage?
        var memo: [String: String] = [:]
    }

    private static let cache = Cache()


    public static func currentLanguage(defaults: UserDefaults = .standard) -> UILanguage {
        guard let raw = defaults.string(forKey: UILanguage.defaultsKey),
              let language = UILanguage(rawValue: raw) else { return .system }
        return language
    }

    public static func effectiveLanguage(preference: UILanguage,
                                         preferredLocalizations: [String]) -> EffectiveLanguage {
        switch preference {
        case .simplifiedChinese: return .simplifiedChinese
        case .english: return .english
        case .system:
            let preferred = preferredLocalizations.first ?? "en"
            return preferred.hasPrefix("zh") ? .simplifiedChinese : .english
        }
    }

    public static var effective: EffectiveLanguage {
        cache.lock.lock()
        if let hit = cache.effective {
            cache.lock.unlock()
            return hit
        }
        cache.lock.unlock()
        let value = effectiveLanguage(preference: currentLanguage(),
                                      preferredLocalizations: Bundle.main.preferredLocalizations)
        cache.lock.lock()
        cache.effective = value
        cache.lock.unlock()
        return value
    }

    ///
    @discardableResult
    public static func apply(_ language: UILanguage, defaults: UserDefaults = .standard) -> Bool {
        let changed = currentLanguage(defaults: defaults) != language
        defaults.set(language.rawValue, forKey: UILanguage.defaultsKey)
        if language == .system {
            defaults.removeObject(forKey: UILanguage.appleLanguagesKey)
        } else {
            defaults.set([language.rawValue], forKey: UILanguage.appleLanguagesKey)
        }
        if changed { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
        return changed
    }

    /// For dates embedded in interface text, follow Texo’s language selection.
    public static let locale = Locale(identifier: effective.rawValue)


    public static func tr(_ source: String) -> String {
        guard !source.isEmpty else { return source }
        if effective == .english { return source }
        cache.lock.lock()
        if let hit = cache.memo[source] {
            cache.lock.unlock()
            return hit
        }
        cache.lock.unlock()
        let value = Bundle.main.localizedString(forKey: source, value: source, table: nil)
        if value != source {
            cache.lock.lock()
            if cache.memo.count < 4096 { cache.memo[source] = value }
            cache.lock.unlock()
        }
        return value
    }

    public static func tr(_ format: String, _ args: CVarArg...) -> String {
        String(format: tr(format), arguments: args)
    }

    public static func translated(_ source: String,
                                  language: EffectiveLanguage,
                                  bundle: Bundle) -> String {
        guard !source.isEmpty, language == .simplifiedChinese else { return source }
        return bundle.localizedString(forKey: source, value: source, table: nil)
    }
}
