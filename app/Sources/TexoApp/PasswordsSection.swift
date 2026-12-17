import AppKit
import TexoCore
import LocalAuthentication

///
///
///
///
///
///

///
@MainActor
final class PasswordUnlock: ObservableObject {
    typealias Authenticate = (_ reason: String, _ done: @escaping @MainActor (Bool) -> Void) -> Void

    static let window: TimeInterval = BrowserSystemAuthentication.unlockWindow

    private let authenticate: Authenticate
    private let now: () -> Date
    private(set) var until: Date?
    private var asking = false

    init(authenticate: @escaping Authenticate = SystemAuth.ask, now: @escaping () -> Date = Date.init) {
        self.authenticate = authenticate
        self.now = now
    }

    func run(_ reason: String, then action: @escaping @MainActor () -> Void) {
        if let until, now() < until {
            action()
            return
        }
        guard !asking else { return }
        asking = true
        authenticate(reason) { [weak self] ok in
            guard let self else { return }
            asking = false
            guard ok else { return }
            until = now().addingTimeInterval(Self.window)
            action()
        }
    }
}

enum SystemAuth {
    static func ask(_ reason: String, done: @escaping @MainActor (Bool) -> Void) {
        Task { @MainActor in done(await BrowserSystemAuthentication.ask(reason)) }
    }
}

struct SavedLogin: Identifiable {
    enum Kind {
        case form(WebFormKey)
        case auth(WebCredentialKey)
    }

    let kind: Kind
    let user: String

    var id: String {
        switch kind {
        case let .form(key): "form\u{0}\(key.site.identity)\u{0}\(key.user)"
        case let .auth(key):
            "auth\u{0}\(key.profile)\u{0}\(key.scheme)\u{0}\(key.host)"
                + "\u{0}\(key.port)\u{0}\(key.realm)"
        }
    }

    var host: String {
        switch kind {
        case let .form(key): key.site.host
        case let .auth(key): key.host
        }
    }

    var profile: String {
        switch kind {
        case let .form(key): key.site.profile
        case let .auth(key): key.profile
        }
    }

    var isAuth: Bool {
        if case .auth = kind { return true }
        return false
    }

    var detail: String {
        switch kind {
        case let .form(key):
            return key.site.scheme == "https" ? "" : key.site.scheme
        case let .auth(key):
            return key.realm.isEmpty ? L10n.tr("Server sign-in") : L10n.tr("Server sign-in · %@", key.realm)
        }
    }

    func subtitle(profileName: String?) -> String {
        var parts: [String] = []
        if !user.isEmpty { parts.append(user) }
        if !detail.isEmpty { parts.append(detail) }
        if let profileName { parts.append(L10n.tr("Profile: %@", profileName)) }
        return parts.isEmpty ? L10n.tr("(No account name)") : parts.joined(separator: " · ")
    }
}

extension WebFormSite {
    var identity: String { "\(profile)\u{0}\(scheme)\u{0}\(host)\u{0}\(port)" }
}
