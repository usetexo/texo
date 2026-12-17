import AppKit
import TexoCore

@MainActor
private enum BrowserEnvironmentDirect {
    static func snapshot(sessionID: String, model: WorkspaceModel) -> BrowserEnvironmentSnapshot {
        let store = model.browserEnvironments
        let session = model.session(withID: sessionID)
        let source = store.environment(forSession: sessionID)
        let bound = store.bound(to: sessionID, created: session?.createdAt)
        let isWeb: Bool = {
            if case .web = session?.kind { return true }
            return false
        }()
        let environment = source ?? bound
        let lease = environment.flatMap { store.leases[$0.id] }.flatMap {
            $0.expiresMS > Date().timeIntervalSince1970 * 1000 ? $0 : nil
        }
        return BrowserEnvironmentSnapshot(
            source: source,
            bound: bound,
            environments: isWeb ? [] : store.catalog.environments,
            sourceName: session?.displayName ?? "",
            isWeb: isWeb,
            canRegister: isWeb && session?.usesRemoteBrowser == false,
            paused: environment.map { store.isPaused($0.id) } ?? false,
            leaseActor: lease?.actor,
            leaseExpires: lease?.expiresMS,
            loadError: store.loadError,
            persistenceError: store.persistenceError
        )
    }

    static func instructions(sessionID: String, model: WorkspaceModel, bound: BrowserEnvironmentStore.Environment) -> String {
        let ctx = model.session(withID: sessionID)?.origin == nil ? "texo" : "texo --remote \(MachineIdentity.relayName())"
        return "任务 \(sessionID) 已绑定浏览器宿主 \(MachineIdentity.relayName()) 上的环境 \(bound.id)。每次调用先固定一个 UUID，使用 \(ctx) browser --request-id <UUID> environment acquire --environment \(bound.id) --actor \(sessionID) 申请操作，取得 lease.token；observe/act/wait/navigate 使用 --environment、--actor、--lease，动作继续携带 tab 和 snapshot。结束后 environment release。先观察原页面确认登录与目标账号；暂停或结果未知时停止；只用 \(ctx) browser environment query --request <原UUID> --environment \(bound.id) --actor \(sessionID) 查询原请求，不重复 acquire 或 act。authority_current=false 仅为历史回执，需重新入场取得新授权。不要使用另一个浏览器身份代替。远端名称须以调用机器的 texo remote ls 核对。"
    }
}

@MainActor
final class NativeBrowserEnvironmentButton: NSView {
    private(set) var canTakeOver = false
    private var expiry: Task<Void, Never>?
    private var deadline: Double?
    private let currentSessionID: String
    private weak var currentModel: WorkspaceModel?
    var windowState: WindowState?
    private let button = NativeCustomButton(frame: .zero)
    private(set) weak var popover: NSPopover?
    override var isFlipped: Bool { true }

    init(sessionID: String, model: WorkspaceModel) {
        self.currentSessionID = sessionID
        self.currentModel = model
        super.init(frame: .zero)

        button.shapeStyle = .circle
        button.hoverFill = NSColor(AppTheme.surfaceHover)
        button.iconImage = NativePanePalette.symbol("hand.raised.fill", size: MacType.list, weight: .medium)
        button.iconTint = NativePanePalette.accent
        button.identifier = NSUserInterfaceItemIdentifier("browser-takeover")
        button.setAccessibilityIdentifier("browser-takeover")
        button.onTap = { [weak self] in self?.takeOver() }
        addSubview(button)
        model.browserEnvironments.observeDirectly(self) { [weak self] in self?.refresh() }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { expiry?.cancel() }

    private func refresh() {
        guard let store = currentModel?.browserEnvironments else { return }
        let source = store.environment(forSession: currentSessionID)
        let now = Date().timeIntervalSince1970 * 1000
        let id = source.flatMap { store.isPaused($0.id) ? nil : $0.id }
        let until = id.flatMap { store.leases[$0]?.expiresMS }.flatMap { $0 > now ? $0 : nil }
        if deadline != until {
            deadline = until
            expiry?.cancel()
            expiry = nil
            if let until {
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(until - now)) } catch { return }
                    self?.deadline = nil
                    self?.refresh()
                    (self?.popover?.contentViewController as? NativeBrowserEnvironmentPopoverController)?.rebuild()
                }
            }
        }
        let occupied = until != nil || id.map { store.inFlight.contains($0) } == true
        if occupied != canTakeOver {
            canTakeOver = occupied
            superview?.needsLayout = true
        }
        if occupied, let source {
            let label = L10n.tr("Agent is using “%@”. Click to take over.", source.name)
            button.toolTip = label
            button.accessibilityCustomLabel = label
        }
    }

    private func takeOver() {
        refresh()
        guard canTakeOver, let store = currentModel?.browserEnvironments,
              let source = store.environment(forSession: currentSessionID) else { return }
        do {
            try store.setPaused(true, environment: source.id)
        } catch {
            if popover?.isShown != true { (superview as? NativeWebToolbar)?.showBrowserEnvironment() }
        }
    }

    override func layout() {
        super.layout()
        button.frame = bounds
    }

    func togglePopover(from source: NSView) {
        if let existing = popover, existing.isShown {
            existing.performClose(nil)
            return
        }
        guard let model = currentModel else { return }
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NativeBrowserEnvironmentPopoverController(
            sessionID: currentSessionID,
            model: model,
            windowState: windowState,
            close: { [weak pop] in pop?.performClose(nil) }
        )
        vc.popover = pop
        pop.contentViewController = vc
        vc.loadViewIfNeeded()
        if vc.preferredContentSize.width > 0, vc.preferredContentSize.height > 0 {
            pop.contentSize = vc.preferredContentSize
        }
        pop.show(relativeTo: source.bounds, of: source, preferredEdge: .maxY)
        popover = pop
    }
}

@MainActor
private final class NativeBrowserEnvironmentPopoverController: NSViewController, NSTextFieldDelegate {
    weak var popover: NSPopover?
    private let sessionID: String
    private let model: WorkspaceModel
    private let windowState: WindowState?
    private let onClose: () -> Void
    private var nameText: String
    private var message: String?
    private var nameField: NSTextField?
    private var retainedTargets: [NativeMenuActionTarget] = []

    init(sessionID: String, model: WorkspaceModel, windowState: WindowState?, close: @escaping () -> Void) {
        self.sessionID = sessionID
        self.model = model
        self.windowState = windowState
        self.onClose = close
        let snap = BrowserEnvironmentDirect.snapshot(sessionID: sessionID, model: model)
        self.nameText = snap.source?.name ?? snap.sourceName
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = FlippedStackContainer(frame: .zero)
        rebuild()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        model.browserEnvironments.observeDirectly(self) { [weak self] in
            self?.rebuild()
        }
        rebuild()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        model.browserEnvironments.removeDirectObserver(self)
    }

    func controlTextDidChange(_ obj: Notification) {
        if let tf = obj.object as? NSTextField, tf === nameField {
            nameText = tf.stringValue
        }
    }

    private func runCommand(_ request: [String: Any]) {
        let result = model.handleBrowserEnvironmentCommand(request)
        message = (result["error"] as? [String: Any])?["message"] as? String
        rebuild()
    }

    @discardableResult
    private func runEdit(_ operation: () throws -> Void) -> Bool {
        defer { rebuild() }
        do {
            try operation()
            message = nil
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    private func takeOver(openSource: Bool, snap: BrowserEnvironmentSnapshot) -> Bool {
        guard let environment = snap.source ?? snap.bound else { return false }
        return runEdit {
            try model.browserEnvironments.setPaused(true, environment: environment.id)
            if openSource {
                guard let source = model.session(withID: environment.sessionID), !source.archived else {
                    throw BrowserEnvironmentStore.Failure("source_unavailable", "The original page is archived or offline; restore it first")
                }
                model.open(source, in: windowState ?? model.activeWindow)
            }
        }
    }

    private func addButton(_ title: String, x: CGFloat, y: CGFloat, enabled: Bool = true, action: @escaping () -> Void) -> NSButton {
        let target = NativeMenuActionTarget(action)
        retainedTargets.append(target)
        let btn = NSButton(title: title, target: target, action: #selector(NativeMenuActionTarget.invoke(_:)))
        btn.bezelStyle = .rounded
        btn.isEnabled = enabled
        btn.sizeToFit()
        btn.frame.origin = NSPoint(x: x, y: y)
        view.addSubview(btn)
        return btn
    }

    fileprivate func rebuild() {
        retainedTargets.removeAll()
        let focused = view.window?.firstResponder
        let keepName = nameField != nil && nameField?.currentEditor() === focused
        for sub in view.subviews {
            if keepName, let nf = nameField, nf.isDescendant(of: sub) { continue }
            sub.removeFromSuperview()
        }

        let snap = BrowserEnvironmentDirect.snapshot(sessionID: sessionID, model: model)
        let width: CGFloat = 330
        let pad: CGFloat = 16
        let innerW = width - pad * 2
        var y = pad

        let hdr = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 1)
        hdr.stringValue = L10n.tr("Browser Environment")
        hdr.sizeToFit()
        hdr.frame = NSRect(x: pad, y: y, width: innerW, height: 18)
        view.addSubview(hdr)
        y += 26

        if snap.isWeb {
            if let source = snap.source {
                let st = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.text, lines: 1)
                st.stringValue = snap.paused ? "Taken over by you" : "Allow Agents to Request Access"
                st.frame = NSRect(x: pad, y: y, width: innerW, height: 16)
                view.addSubview(st)
                y += 22

                if let actor = snap.leaseActor, let expires = snap.leaseExpires {
                    let lease = NativeSelectableTextView()
                    let lsz = lease.configure(
                        text: L10n.tr("Task holding this environment: %@ (until %@)", actor, Date(timeIntervalSince1970: expires / 1000).formatted(date: .omitted, time: .standard)),
                        size: 11, color: NativePanePalette.mutedText, width: innerW
                    )
                    lease.frame = NSRect(x: pad, y: y, width: innerW, height: ceil(lsz.height))
                    view.addSubview(lease)
                    y += ceil(lsz.height) + 8
                }

                let nf = ensureNameField()
                nf.frame = NSRect(x: pad, y: y, width: innerW, height: 24)
                if nf.superview !== view { view.addSubview(nf) }
                y += 32

                let saveB = addButton("Save Name", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    self.runCommand(["action": "environment_register", "session": self.sessionID, "name": self.nameText])
                }
                y += saveB.frame.height + 8

                let takeB = addButton("Take Over", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    _ = self.takeOver(openSource: false, snap: snap)
                }
                let srcID = source.id
                _ = addButton("Allow Agent Access", x: takeB.frame.maxX + 8, y: y, enabled: snap.paused) { [weak self] in
                    guard let self else { return }
                    _ = self.runEdit { try self.model.browserEnvironments.setPaused(false, environment: srcID) }
                }
                y += takeB.frame.height + 8

                let rmB = addButton("Remove Environment Registration", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    self.runCommand(["action": "environment_remove", "environment": srcID])
                }
                rmB.toolTip = "Removes the registration and task bindings; keeps the page, profile, and sign-in data"
                y += rmB.frame.height + 10
            } else {
                let nf = ensureNameField()
                nf.frame = NSRect(x: pad, y: y, width: innerW, height: 24)
                if nf.superview !== view { view.addSubview(nf) }
                y += 32

                let regB = addButton("Save This Page as an Environment", x: pad, y: y, enabled: snap.canRegister) { [weak self] in
                    guard let self else { return }
                    self.runCommand(["action": "environment_register", "session": self.sessionID, "name": self.nameText])
                }
                y += regB.frame.height + 10
            }
        } else {
            if let current = snap.bound {
                let curLbl = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: NativePanePalette.text, lines: 1)
                curLbl.stringValue = L10n.tr("Current environment: %@", current.name)
                curLbl.frame = NSRect(x: pad, y: y, width: innerW, height: 16)
                view.addSubview(curLbl)
                y += 20

                let subLbl = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1)
                subLbl.stringValue = snap.paused ? "Taken over by you" : "Requires an exclusive lease before acting"
                subLbl.frame = NSRect(x: pad, y: y, width: innerW, height: 15)
                view.addSubview(subLbl)
                y += 22

                let openB = addButton("Open the Original Page and Take Over", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    if self.takeOver(openSource: true, snap: snap) {
                        self.onClose()
                    }
                }
                y += openB.frame.height + 6

                let copyB = addButton("Copy Agent Instructions", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    let text = BrowserEnvironmentDirect.instructions(sessionID: self.sessionID, model: self.model, bound: current)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                y += copyB.frame.height + 6

                let unbindB = addButton("Unbind", x: pad, y: y) { [weak self] in
                    guard let self else { return }
                    self.runCommand(["action": "environment_unbind", "actor": self.sessionID])
                }
                y += unbindB.frame.height + 10

                let sep = NativeSurfaceView(frame: NSRect(x: pad, y: y, width: innerW, height: 1))
                sep.fillColor = NativePanePalette.hairline
                view.addSubview(sep)
                y += 9
            }

            if snap.environments.isEmpty {
                let empty = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
                empty.stringValue = L10n.tr("Open a signed-in page first, then save it as a browser environment.")
                let eh = ceil(empty.sizeThatFits(NSSize(width: innerW, height: 80)).height)
                empty.frame = NSRect(x: pad, y: y, width: innerW, height: eh)
                view.addSubview(empty)
                y += eh + 10
            } else {
                let pickBtn = NativeCustomButton(frame: .zero)
                pickBtn.shapeStyle = .rounded(MacRadius.medium)
                pickBtn.normalFill = NativePanePalette.text.withAlphaComponent(0.08)
                pickBtn.hoverFill = NativePanePalette.text.withAlphaComponent(0.14)
                pickBtn.horizontalPadding = 10
                pickBtn.titleFont = .systemFont(ofSize: MacType.secondary)
                pickBtn.titleColor = NativePanePalette.text
                pickBtn.titleText = L10n.tr("Choose an Environment ▾")
                let anchor = pickBtn.attachMenuAnchor()
                let envs = snap.environments
                pickBtn.onTap = { [weak self] in
                    guard let self else { return }
                    let m = TexoMenu.make("Choose an Environment")
                    for env in envs {
                        let envID = env.id
                        m.addActionItem(title: env.name) { [weak self] in
                            guard let self else { return }
                            self.runCommand(["action": "environment_bind", "environment": envID, "actor": self.sessionID])
                        }
                    }
                    anchor.popUp(SnapshotMenu(of: m))
                }
                let pw = pickBtn.fittingWidth()
                pickBtn.frame = NSRect(x: pad, y: y, width: pw, height: 26)
                view.addSubview(pickBtn)
                y += 34
            }
        }

        for errText in [message, snap.persistenceError, snap.loadError].compactMap({ $0 }) where !errText.isEmpty {
            let errView = NativeSelectableTextView()
            let esz = errView.configure(text: errText, size: 11, color: .systemRed, width: innerW)
            errView.frame = NSRect(x: pad, y: y, width: innerW, height: ceil(esz.height))
            view.addSubview(errView)
            y += ceil(esz.height) + 6
        }

        let foot = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
        foot.stringValue = L10n.tr("Environments stay on this Mac and reuse the original profile. Whether the site is still signed in requires reading the page.")
        let fh = ceil(foot.sizeThatFits(NSSize(width: innerW, height: 80)).height)
        foot.frame = NSRect(x: pad, y: y, width: innerW, height: fh)
        view.addSubview(foot)
        y += fh + pad

        applyPopoverContentSize(NSSize(width: width, height: y), in: popover)
    }

    private func ensureNameField() -> NSTextField {
        if let existing = nameField {
            if existing.currentEditor() == nil, existing.stringValue != nameText {
                existing.stringValue = nameText
            }
            return existing
        }
        let tf = NSTextField(string: nameText)
        tf.placeholderString = L10n.tr("Environment Name")
        tf.bezelStyle = .roundedBezel
        tf.delegate = self
        nameField = tf
        return tf
    }
}
