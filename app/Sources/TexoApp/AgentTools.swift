import TexoCore
import SwiftUI

///
///
///
@MainActor
final class AgentTools: ObservableObject {
    static let shared = AgentTools(preferences: AgentToolPreferencesAuthority.sharedDefaults())
    private static var remotes: [String: AgentTools] = [:]

    static func forRemote(_ name: String?) -> AgentTools {
        guard let name else { return shared }
        if let tools = remotes[name] { return tools }
        let tools = AgentTools(remote: name, preferences: AgentToolPreferencesAuthority.sharedDefaults())
        remotes[name] = tools
        return tools
    }

    let remote: String?
    var location: String { remote.map { L10n.tr("Server %@", $0) } ?? L10n.tr("This Mac") }
    private var commandPrefix: [String] { remote.map { ["--remote", $0] } ?? [] }
    private var dismissedKey: String {
        remote.map { "\(Self.dismissedKey).remote.\($0)" } ?? Self.dismissedKey
    }

    struct Job: Equatable {
        enum Kind: Equatable { case install, upgrade }
        enum Phase: Equatable { case running, succeeded, failed }
        var kind: Kind
        var phase: Phase
        var latest: String
        var tail: [String]
    }

    private let directNotifier = DirectNotifier()
    func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) { directNotifier.observe(owner, handler) }
    func removeDirectObserver(_ owner: AnyObject) { directNotifier.remove(owner) }

    @Published private(set) var statuses: [String: AgentToolStatus] = [:] { didSet { directNotifier.notify() } }
    @Published private(set) var checking = false { didSet { directNotifier.notify() } }
    @Published private(set) var checkedAt: Date? { didSet { directNotifier.notify() } }
    @Published private(set) var checkFailure: String? { didSet { directNotifier.notify() } }
    @Published private(set) var jobs: [String: Job] = [:] { didSet { directNotifier.notify() } }
    @Published private(set) var dismissed: [String: String] { didSet { directNotifier.notify() } }

    static let interval: TimeInterval = 6 * 60 * 60
    private static let tailLimit = 8
    private static let dismissedKey = "agentTools.dismissedVersions"

    private let ctx: URL?
    private var timer: Timer?
    private var pendingRefreshOffline: Bool?
    private var refreshTask: Task<Void, Never>?
    private var launchCheckTask: Task<([AgentToolStatus]?, String?), Never>?
    private var installationRevision = 0
    private var installationSnapshot: (at: Date, statuses: [String: AgentToolStatus])?
    private let now: () -> Date
    private let preferences: UserDefaults?
    var preferencesAvailable: Bool { preferences != nil }
    private static let installationLifetime: TimeInterval = 60

    init(ctx: URL? = nil, remote: String? = nil, now: @escaping () -> Date = { Date() }, preferences: UserDefaults? = AgentToolPreferencesAuthority.make()) {
        self.ctx = ctx ?? Self.bundledCtx()
        self.remote = remote
        self.now = now
        self.preferences = preferences
        let key = remote.map { "\(Self.dismissedKey).remote.\($0)" } ?? Self.dismissedKey
        dismissed = preferences?.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    func start(interval: TimeInterval = AgentTools.interval) {
        guard timer == nil, ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return }
        if remote == nil, statuses.isEmpty { scanInstalledOffline() }
        refresh(offline: true)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refresh(offline: true) }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pendingRefreshOffline = nil
        refreshTask?.cancel()
        refreshTask = nil
        launchCheckTask?.cancel()
        launchCheckTask = nil
    }

    func scanInstalledOffline() {
        guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil, let ctx else { return }
        _ = installationCheck(using: ctx)
    }

    func prewarmForLaunch() {
        guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil, let ctx else { return }
        if remote == nil, let snapshot = installationSnapshot,
           (0..<Self.installationLifetime).contains(now().timeIntervalSince(snapshot.at)) {
            return
        }
        _ = installationCheck(using: ctx)
    }

    @discardableResult
    func refresh(offline: Bool = true) -> Task<Void, Never>? {
        guard !checking else {
            if pendingRefreshOffline == nil || !offline {
                pendingRefreshOffline = offline
            }
            return refreshTask
        }
        guard let ctx else {
            checkFailure = "Can't find the texo executable (it should be next to the app)"
            return nil
        }
        checking = true
        let revision = installationRevision
        let started = now()
        let task = Task {
            let args = commandPrefix + ["agent-tools", "--json"] + (offline ? ["--offline"] : [])
            let (report, failure) = await Self.check(ctx, arguments: args)
            if revision == installationRevision {
                apply(report, failure: failure, offline: offline, started: started)
            }
            checking = false
            refreshTask = nil
            if let nextOffline = pendingRefreshOffline {
                pendingRefreshOffline = nil
                refresh(offline: nextOffline)
            }
        }
        refreshTask = task
        return task
    }

    private func hasFreshExecutable(_ id: String) -> Bool {
        guard remote == nil, let snapshot = installationSnapshot,
              (0..<Self.installationLifetime).contains(now().timeIntervalSince(snapshot.at)),
              let status = snapshot.statuses[id], status.installed, let path = status.path else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// Start local path discovery while Core prepares the directory. The launch gate
    /// still verifies the executable or joins the same outstanding check.
    func prewarmDuringIsolation(_ id: String) {
        guard remote == nil, !isRunning(id), !hasFreshExecutable(id), let ctx else { return }
        _ = installationCheck(using: ctx)
    }

    func readyForLaunch(_ id: String) async -> Bool {
        guard !isRunning(id) else { return false }
        if hasFreshExecutable(id) {
            checkFailure = nil
            return true
        }
        guard let ctx else {
            checkFailure = "Can't find the texo executable (it should be next to the app)"
            return false
        }
        let revision = installationRevision
        let (report, failure) = await installationCheck(using: ctx).value
        if revision != installationRevision { return await readyForLaunch(id) }
        let status = report?.first { $0.id == id }
        checkFailure = failure
        if failure == nil, status == nil {
            checkFailure = L10n.tr("%@ did not report the install status for %@. Update Texo on that machine and try again.", location, AgentToolRow.fallbackName(id))
        }
        if failure == nil, status?.installed == false, jobs[id]?.phase == .succeeded {
            clearJob(id)
        }
        return failure == nil && status?.installed == true && !isRunning(id)
    }

    private func installationCheck(using ctx: URL) -> Task<([AgentToolStatus]?, String?), Never> {
        if let launchCheckTask { return launchCheckTask }
        let revision = installationRevision
        let started = now()
        let task = Task {
            // The bundled local CLI supports path-only discovery. Remote Cores may be older.
            let flags = remote == nil ? ["--offline", "--paths-only"] : ["--offline"]
            let result = await Self.check(ctx, arguments: commandPrefix + ["agent-tools", "--json"] + flags)
            if revision == installationRevision {
                if started >= (installationSnapshot?.at ?? .distantPast) {
                    apply(result.0, failure: result.1, offline: true, started: started)
                }
                launchCheckTask = nil
            }
            return result
        }
        launchCheckTask = task
        return task
    }

    private func apply(_ report: [AgentToolStatus]?, failure: String?, offline: Bool, started: Date) {
        if let report {
            let installed = Dictionary(report.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if started >= (installationSnapshot?.at ?? .distantPast) {
                installationSnapshot = (started, installed)
            }
            statuses = installed.mapValues { status in
                if offline, let old = statuses[status.id], old.installed == status.installed,
                   old.path == status.path, old.authMode == status.authMode, old.methodLabel == status.methodLabel, old.onPath == status.onPath,
                   (remote == nil && status.version == nil || old.version == status.version) { return old }
                return status
            }
        } else {
            installationSnapshot = nil
        }
        checkFailure = failure
        checkedAt = now()
    }

    private func invalidateInstallation() {
        installationRevision += 1
        installationSnapshot = nil
        launchCheckTask = nil
    }

    private nonisolated static func check(_ ctx: URL, arguments: [String]) async -> ([AgentToolStatus]?, String?) {
        await Task.detached(priority: .utility) { () -> ([AgentToolStatus]?, String?) in
            let process = Process()
            process.executableURL = ctx
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            do { try process.run() } catch {
                return (nil, L10n.tr("Could not start Texo: %@", error.localizedDescription))
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus == 0 {
                if let report = try? AgentToolStatus.decodeReport(data) { return (report, nil) }
                for line in output.split(separator: "\n").reversed() {
                    if let report = try? AgentToolStatus.decodeReport(Data(line.utf8)) { return (report, nil) }
                }
            }
            return (nil, output.isEmpty ? L10n.tr("texo agent-tools returned no valid result (exit code %lld)", process.terminationStatus) : String(output.suffix(4000)))
        }.value
    }

    func run(_ kind: Job.Kind, _ id: String) {
        guard jobs[id]?.phase != .running else { return }
        guard let ctx else {
            jobs[id] = Job(kind: kind, phase: .failed, latest: "", tail: ["Can't find the texo executable (it should be next to the app)"])
            return
        }
        invalidateInstallation()
        jobs[id] = Job(kind: kind, phase: .running, latest: L10n.tr("Starting…"), tail: [])
        do {
            try CtxCommand.run(
                ctx: ctx, arguments: commandPrefix + ["agent-tools", kind == .install ? "install" : "upgrade", id],
                onLine: { line in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.append(line, to: id) } }
                },
                onExit: { outcome in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(id, outcome) } }
                }
            )
        } catch {
            jobs[id] = Job(kind: kind, phase: .failed, latest: "", tail: [L10n.tr("Could not start Texo: %@", error.localizedDescription)])
        }
    }

    func isRunning(_ id: String) -> Bool { jobs[id]?.phase == .running }

    func clearJob(_ id: String) {
        guard jobs[id]?.phase != .running else { return }
        jobs[id] = nil
    }

    func dismiss(_ id: String) {
        guard let latest = statuses[id]?.latest else { return }
        dismissVersion(id, version: latest)
    }

    @discardableResult
    func dismissVersion(_ id: String, version: String) -> Bool {
        guard AgentToolStatus.order.contains(id), let preferences else { return false }
        dismissed[id] = version
        preferences.set(dismissed, forKey: dismissedKey)
        return true
    }

    func notice(for id: String) -> AgentToolStatus.Notice? {
        statuses[id]?.notice(dismissed: dismissed[id])
    }

    func stage(_ list: [AgentToolStatus], jobs: [String: Job] = [:]) {
        statuses = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.jobs = jobs
        checkedAt = Date()
    }

    private func append(_ line: String, to id: String) {
        guard var job = jobs[id], job.phase == .running else { return }
        job.latest = line
        job.tail.append(line)
        if job.tail.count > Self.tailLimit { job.tail.removeFirst(job.tail.count - Self.tailLimit) }
        jobs[id] = job
    }

    private func finish(_ id: String, _ outcome: CtxCommand.Outcome) {
        guard var job = jobs[id] else { return }
        invalidateInstallation()
        switch outcome {
        case .succeeded:
            job.phase = .succeeded
            job.latest = job.tail.last { $0.hasPrefix("✓") } ?? L10n.tr("Done")
        case let .failed(status):
            job.phase = .failed
            if job.tail.isEmpty { job.tail = [L10n.tr("texo agent-tools exited with code %lld and no output", status)] }
        }
        jobs[id] = job
        refresh(offline: true)
    }

    private static func bundledCtx() -> URL? {
        guard let ctx = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo"),
              FileManager.default.isExecutableFile(atPath: ctx.path)
        else { return nil }
        return ctx
    }
}


///
enum AgentToolRow {
    static func fallbackName(_ id: String) -> String {
        switch id {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "deepseek": "DeepSeek"
        case "deepseek-tui": "DeepSeek TUI"
        case "kimi": "Kimi Code"
        case "grok": "Grok Build"
        case "minimax": "MiniMax Code"
        case "antigravity": "Antigravity"
        default: id
        }
    }
}



///
///
struct AgentToolBanner: NSViewRepresentable {
    let toolID: String
    var style: AgentPaneStyle = .current
    var afterInstall = "Reopen this session to use it"
    var attached = false
    var checksOnAppear = true
    @ObservedObject var tools: AgentTools = .shared
    @State private var heightTick = 0

    static let attachedInset: CGFloat = 20

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NativeAgentToolBannerView {
        let view = NativeAgentToolBannerView(frame: .zero)
        view.onHeightChanged = {
            DispatchQueue.main.async { heightTick &+= 1 }
        }
        view.configure(
            toolID: toolID,
            style: style,
            afterInstall: afterInstall,
            attached: attached,
            checksOnAppear: checksOnAppear,
            tools: tools,
            width: 640
        )
        return view
    }

    func updateNSView(_ view: NativeAgentToolBannerView, context: NSViewRepresentableContext<Self>) {
        _ = heightTick
        let w = view.bounds.width > 1 ? view.bounds.width : 640
        view.configure(
            toolID: toolID,
            style: style,
            afterInstall: afterInstall,
            attached: attached,
            checksOnAppear: checksOnAppear,
            tools: tools,
            width: w
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NativeAgentToolBannerView,
        context: NSViewRepresentableContext<Self>
    ) -> CGSize? {
        _ = heightTick
        let w = max(80, proposal.width ?? (nsView.bounds.width > 1 ? nsView.bounds.width : 640))
        let h = nsView.configure(
            toolID: toolID,
            style: style,
            afterInstall: afterInstall,
            attached: attached,
            checksOnAppear: checksOnAppear,
            tools: tools,
            width: w
        )
        return CGSize(width: w, height: h)
    }
}

private struct TrayShape: Shape {
    let radius: CGFloat
    let openBottom: Bool

    func path(in rect: CGRect) -> Path {
        guard openBottom else {
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        }
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius, style: .continuous)
            .path(in: rect)
    }
}

extension TrayShape {
    func outline(_ color: Color) -> some View {
        OpenTrayOutline(radius: radius, openBottom: openBottom)
            .stroke(color, lineWidth: 1)
    }
}

private struct OpenTrayOutline: Shape {
    let radius: CGFloat
    let openBottom: Bool

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: 0.5, dy: 0.5)
        guard openBottom else {
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: r)
        }
        var path = Path()
        path.move(to: CGPoint(x: r.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + radius, y: r.minY),
                    radius: radius)
        path.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + radius),
                    radius: radius)
        path.addLine(to: CGPoint(x: r.maxX, y: rect.maxY))
        return path
    }
}
