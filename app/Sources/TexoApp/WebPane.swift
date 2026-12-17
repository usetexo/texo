import AppKit
import TexoCore
import OSLog
import SwiftUI
import CEFBridge

///
///
/// ```
/// ```
///
///
@MainActor
final class WebPane: NSObject, ObservableObject {
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "WebPane"
    )
    private static let instances=NSHashTable<WebPane>.weakObjects()
    static func profileCleanupPanes(_ token:String) -> [WebPane] {
        instances.allObjects.filter {$0.profile?.lowercased()==token.lowercased()}
    }
    var profileCleanupSensitive:Bool {
        !authHandlers.isEmpty || authPrompt != nil || pendingSave != nil || pendingForm != nil || formSave != nil || formPicker != nil
    }

    /// Instance identity changes on pane replacement, independent of UI selection.
    let automationTabID = UUID().uuidString
    private(set) var profileRetired = false
    let sessionID: String
    ///
    let profile: String?
    @Published private(set) var chromiumView: CTXChromiumView?
    @Published private(set) var chromiumDiscarded = false
    @Published private(set) var chromiumFullscreen = false
    let autoPictureInPicture = WebAutoPictureInPicture()
    @Published private(set) var pictureInPictureActive = false
    var preferredEngine: ((String) -> WebEngine?)?
    var onEngineMismatch: ((String) -> Void)?
    let engine: WebEngine
    var hostedView: NSView? { chromiumDiscarded ? nil : chromiumView }

    private var mainFrameURL: URL? {
        chromiumView.flatMap { URL(string: $0.currentURL) }
    }

    @Published var address: String
    @Published private(set) var currentURL: String
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var failure: String?
    @Published private(set) var contentProcessStopped = false

    var onNavigate: ((String) -> Void)?
    /// Explicit toolbar navigation yields control before changing the page.
    var onManualNavigation: (() -> Void)?
    var onTitle: ((String?) -> Void)?
    var onFaviconCandidates: (([FaviconCandidate], String) -> Void)?
    var onLoadingChanged: ((Bool) -> Void)?
    ///
    var onOpenNewWindow: ((String) -> Void)?


    let downloads: WebDownloads
    private let downloadSourceIdentity:WebDownloads.SourceIdentity?


    @Published var authPrompt: AuthPrompt?
    @Published var authUser = ""
    @Published var authPassword = ""
    @Published var authRemember = true

    private let credentials: WebCredentialVault
    private var authHandlers: [AuthReply] = []
    ///
    private var pendingSave: (key: WebCredentialKey, credential: WebCredential)?
    private var seeded: (scheme: String, host: String, port: Int, credential: WebCredential)?

    typealias AuthReply = @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?)
        -> Void

    struct AuthPrompt: Identifiable {
        let id = UUID()
        let key: WebCredentialKey
        var realm: String { key.realm }
        var host: String { key.host }
        let retry: Bool
        var insecure: Bool { key.scheme == "http" }
    }


    @Published var formSave: FormSavePrompt?
    @Published var formPicker: FormPicker?

    ///
    private var pendingForm: (site: WebFormSite, credential: WebCredential)?

    struct FormSavePrompt: Identifiable {
        let id = UUID()
        let site: WebFormSite
        let credential: WebCredential
        let isUpdate: Bool

        var host: String { site.host }
        var user: String { credential.user }
        var insecure: Bool { site.scheme == "http" }
    }

    struct FormPicker: Identifiable {
        let id = UUID()
        let site: WebFormSite
        let anchor: CGRect
        let candidates: [WebCredential]
        let frame: WebFormFrame
    }

    private struct PendingUpdate {
        enum Value<T> {
            case unchanged
            case changed(T)
        }

        var title: Value<String?> = .unchanged
        var url: Value<String> = .unchanged
        var loading: Value<Bool> = .unchanged
        var failure: Value<String?> = .unchanged
        var syncNavigationState = false
        var contentProcessStopped = false

        var isEmpty: Bool {
            if case .changed = title { return false }
            if case .changed = url { return false }
            if case .changed = loading { return false }
            if case .changed = failure { return false }
            return !syncNavigationState && !contentProcessStopped
        }
    }

    private var pending = PendingUpdate()
    private var chromiumAutoAnsweredStorage: (key: WebCredentialKey, at: Date)?
    private var chromiumLastLoadEnd: Date?
    private var flushScheduled = false
    private var hasReportedTitle = false
    private var lastReportedTitle: String?
    private var webViewGeneration = 0

    private(set) var lastActive = Date()

    var isDiscarded: Bool { hostedView == nil }

    ///
    var isRestorable: Bool {
        !isLoading && !contentProcessStopped && currentURL != WebAddress.blank
            && !downloads.hasRunning(inSession: sessionID)
    }

    convenience init(session: Session) {
        self.init(
            sessionID: session.id,
            url: session.url ?? WebAddress.blank,
            profile: session.webProfile
        )
    }

    ///
    init(
        sessionID: String,
        url: String,
        profile: String? = nil,
        credentials: WebCredentialVault = .shared,
        downloads: WebDownloads = .shared,
        engine: WebEngine = .current
    ) {
        self.sessionID = sessionID
        self.profile = profile
        self.engine = engine
        self.credentials = credentials
        self.downloads = downloads
        downloadSourceIdentity=NativeBusinessHost.current?.downloadSourceIdentity(profile:profile,engine:engine)
        currentURL = url
        address = WebAddress.forDisplay(url)

        if !NativeProfileJarLifecycle.permits(profile) {
            // Keep the requested identity/URL; opening a default jar here would
            // borrow another login. Explicit retry may restore after exact ACK.
            chromiumView = nil
        } else {
            chromiumView = Self.makeChromiumView(profile: profile, url: url, engine: engine)
            started = url != WebAddress.blank
        }

        super.init()
        Self.instances.add(self)

        if !NativeProfileJarLifecycle.permits(profile) {failure=L10n.tr("Cleanup of the previous browser profile is unconfirmed. Try again later.")}

        chromiumView?.delegate = self
        autoPictureInPicture.evaluate = { [weak self] script, context, gesture, completion in
            guard let self, let view = chromiumView, view.hasBrowser else {
                completion(nil, nil)
                return
            }
            view.evaluateJavaScript(script, inContext: context, asUserGesture: gesture, completion: completion)
        }
        autoPictureInPicture.onActiveChanged = { [weak self] active in
            self?.pictureInPictureActive = active
        }
    }

    var paletteIndex: Int { WebProfile.paletteIndex(token: profile) }

    ///
    ///
    ///
    func start() {
        guard !profileRetired else { return }
        guard !started, currentURL != WebAddress.blank else { return }
        started = true
        load(currentURL)
    }

    private var started = false


    ///
    func load(_ raw: String) {
        guard !profileRetired else { return }
        let address = WebAddress.split(raw)
        let normalized = address.url
        guard normalized != WebAddress.blank, let url = URL(string: normalized) else { return }
        seed(address.credential, for: url)
        contentProcessStopped = false
        failure = nil
        if engine.usesChromiumAPI {
            if let chromiumView {
                if chromiumDiscarded {
                    chromiumDiscarded = false
                    chromiumView.restorePage(normalized)
                } else {
                    chromiumView.loadURL(normalized)
                }
            } else {
                attachChromium(url: normalized)
            }
            return
        }
    }

    func commitAddress() {
        onManualNavigation?()
        load(address)
    }

    func goBack() {
        onManualNavigation?()
        chromiumView?.goBack()
    }

    func goForward() {
        onManualNavigation?()
        chromiumView?.goForward()
    }

    func reloadOrStop() {
        onManualNavigation?()
        if isLoading {
            chromiumView?.stopLoading()
        } else if contentProcessStopped {
            Self.logger.notice(
                "User reloading stopped web content process; session=\(self.sessionID, privacy: .public)"
            )
            load(currentURL)
        } else if currentURL == WebAddress.blank {
            commitAddress()
        } else if isDiscarded {
            restore()
        } else {
            chromiumView?.reload()
        }
    }

    ///
    func openInDefaultBrowser() {
        guard let url = URL(string: currentURL), currentURL != WebAddress.blank else { return }
        NSWorkspace.shared.open(url)
    }


    enum DeveloperToolsPlacement: String {
        case embedded
        case detached
    }

    private static let developerToolsPlacementKey = "webDeveloperToolsPlacement"

    private var preferredDeveloperToolsPlacement: DeveloperToolsPlacement {
        get {
            guard let raw = UserDefaults.standard.string(
                forKey: Self.developerToolsPlacementKey
            ) else { return .embedded }
            return DeveloperToolsPlacement(rawValue: raw) ?? .embedded
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.developerToolsPlacementKey)
        }
    }

    ///
    ///
    @discardableResult
    func showDeveloperTools() -> Bool {
        showDeveloperTools(placement: preferredDeveloperToolsPlacement, remember: false)
    }

    @discardableResult
    func showDeveloperTools(
        placement requestedPlacement: DeveloperToolsPlacement,
        remember: Bool = true
    ) -> Bool {
        guard let chromiumView, chromiumView.hasBrowser, chromiumView.window != nil else { return false }
        if remember { preferredDeveloperToolsPlacement = requestedPlacement }
        if requestedPlacement == .embedded, developerToolsCanEmbed {
            chromiumView.showDevToolsEmbedded()
        } else {
            chromiumView.showDevToolsDetached()
        }
        return true
    }

    var developerToolsVisible: Bool {
        chromiumView?.hasDevTools ?? false
    }

    var developerToolsWindow: NSWindow? {
        chromiumView?.devToolsWindow
    }

    var developerToolsDetachedWindow: NSWindow? {
        guard let inspectorWindow = developerToolsWindow,
              let hostWindow = hostedView?.window,
              inspectorWindow !== hostWindow
        else { return nil }
        return inspectorWindow
    }

    var developerToolsEmbedded: Bool {
        chromiumView?.devToolsEmbedded ?? false
    }

    var developerToolsCanEmbed: Bool {
        guard let container = developerToolsContainer, !container.bounds.isEmpty else {
            return false
        }
        let minimum = CTXChromiumView.devToolsMinimumSize
        return container.bounds.width >= minimum.width && container.bounds.height >= minimum.height
    }

    var developerToolsAttachmentFrame: NSRect? {
        chromiumView?.pageFrame
    }

    var developerToolsContainerBounds: NSRect? {
        developerToolsContainer?.bounds
    }

    private var developerToolsContainer: WebViewContainer? {
        var ancestor = hostedView?.superview
        while let view = ancestor {
            if let container = view as? WebViewContainer { return container }
            ancestor = view.superview
        }
        return nil
    }

    func closeDeveloperTools() {
        chromiumView?.closeDevTools()
    }


    func touch(_ now: Date = Date()) { lastActive = now }

    ///
    ///
    func discard() {
        guard let chromiumView else { return }
        discardChromium(chromiumView)
    }

    /// Permanently retire a replaced identity host, including queued callbacks.
    /// In-flight automation can retain this pane after the Model removes it.
    func retireForProfileChange() {
        profileRetired = true
        onNavigate = nil
        onTitle = nil
        onLoadingChanged = nil
        onFaviconCandidates = nil
        onOpenNewWindow = nil
        onEngineMismatch = nil
        preferredEngine = nil
        if authPrompt != nil || !authHandlers.isEmpty { cancelAuth() }
        clearFormState()
        pending = PendingUpdate()
        webViewGeneration += 1
        chromiumView?.delegate = nil
        chromiumView?.stopLoading()
        chromiumView?.closeBrowser()
        chromiumView?.removeFromSuperview()
        chromiumView = nil
        chromiumDiscarded = true
        autoPictureInPicture.pageChanged()
    }

    func restore(reload: Bool = true) {
        guard !profileRetired else { return }
        guard NativeProfileJarLifecycle.permits(profile) else {failure=L10n.tr("Cleanup of the previous browser profile is unconfirmed. Try again later.");return}
        guard isDiscarded else { return }
        if let chromiumView, chromiumDiscarded {
            chromiumDiscarded = false
            webViewGeneration += 1
            touch()
            if reload { chromiumView.restorePage(currentURL) }
            return
        }
        attachChromium(url: reload ? currentURL : WebAddress.blank)
    }

    func isPlayingMedia() async -> Bool {
        if autoPictureInPicture.isActive || autoPictureInPicture.hasCandidate { return true }
        let script = """
        Array.prototype.some.call(
            document.querySelectorAll('video, audio'),
            function (m) { return !m.paused && !m.ended && m.currentTime > 0; }
        )
        """
        guard let chromiumView, chromiumView.hasBrowser else { return false }
        return await withCheckedContinuation { continuation in
            chromiumView.evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.boolValue ?? false)
            }
        }
    }

    func selectedText() async -> String {
        let script = "String(window.getSelection ? window.getSelection() : '').slice(0, 12000)"
        guard let chromiumView, chromiumView.hasBrowser else { return "" }
        return await withCheckedContinuation { continuation in
            chromiumView.evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: result as? String ?? "")
            }
        }
    }


    private static func makeChromiumView(profile: String?, url: String, engine _: WebEngine) -> CTXChromiumView? {
        guard NativeProfileJarLifecycle.permits(profile) else {return nil}
        let view = CTXChromiumView(
            frame: .zero,
            cachePath: WebEngine.chromiumCachePath(profile: profile),
            initialURL: url
        )
        view.addBinding(WebFormScript.messageName, inWorld: WebFormScript.world)
        view.addUserScript(WebFormScript.source, inWorld: WebFormScript.world)
        view.addBinding(WebVideoScript.messageName, inWorld: WebVideoScript.world)
        view.addUserScript(WebVideoScript.source, inWorld: WebVideoScript.world)
        return view
    }

    private func attachChromium(url: String) {
        guard let view = Self.makeChromiumView(profile: profile, url: url, engine: engine) else {return}
        view.delegate = self
        webViewGeneration += 1
        chromiumView = view
        autoPictureInPicture.pageChanged()
        touch()
    }

    ///
    ///
    private func discardChromium(_ view: CTXChromiumView) {
        guard !chromiumDiscarded else { return }
        if authPrompt != nil || !authHandlers.isEmpty { cancelAuth() }
        clearFormState()
        let generation = webViewGeneration
        view.discardPageKeepingHistory { [weak self] discarded in
            guard let self, generation == webViewGeneration, chromiumView === view else { return }
            if discarded {
                chromiumDiscarded = true
                autoPictureInPicture.pageChanged()
                Self.logger.notice(
                    "Discarded idle web pane (chromium, history kept); session=\(self.sessionID, privacy: .public)"
                )
            } else {
                Self.logger.notice(
                    "Web pane refused discard (beforeunload); session=\(self.sessionID, privacy: .public)"
                )
            }
        }
    }

    ///
    private var chromiumAutoAnswered: (key: WebCredentialKey, at: Date)? {
        get { chromiumAutoAnsweredStorage }
        set { chromiumAutoAnsweredStorage = newValue }
    }


    ///
    private func seed(_ credential: WebCredential?, for url: URL) {
        guard let credential, let host = url.host else {
            seeded = nil
            return
        }
        let scheme = (url.scheme ?? "https").lowercased()
        seeded = (scheme, host.lowercased(), url.port ?? Self.defaultPort(scheme), credential)
    }

    private static func defaultPort(_ scheme: String) -> Int {
        scheme == "http" ? 80 : 443
    }

    private func authKey(for space: URLProtectionSpace) -> WebCredentialKey {
        WebCredentialKey(
            profile: profile,
            scheme: space.protocol ?? (space.port == 80 ? "http" : "https"),
            host: space.host,
            port: space.port,
            realm: space.realm
        )
    }

    private func takeSeeded(matching key: WebCredentialKey) -> WebCredential? {
        guard let seeded, seeded.scheme == key.scheme, seeded.host == key.host,
              seeded.port == key.port
        else { return nil }
        self.seeded = nil
        return seeded.credential
    }

    func submitAuth() {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let prompt = authPrompt else { return }
        let credential = WebCredential(user: authUser, password: authPassword)
        pendingSave = authRemember && !credentials.isEphemeral
            ? (prompt.key, credential) : nil
        authPrompt = nil
        authPassword = ""
        answerAll(.useCredential, URLCredential(
            user: credential.user, password: credential.password, persistence: .forSession
        ))
    }

    func cancelAuth() {
        authPrompt = nil
        authUser = ""
        authPassword = ""
        pendingSave = nil
        answerAll(.cancelAuthenticationChallenge, nil)
    }

    ///
    func abandonAuthIfDismissed() {
        guard authPrompt == nil, !authHandlers.isEmpty else { return }
        answerAll(.cancelAuthenticationChallenge, nil)
    }

    private func answerAll(
        _ disposition: URLSession.AuthChallengeDisposition, _ credential: URLCredential?
    ) {
        let handlers = authHandlers
        authHandlers = []
        for reply in handlers { reply(disposition, credential) }
    }

    private func answer(
        _ credential: WebCredential, remember: Bool, key: WebCredentialKey, to reply: AuthReply
    ) {
        pendingSave = remember ? (key, credential) : nil
        reply(.useCredential, URLCredential(
            user: credential.user, password: credential.password, persistence: .forSession
        ))
    }

    private func ask(for key: WebCredentialKey, retry: Bool, reply: @escaping AuthReply) {
        guard NativeProfileJarLifecycle.permits(profile) else {reply(.cancelAuthenticationChallenge,nil);return}
        if let showing = authPrompt {
            if showing.key == key {
                authHandlers.append(reply)
            } else {
                reply(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        authHandlers.append(reply)
        authUser = credentials.credential(for: key)?.user ?? ""
        authPassword = ""
        authRemember = !credentials.isEphemeral
        authPrompt = AuthPrompt(key: key, retry: retry)
    }

    private func commitPendingSave() {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let save = pendingSave else { return }
        pendingSave = nil
        credentials.save(save.credential, for: save.key)
    }


    ///
    func receiveForm(_ message: WebFormMessage, origin: WebFormOrigin, frame: WebFormFrame) {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        let site = origin.site(profile: profile)
        switch message.op {
        case "scan":
            guard message.present == true else { return }
            autofillIfUnambiguous(site: site, origin: origin, frame: frame, user: message.user)
        case "focus":
            showPicker(site: site, origin: origin, frame: frame, user: message.user, anchor: message.rect?.cgRect)
        case "submit":
            guard let user = message.user, let password = message.password, !user.isEmpty else {
                return
            }
            pendingForm = (site, WebCredential(user: user, password: password))
            if engine.usesChromiumAPI, !isLoading, let end = chromiumLastLoadEnd,
               Date().timeIntervalSince(end) < 2
            {
                resolveFormAfterNavigation()
            }
        case "gone":
            askToSaveForm()
        default:
            break
        }
    }

    ///
    private func autofillIfUnambiguous(
        site: WebFormSite, origin: WebFormOrigin, frame: WebFormFrame, user: String?
    ) {
        guard origin.canFill(mainFrame: mainFrameURL) else { return }
        let saved = formCandidates(site: site, user: user)
        guard saved.count == 1, let only = saved.first else { return }
        fill(only, into: frame, automatic: true)
    }

    private func formCandidates(site: WebFormSite, user: String?) -> [WebCredential] {
        guard NativeProfileJarLifecycle.permits(profile) else {return []}
        let saved = credentials.formCredentials(for: site)
        guard let user, !user.isEmpty else { return saved }
        return saved.filter { $0.user == user }
    }

    private func fill(_ credential: WebCredential, into frame: WebFormFrame?, automatic: Bool = false) {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let user = Self.jsString(credential.user),
              let password = Self.jsString(credential.password)
        else { return }
        let script = "window.__ctxForms && window.__ctxForms.fill(\(user), \(password), \(automatic))"
        if let chromiumView {
            guard let lease=NativeProfileJarLifecycle.beginSensitiveIO(profile:profile,client:chromiumView) else {return}
            let report: (Any?, (any Error)?) -> Void = { _, error in
                NativeProfileJarLifecycle.finishSensitiveIO(lease)
                if let error {
                    Self.logger.notice("表单自动填充没成：\(error.localizedDescription, privacy: .public)")
                }
            }
            if case let .chromium(contextID?) = frame {
                chromiumView.evaluateJavaScript(script, inContext: contextID, completion: report)
            } else {
                chromiumView.evaluateJavaScript(script, inWorld: WebFormScript.world, completion: report)
            }
            return
        }
    }

    ///
    private static func jsString(_ value: String) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func showPicker(
        site: WebFormSite, origin: WebFormOrigin, frame: WebFormFrame, user: String?, anchor: CGRect?
    ) {
        guard origin.canFill(mainFrame: mainFrameURL), let anchor else { return }
        let saved = formCandidates(site: site, user: user)
        guard saved.count > 1 else { return }
        formPicker = FormPicker(site: site, anchor: anchor, candidates: saved, frame: frame)
    }

    func chooseFormCredential(_ credential: WebCredential) {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let picker = formPicker else { return }
        formPicker = nil
        fill(credential, into: picker.frame)
    }

    func dismissFormPicker() { formPicker = nil }

    ///
    private func resolveFormAfterNavigation() {
        guard pendingForm != nil else { return }
        let script = "window.__ctxForms ? window.__ctxForms.hasLogin() : false"
        guard let chromiumView else { return }
        chromiumView.evaluateJavaScript(script, inWorld: WebFormScript.world) { [weak self] value, _ in
            guard let self else { return }
            let stillThere = (value as? NSNumber)?.boolValue ?? false
            if stillThere {
                pendingForm = nil
            } else {
                askToSaveForm()
            }
        }
    }

    private func askToSaveForm() {
        guard let pending = pendingForm else { return }
        pendingForm = nil
        guard !credentials.isFormBlocked(pending.site) else { return }
        let key = WebFormKey(site: pending.site, user: pending.credential.user)
        let existing = credentials.formCredential(for: key)
        guard existing != pending.credential else { return }
        formSave = FormSavePrompt(
            site: pending.site, credential: pending.credential, isUpdate: existing != nil
        )
    }

    func saveForm() {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let prompt = formSave else { return }
        formSave = nil
        credentials.saveForm(prompt.credential, for: prompt.site)
    }

    func dismissFormSave() { formSave = nil }

    ///
    private func clearFormState() {
        formPicker = nil
        formSave = nil
        pendingForm = nil
    }

    func neverSaveForm() {
        guard NativeProfileJarLifecycle.permits(profile) else {return}
        guard let prompt = formSave else { return }
        formSave = nil
        credentials.blockForm(prompt.site)
    }


    ///
    private func enqueue(_ mutate: (inout PendingUpdate) -> Void) {
        mutate(&pending)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingUpdates()
        }
    }

    private func flushPendingUpdates() {
        flushScheduled = false
        let update = pending
        pending = PendingUpdate()
        guard !update.isEmpty else { return }

        if update.contentProcessStopped {
            stopContentProcess()
            return
        }

        if case let .changed(title) = update.title,
           !hasReportedTitle || title != lastReportedTitle
        {
            hasReportedTitle = true
            lastReportedTitle = title
            onTitle?(title)
        }
        if case let .changed(url) = update.url {
            if currentURL != url {
                currentURL = url
                address = WebAddress.forDisplay(url)
                onNavigate?(url)
            } else if address.isEmpty {
                address = WebAddress.forDisplay(url)
            }
        }
        if case let .changed(message) = update.failure { failure = message }
        if case let .changed(value) = update.loading { setLoading(value) }
        if update.syncNavigationState, let chromiumView {
            canGoBack = chromiumView.canGoBack
            canGoForward = chromiumView.canGoForward
        }

        if !pending.isEmpty, !flushScheduled {
            enqueue { _ in }
        }
    }

    private func setLoading(_ value: Bool) {
        guard isLoading != value else { return }
        isLoading = value
        onLoadingChanged?(value)
    }

    private func stopContentProcess() {
        guard !contentProcessStopped else { return }
        Self.logger.error(
            "Web content process terminated; isolated to session=\(self.sessionID, privacy: .public)"
        )
        contentProcessStopped = true
        failure = L10n.tr("The web process for this tab stopped. Click Reload to open the page again.")
        if authPrompt != nil || !authHandlers.isEmpty { cancelAuth() }
        clearFormState()
        setLoading(false)
        canGoBack = false
        canGoForward = false

        chromiumView?.delegate = nil
        chromiumView?.closeBrowser()
        chromiumView?.removeFromSuperview()
        chromiumDiscarded = false
        attachChromium(url: WebAddress.blank)
    }

    private func allowsNavigation(to url: String) -> Bool {
        guard let wanted = preferredEngine?(url), wanted != engine else { return true }
        Self.logger.notice(
            "Navigation wants \(wanted.label, privacy: .public); session=\(self.sessionID, privacy: .public)"
        )
        onEngineMismatch?(url)
        return false
    }


    private static let nullUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    static func forget(profile: String, forgetCredentials: Bool = true, then done: (@Sendable ((any Error)?) -> Void)? = nil) {
        guard let id = UUID(uuidString: profile), id != nullUUID else {
            done?(nil)
            return
        }
        if forgetCredentials { WebCredentialVault.shared.forget(profile: profile) }
        if let cache = WebEngine.chromiumCachePath(profile: profile) {
            CTXChromium.forgetCache(cache) {
                Task { @MainActor in
                    done?(nil)
                }
            }
        } else {
            done?(nil)
        }
    }

    /// Finite definition deletion retires loaded clients, without claiming the
    /// original Native CEF backend/IDB/SW is empty. The durable raw jar fence is
    /// retained after completion; no cookie/cache clear or keeper resume here.
    func retireForDeferredProfileDeletion() async throws {
        guard !profileCleanupSensitive else {throw CocoaError(.fileLocking)}
        if let view=chromiumView {
            guard engine == .chromium else {throw CocoaError(.featureUnsupported)}
            let confirmed:Bool=await withCheckedContinuation {continuation in
                view.closeCEFBrowser {confirmed in continuation.resume(returning:confirmed)}
            }
            guard confirmed else {throw CocoaError(.fileWriteUnknown)}
            chromiumView=nil;chromiumDiscarded=false;webViewGeneration += 1
        } else {discard()}
    }

    ///
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

}

private let webProfileLogger = Logger(subsystem: "com.usetexo.app", category: "WebPane")


extension WebPane: CTXChromiumViewDelegate {
    func chromiumView(_ source: CTXChromiumView, didChangeTitle title: String) {
        guard source === chromiumView else { return }
        enqueue { $0.title = .changed(title.isEmpty ? nil : title) }
    }

    func chromiumView(_ source: CTXChromiumView, didChangeAddress url: String) {
        guard source === chromiumView else { return }
        enqueue { $0.url = .changed(url) }
    }

    func chromiumView(
        _ source: CTXChromiumView, loadingStateChanged isLoading: Bool, canGoBack _: Bool, canGoForward _: Bool
    ) {
        guard source === chromiumView else { return }
        enqueue {
            $0.loading = .changed(isLoading)
            $0.syncNavigationState = true
        }
    }

    func chromiumView(_ source: CTXChromiumView, didStartLoadingMainFrame _: String) {
        guard source === chromiumView else { return }
        formPicker = nil
        autoPictureInPicture.pageChanged()
        enqueue { $0.failure = .changed(nil) }
    }

    func chromiumView(_ source: CTXChromiumView, didFinishLoadingMainFrame _: String, status: Int) {
        guard source === chromiumView else { return }
        if status < 400 {
            commitPendingSave()
        } else {
            pendingSave = nil
        }
        chromiumLastLoadEnd = Date()
        resolveFormAfterNavigation()
        enqueue { $0.syncNavigationState = true }
    }

    func chromiumView(_ source: CTXChromiumView, didFailLoading _: String, code: Int, text: String) {
        guard source === chromiumView else { return }
        guard code != -3 else { return }
        Self.logger.error(
            "Navigation failed (chromium); session=\(self.sessionID, privacy: .public) code=\(code)"
        )
        enqueue {
            $0.loading = .changed(false)
            $0.syncNavigationState = true
            $0.failure = .changed(text.isEmpty ? L10n.tr("Load failed (%lld)", code) : "\(text)（\(code)）")
        }
    }

    func chromiumView(_ source: CTXChromiumView, didChangeFaviconURLs urls: [String]) {
        guard source === chromiumView else { return }
        let candidates = urls.map { FaviconCandidate(href: $0, rel: "icon", sizes: "", type: "") }
        onFaviconCandidates?(candidates, source.currentURL)
    }

    func chromiumView(_ source: CTXChromiumView, requestsNewWindow url: String) {
        guard source === chromiumView else { return }
        onOpenNewWindow?(url)
    }

    func chromiumView(_ source: CTXChromiumView, renderProcessTerminated _: Int) {
        guard source === chromiumView else { return }
        autoPictureInPicture.pageChanged()
        enqueue { $0.contentProcessStopped = true }
    }

    func chromiumView(
        _ source: CTXChromiumView,
        authChallengeForHost host: String, port: Int, originURL: String, realm: String,
        scheme _: String, isProxy: Bool, callback: CTXChromiumAuthCallback
    ) -> Bool {
        guard NativeProfileJarLifecycle.permits(profile) else {callback.cancel();return true}
        guard source === chromiumView, !isProxy else { return false }
        let urlScheme = URL(string: originURL)?.scheme?.lowercased() ?? (port == 80 ? "http" : "https")
        let key = WebCredentialKey(profile: profile, scheme: urlScheme, host: host, port: port, realm: realm)
        let reply: AuthReply = { disposition, credential in
            if disposition == .useCredential, let credential, let user = credential.user {
                callback.resume(withUser: user, password: credential.password ?? "")
            } else {
                callback.cancel()
            }
        }
        if let last = chromiumAutoAnswered, last.key == key, Date().timeIntervalSince(last.at) < 30 {
            chromiumAutoAnswered = nil
            pendingSave = nil
            Self.logger.notice(
                "网页登录被拒，改为询问；session=\(self.sessionID, privacy: .public) host=\(key.host, privacy: .public)"
            )
            ask(for: key, retry: true, reply: reply)
            return true
        }
        if let fromAddress = takeSeeded(matching: key) {
            chromiumAutoAnswered = (key, Date())
            answer(fromAddress, remember: false, key: key, to: reply)
            return true
        }
        if let saved = credentials.credential(for: key) {
            chromiumAutoAnswered = (key, Date())
            answer(saved, remember: false, key: key, to: reply)
            return true
        }
        ask(for: key, retry: false, reply: reply)
        return true
    }

    func chromiumView(_ source: CTXChromiumView, shouldDownload download: CTXChromiumDownload) {
        guard source === chromiumView else {
            download.cancel()
            return
        }
        downloads.adopt(download, from: sessionID,origin:downloadSourceIdentity)
    }

    func chromiumView(_: CTXChromiumView, downloadUpdated download: CTXChromiumDownload) {
        downloads.update(download)
    }

    func chromiumView(
        _ source: CTXChromiumView, binding name: String, payload: String, origin: String,
        isMainFrame: Bool, contextID: Int
    ) {
        guard source === chromiumView, let data = payload.data(using: .utf8) else { return }
        switch name {
        case WebVideoScript.messageName:
            guard let message = try? JSONDecoder().decode(WebVideoMessage.self, from: data) else { return }
            autoPictureInPicture.receive(message, context: contextID)
        case WebFormScript.messageName:
            guard let decoded = try? JSONDecoder().decode(WebFormMessage.self, from: data),
                  let formOrigin = WebFormOrigin(chromiumOrigin: origin, isMainFrame: isMainFrame)
            else { return }
            receiveForm(decoded, origin: formOrigin, frame: .chromium(contextID: contextID))
        default:
            break
        }
    }

    func chromiumView(_ source: CTXChromiumView, fullscreenModeChanged fullscreen: Bool) {
        guard source === chromiumView else { return }
        chromiumFullscreen = fullscreen
    }

    func chromiumView(_ source: CTXChromiumView, shouldStartNavigationTo url: String, isRedirect _: Bool) -> Bool {
        guard source === chromiumView else { return true }
        return allowsNavigation(to: url)
    }
}


struct WebPaneView: View {
    @ObservedObject var pane: WebPane
    ///
    var focusRequest: Int = 0
    ///
    var profileName: String? = nil
    var engineLabel: String? = nil
    ///
    ///
    var isVisible: Bool = true
    ///
    var isFocused: Bool = true
    ///
    var onCloseColumn: (() -> Void)? = nil
    ///
    ///
    var showsToolbar: Bool = true
    var sessionMenu: WebSessionMenu? = nil

    var addressFocusRequest: Int = 0
    /// Optional per-tab identity selection; other web surfaces keep their existing badge.
    var profiles: [WebProfile] = []
    var onSelectProfile: ((String?) -> Void)? = nil
    var onCreateProfile: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 0) {
            if showsToolbar {
                WebDownloadsControl(downloads: pane.downloads, isActive: isVisible, source: self)
            }
            ZStack(alignment: .top) {
                if let webView = pane.hostedView {
                    WebViewRepresentable(webView: webView, visible: isVisible)
                        .id(ObjectIdentifier(webView))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    AppTheme.canvas
                }
                if let prompt = pane.formSave, isVisible {
                    WebFormSaveBar(pane: pane, prompt: prompt)
                        .padding(DesignTokens.Space.treeIndent)
                }
                if let failure = pane.failure {
                    HStack(spacing: 8) {
                        Label(failure, systemImage: "exclamationmark.triangle")
                        if pane.contentProcessStopped {
                            Button(L10n.tr("Reload")) { pane.reloadOrStop() }
                                .buttonStyle(.borderless)
                        }
                    }
                        .font(.system(size: MacType.secondary))
                        .padding(8)
                        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                        .padding(DesignTokens.Space.treeIndent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if let picker = pane.formPicker, isVisible {
                    WebFormPickerList(pane: pane, picker: picker)
                        .offset(x: picker.anchor.minX, y: picker.anchor.maxY + 2)
                }
            }
        }
        .onAppear { pane.autoPictureInPicture.setShown(isVisible) }
        .onChange(of: isVisible) { _, visible in pane.autoPictureInPicture.setShown(visible) }
        //
        //
        .sheet(
            item: Binding(
                get: { isVisible ? pane.authPrompt : nil },
                set: { pane.authPrompt = $0 }
            )
        ) { prompt in
            WebAuthSheet(pane: pane, prompt: prompt, profileName: profileName)
        }
    }

    func profileMenu() -> NSMenu {
        let menu = TexoMenu.make()
        let current = pane.profile ?? WebProfile.defaultToken
        if onCreateProfile != nil { menu.addSection("Profile") }
        menu.addActionItem(title: AppSettings.defaultWebProfileName, checked: current == WebProfile.defaultToken) {
            onSelectProfile?(nil)
        }
        for profile in profiles {
            menu.addActionItem(title: profile.name, checked: current == profile.token) {
                onSelectProfile?(profile.token)
            }
        }
        if let onCreateProfile {
            menu.addSection("Add")
            menu.addActionItem(title: "New Profile…") { onCreateProfile() }
        }
        return menu
    }
}

///
///
struct WebAuthSheet: View {
    @ObservedObject var pane: WebPane
    let prompt: WebPane.AuthPrompt
    var profileName: String?

    @FocusState private var focus: Field?

    private enum Field { case user, password }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
            header
            fields
            if prompt.insecure { insecureWarning }
            Toggle(L10n.tr("Remember password"), isOn: $pane.authRemember)
                .toggleStyle(.checkbox)
                .font(.system(size: MacType.secondary))
            buttons
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focus = pane.authUser.isEmpty ? .user : .password }
        .onDisappear { pane.abandonAuthIfDismissed() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Text(L10n.tr("%@ requires sign-in", prompt.host))
                .font(.system(size: MacType.body, weight: .semibold))
                .foregroundStyle(AppTheme.text)
            if !prompt.realm.isEmpty {
                Text(L10n.tr("Realm: %@", prompt.realm))
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
            }
            if let profileName {
                Text(L10n.tr("Sign in with browser profile “%@”", profileName))
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
            }
            if prompt.retry {
                Text(L10n.tr("Incorrect account or password. Try again."))
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.stateFailed)
            }
        }
    }

    private var fields: some View {
        VStack(spacing: 8) {
            TextField("Account", text: $pane.authUser)
                .textContentType(.username)
                .focused($focus, equals: .user)
                .onSubmit { focus = .password }
            SecureField("Passwords", text: $pane.authPassword)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .onSubmit { pane.submitAuth() }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var insecureWarning: some View {
        Label(
            L10n.tr("This connection is unencrypted. Your password will be sent in plain text."),
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.system(size: MacType.caption))
        .foregroundStyle(AppTheme.stateWaiting)
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Cancel") { pane.cancelAuth() }
                .keyboardShortcut(.cancelAction)
            Button("Sign In") { pane.submitAuth() }
                .keyboardShortcut(.defaultAction)
                .disabled(pane.authUser.isEmpty)
        }
    }
}

///
///
///
struct WebFormSaveBar: View {
    @ObservedObject var pane: WebPane
    let prompt: WebPane.FormSavePrompt

    var body: some View {
        HStack(spacing: DesignTokens.Space.small) {
            Image(systemName: "key.fill")
                .foregroundStyle(AppTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.system(size: MacType.secondary, weight: .medium))
                    .foregroundStyle(AppTheme.text)
                if prompt.insecure {
                    Text(L10n.tr("This site sends passwords in plain text."))
                        .font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.stateWaiting)
                }
            }
            Spacer(minLength: 12)
            Button(prompt.isUpdate ? "Update" : L10n.tr("Save")) { pane.saveForm() }
                .keyboardShortcut(.defaultAction)
            Button(L10n.tr("Don’t save")) { pane.dismissFormSave() }
            Button("Never Save") { pane.neverSaveForm() }
                .help(L10n.tr("Stop asking for this site. You can change this in Web Passwords settings."))
        }
        .font(.system(size: MacType.secondary))
        .padding(.horizontal, 12)
        .padding(.vertical, DesignTokens.Space.small)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
        .overlay(RoundedRectangle(cornerRadius: MacRadius.large).stroke(AppTheme.hairline, lineWidth: 1))
        .frame(maxWidth: 560)
    }

    private var headline: String {
        prompt.isUpdate
            ? L10n.tr("Update the password for %@ on %@?", prompt.user, prompt.host)
            : L10n.tr("Save the password for %@ on %@?", prompt.user, prompt.host)
    }
}

///
struct WebFormPickerList: View {
    @ObservedObject var pane: WebPane
    let picker: WebPane.FormPicker

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(picker.candidates.enumerated()), id: \.offset) { _, candidate in
                Button {
                    pane.chooseFormCredential(candidate)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle")
                            .foregroundStyle(AppTheme.mutedText)
                        Text(candidate.user)
                            .font(.system(size: MacType.secondary))
                            .foregroundStyle(AppTheme.text)
                        Spacer(minLength: 20)
                    }
                    .contentShape(Rectangle())
                    .padding(.horizontal, DesignTokens.Space.treeIndent)
                    .frame(height: 28)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(minWidth: 180)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: MacRadius.medium).stroke(AppTheme.hairline, lineWidth: 1))
        .shadow(MacElevation.raised)
        .fixedSize()
        .onExitCommand { pane.dismissFormPicker() }
    }
}

///
///
///
///
///
@MainActor
enum WebViewHost {
    ///
    ///
    static func adopt(_ webView: NSView, into container: NSView) {
        guard !container.bounds.isEmpty else { return }
        guard webView.superview !== container else {
            if webView.frame != container.bounds { webView.frame = container.bounds }
            return
        }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }

    static func release(_ webView: NSView, from container: NSView) {
        guard webView.superview === container else { return }
        webView.removeFromSuperview()
    }
}

///
///
@MainActor
final class WebViewContainer: NSView {
    let inspectedView = NSView(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = true
        inspectedView.autoresizingMask = [.width, .height]
        inspectedView.frame = bounds
        addSubview(inspectedView)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        autoresizesSubviews = true
        inspectedView.autoresizingMask = [.width, .height]
        inspectedView.frame = bounds
        addSubview(inspectedView)
    }

    var hosted: NSView? {
        didSet {
            guard hosted !== oldValue else { return }
            if let oldValue {
                WebViewHost.release(oldValue, from: inspectedView)
            }
            needsLayout = true
        }
    }

    var showsContent: Bool = true {
        didSet {
            guard showsContent != oldValue else { return }
            applyVisibility()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if let hosted {
            WebViewHost.adopt(hosted, into: inspectedView)
        }
        applyVisibility()
    }

    private func applyVisibility() {
        guard let hosted, hosted.superview === inspectedView else { return }
        for child in subviews { child.isHidden = !showsContent }
    }
}

///
///
private struct WebViewRepresentable: NSViewRepresentable {
    let webView: NSView
    let visible: Bool

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> WebViewContainer {
        let container = WebViewContainer(frame: .zero)
        container.showsContent = visible
        container.hosted = webView
        return container
    }

    func updateNSView(_ container: WebViewContainer, context _: NSViewRepresentableContext<Self>) {
        container.hosted = webView
        container.showsContent = visible
        container.layoutSubtreeIfNeeded()
    }
}
