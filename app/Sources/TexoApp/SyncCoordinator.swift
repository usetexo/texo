import AppKit
import Combine
import TexoCore
import Foundation
import OSLog

///
///
///
///
@MainActor
final class SyncCoordinator: ObservableObject {
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "Sync"
    )

    enum State: Equatable {
        case off
        case idle(lastSynced: Date?)
        case syncing
        case failed(String)
    }

    @Published private(set) var state: State = .off
    @Published private(set) var account: String?

    var onVaultChanged: (@MainActor (VaultChangeDomains) -> Void)?
    var onRelayChanged: (@MainActor () -> Void)?
    var onSignedOut: (@MainActor () -> Void)?
    @Published private(set) var relayError: String?
    @Published private(set) var networkStatus = NetworkConfiguration.status()
    @Published private(set) var networkError: String?
    @Published private(set) var networkBusy = false
    private var networkMonitor: NetworkStatusMonitor?
    private var networkAuthorizationAttempted = false

    ///
    var onCollectTasks: (@MainActor () -> [SyncedTask])?

    ///
    var onCollectTabs: (@MainActor () -> [SyncedTab]?)?

    var onCollectSidebars: (@MainActor () -> [SyncedSidebar]?)?
    var onCollectWorkspaces: (@MainActor () -> Void)?

    private let vault: WebCredentialVault
    private let vaultStamp = VaultChangeProjection()
    private let localPublisher: SyncLocalPublisher
    private var publicationGeneration: UInt64 = 0
    private var notifiedVaultStamp: VaultChangeStamp?
    private var notifiedHistoryGeneration: String?
    private(set) var vaultNotificationCount = 0
    private(set) var syncRunCount = 0
    private let endpointLookup: @Sendable () async -> SSHTarget.LocalEndpoint
    struct AutomationAccount: Hashable {
        let email: String
        let generation: UInt64
    }

    var automationAccount: AutomationAccount? {
        account.map { AutomationAccount(email: $0, generation: historyGenerationEpoch) }
    }

    func subscriptionAutomation(for identity: AutomationAccount, changing previous: SyncClient.AutomationDecision? = nil) async throws -> SyncClient.AutomationDecision {
        guard identity == automationAccount, let engine else { throw SyncEngine.Failure.notLoggedIn }
        let decision = try await engine.subscriptionAutomation(for: identity.email, changing: previous)
        guard identity == automationAccount, self.engine === engine else { throw SyncEngine.Failure.notLoggedIn }
        return decision
    }

    private var engine: SyncEngine?
    private weak var engineBroker: BrokerClient?
    private var historyService: PeerHistoryService?
    private var historyReplica: AgentHistoryReplica? { historyService?.replica }
    private var historyAccount: String?

    ///
    private enum HistoryGeneration {
        case unknown
        case resolved(String?)
    }
    private var historyGenerationState: HistoryGeneration = .unknown
    private var historyGenerationEpoch: UInt64 = 0
    private var resolvingHistoryGeneration = false

    struct ResolvedHistory: Equatable {
        let state: String
        let epoch: UInt64
        let replica: AgentHistoryReplica?
        static func == (a: Self, b: Self) -> Bool {
            a.state == b.state && a.epoch == b.epoch && a.replica === b.replica
        }
    }
    /// Value-only accessor. Unlike agentHistoryReplica(), this cannot resolve
    /// keys/accounts, construct a service or start its transport lifecycle.
    var resolvedHistory: ResolvedHistory {
        switch historyGenerationState {
        case .unknown: return .init(state: "resolving", epoch: historyGenerationEpoch, replica: nil)
        case .resolved(nil): return .init(state: "unscoped", epoch: historyGenerationEpoch, replica: nil)
        case .resolved(let account):
            guard historyAccount == account, let historyService else {
                return .init(state: "unavailable", epoch: historyGenerationEpoch, replica: nil)
            }
            return .init(state: "resolved", epoch: historyGenerationEpoch, replica: historyService.replica)
        }
    }

    var onHistoryGenerationResolved: (@MainActor () -> Void)?

    private func invalidateHistoryGeneration() {
        historyGenerationEpoch &+= 1
        historyGenerationState = .unknown
        resolvingHistoryGeneration = false
    }

    private func resolveHistoryGeneration() {
        guard !resolvingHistoryGeneration,!stoppingBusinessHost else { return }
        resolvingHistoryGeneration = true
        let epoch = historyGenerationEpoch
        let engine = self.engine
        Task.detached(priority: .userInitiated) {
            let generation = engine?.historyGeneration
            let built = (try? engine?.peerHistoryService()) ?? nil
            let service: PeerHistoryService? = generation == nil ? nil : built
            await MainActor.run {
                guard epoch == self.historyGenerationEpoch else { return }
                // The installation callback reads the replica again. Publish the
                // resolved state first so that read cannot start another resolution.
                self.historyGenerationState = .resolved(generation)
                self.resolvingHistoryGeneration = false
                self.installHistoryService(service, generation: generation)
            }
        }
    }

    private func installHistoryService(_ service: PeerHistoryService?, generation: String?) {
        guard historyAccount != generation || historyService !== service else { return }
        if let old = historyService, old !== service { Task { await old.stop() } }
        historyService = service
        if let service { Task { await service.start() } }
        historyAccount = generation
        onHistoryGenerationResolved?()
    }

    ///
    func agentHistoryReplica() -> AgentHistoryReplica? {
        switch historyGenerationState {
        case .unknown:
            resolveHistoryGeneration()
        case .resolved(let account):
            guard let account else {
                if historyService != nil {
                    historyService = nil; historyAccount = nil
                    onHistoryGenerationResolved?()
                }
                return nil
            }
            if historyAccount != account { resolveHistoryGeneration() }
        }
        return historyReplica
    }
    private var server: URL?
    private var debounce: Task<Void, Never>?
    private var ticker: Timer?
    private var lastActive = Date()
    private var resyncRequested = false
    private var lastSynced: Date?
    private var stoppingBusinessHost=false
    private var updateStoppingTransfers = false
    private var transfers: [UUID: Task<Bool, Error>] = [:]
    private var activeSyncs=0
    private var settingsWork=0
    private var settingsObservers=Set<String>()
    private var pendingCardRevision:String?
    private(set) var recoveryCardAccount: String?

    /// Value-only Settings projection. This does not resolve keys or construct
    /// an engine/history service, and never returns an authentication token.
    var settingsServerURL:URL? {server}
    var settingsPendingCard:(id:String,formatted:String)? {
        guard let key=pendingCard,let id=pendingCardRevision else{return nil}
        return (id,key.formatted)
    }
    func confirmSettingsCard(_ id:String)->Bool {
        guard settingsPendingCard?.id==id else{return false}
        pendingCard=nil;return true
    }
    func beginSettingsObservation(_ id:String) {
        settingsObservers.insert(id)
        if NativeBusinessHost.isHeadless {networkMonitor?.start()}
        networkMonitor?.refresh()
    }
    func endSettingsObservation(_ id:String) {
        settingsObservers.remove(id)
        if NativeBusinessHost.isHeadless,settingsObservers.isEmpty,settingsWork==0 {networkMonitor?.stop()}
    }
    func beginSettingsWork(){settingsWork+=1}
    func endSettingsWork(){
        settingsWork=max(0,settingsWork-1)
        if NativeBusinessHost.isHeadless,settingsObservers.isEmpty,settingsWork==0 {networkMonitor?.stop()}
    }

    init(vault: WebCredentialVault = .shared,
         endpointLookup: @escaping @Sendable () async -> SSHTarget.LocalEndpoint = { await SSHTarget.localEndpoint() }) {
        self.vault = vault
        self.localPublisher = SyncLocalPublisher(vault: vault)
        self.endpointLookup = endpointLookup
        networkMonitor = NetworkStatusMonitor { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.networkStatus.samePresentation(as: status) { self.networkStatus = status }
                if self.networkStatus.phase == "NeedsPermission" { await self.enableNetworkIfNeeded() }
            }
        }
        if !NativeBusinessHost.isHeadless {networkMonitor?.start()}
        vault.onChange = { [weak self] in
            Task { @MainActor in self?.credentialsChanged() }
        }
        vault.onStampChange = { [weak self] stamp in self?.vaultStamp.receive(stamp) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(becameActive),
            name: NSApplication.didBecomeActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(resignedActive),
            name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    func configure(server url: URL?) {
        guard url != server else { return }
        if let old = historyService { Task { await old.stop() } }
        historyService = nil; historyAccount = nil
        if let network = NetworkConfiguration.load(), network.server != url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            do { try NetworkConfiguration.retire(); onRelayChanged?() }
            catch { networkError = L10n.tr("Could not stop the old virtual network: %@", Self.explain(error)); return }
        }
        if let host = RelayConfiguration.host(), host.server != url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            RelayConfiguration.clear()
            onRelayChanged?()
        }
        invalidateLocalPublication()
        server = url
        debounce?.cancel()
        ticker?.invalidate()
        ticker = nil

        guard let url else {
            engine = nil
            invalidateHistoryGeneration()
            account = nil
            state = .off
            return
        }
        let engine = SyncEngine(vault: vault, client: SyncClient(baseURL: url))
        self.engine = engine
        invalidateHistoryGeneration()
        account = engine.account
        state = account == nil ? .off : .idle(lastSynced: nil)

        guard account != nil else { return }
        _ = agentHistoryReplica()
        startTicker()
        Task { await sync(reason: "启动") }
    }


    ///
    @Published var pendingCard: RecoveryKey? {
        didSet {
            if pendingCard != oldValue {
                pendingCardRevision=pendingCard==nil ? nil:UUID().uuidString.lowercased()
                if pendingCard == nil { recoveryCardAccount = nil }
            }
        }
    }

    @Published private(set) var hasRecovery: Bool?

    func signUp(email: String, password: String) async {
        guard pendingCard == nil else { return }
        await authenticate("Sign Up") { [weak self] engine in
            guard let self else{return};let generation=self.publicationGeneration
            let card = try await engine.register(email: email, password: password)
            guard self.engine===engine,self.publicationGeneration==generation else{return}
            self.recoveryCardAccount = email
            self.pendingCard = card
        }
    }

    func recover(email: String, card: RecoveryKey, newPassword: String) async {
        await authenticate("Recover") { engine in
            try await engine.recover(email: email, recoveryKey: card, newPassword: newPassword)
        }
    }

    func makeRecoveryCard(password: String) async {
        guard pendingCard == nil, let engine else { return }
        let generation=publicationGeneration
        state = .syncing
        do {
            let card=try await engine.addRecovery(password: password)
            guard self.engine===engine,publicationGeneration==generation else{return}
            recoveryCardAccount = account
            pendingCard = card
            hasRecovery = true
            state = .idle(lastSynced: lastSynced)
        } catch {
            guard self.engine===engine,publicationGeneration==generation else{return}
            state = .failed(L10n.tr("Could not generate a recovery card: %@", Self.explain(error)))
        }
    }

    /// Calls the exact original operation once. "returned" describes this
    /// invocation's terminal callback, never a guess from an equal account or
    /// a claim that a failed network call rolled remote effects back.
    func performSettingsOperation(_ operation:WebSyncSettings.Operation,
                                  validating:@escaping @MainActor ()throws->Void)async->String {
        do{try validating()}catch{return "rejected"}
        guard !stoppingBusinessHost else{return "rejected"}
        let originalEngine=engine,originalServer=server,generation=publicationGeneration
        switch operation {
        case .signIn(let email,let password):await signIn(email:email,password:password)
        case .signUp(let email,let password):await signUp(email:email,password:password)
        case .recover(let email,let card,let password):await recover(email:email,card:card,newPassword:password)
        case .signOut:await signOut()
        case .syncNow:await syncNow()
        case .makeCard(let password):await makeRecoveryCard(password:password)
        case .network:return await enableNetworkForSettings(validating:validating)
        case .server,.confirmCard:return "rejected"
        }
        guard self.engine===originalEngine,self.server==originalServer else{return "unknown"}
        switch operation {
        case .signIn,.signUp,.recover:
            guard publicationGeneration==generation &+ 1 else{return "unknown"}
        case .signOut:
            guard publicationGeneration==generation || publicationGeneration==generation &+ 1 else{return "unknown"}
        default:guard publicationGeneration==generation else{return "unknown"}
        }
        return "returned"
    }

    func attachEngineSync(broker: BrokerClient) {
        engineBroker = broker
        Task { [weak broker] in
            _ = try? await broker?.engineSyncReload()
        }
    }

    func signIn(email: String, password: String) async {
        await authenticate("Sign In") { try await $0.login(email: email, password: password) }
    }

    private func authenticate(
        _ what: String, _ body: (SyncEngine) async throws -> Void
    ) async {
        networkAuthorizationAttempted = false
        guard let engine else {
            state = .failed(L10n.tr("Enter the sync server address"))
            return
        }
        invalidateLocalPublication()
        let generation = publicationGeneration
        state = .syncing
        defer {
            if self.engine === engine, publicationGeneration == generation {
                let followUp = resyncRequested
                resyncRequested = false
                if followUp, case .idle = state {
                    Task { await sync(reason: "登录期间有改动") }
                }
            }
        }
        do {
            try await body(engine)
            guard self.engine === engine, publicationGeneration == generation else { return }
            invalidateHistoryGeneration()
            await historyService?.stop()
            guard self.engine === engine, publicationGeneration == generation else { return }
            historyService = nil; historyAccount = nil
            onCollectWorkspaces?()
            guard await publishSelf(for: engine), publicationGeneration == generation else { return }
            try await engine.sync()
            guard self.engine === engine, publicationGeneration == generation else { return }
            hasRecovery = engine.hasRecovery
            await prepareRelay(engine)
            guard self.engine === engine, publicationGeneration == generation else { return }
            notifyVaultChanges()
            account = engine.account
            lastSynced = Date()
            state = .idle(lastSynced: lastSynced)
            startTicker()
            _ = try? await engineBroker?.engineSyncReload()
            if NetworkConfiguration.load() != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.engine === engine, self.publicationGeneration == generation else { return }
                    await self.enableNetworkIfNeeded()
                }
            }
        } catch {
            guard self.engine === engine, publicationGeneration == generation else { return }
            debounce?.cancel()
            state = .failed(L10n.tr("%@ failed: %@", what, Self.explain(error)))
        }
    }

    func signOut() async {
        guard let engine else { return }
        await historyService?.stop()
        historyService = nil; historyAccount = nil
        if NetworkConfiguration.load() != nil, !(await runNetworkLogout()) {
            networkError = L10n.tr("The virtual network is still running. Try signing out again."); return
        }
        invalidateLocalPublication()
        await engine.stopRelay()
        onRelayChanged?()
        relayError = nil
        await engine.logout()
        if let broker = engineBroker {
            _ = try? await broker.engineSyncReload()
        }
        invalidateHistoryGeneration()
        account = nil
        onSignedOut?()
        ticker?.invalidate()
        ticker = nil
        state = .off
    }


    private func invalidateLocalPublication() {
        publicationGeneration &+= 1
        localPublisher.invalidate()
        notifiedVaultStamp = nil
        notifiedHistoryGeneration = nil
        resyncRequested = false
    }

    func syncNow() async {
        await sync(reason: "手动", queueIfBusy: true)
    }

    private func sync(reason: String, queueIfBusy: Bool = false) async {
        guard !stoppingBusinessHost, !updateStoppingTransfers else {return}
        guard let engine, account != nil else { return }
        guard state != .syncing else {
            if queueIfBusy { resyncRequested = true }
            return
        }
        syncRunCount += 1
        activeSyncs+=1
        defer {activeSyncs-=1}
        let generation = publicationGeneration
        defer {
            if self.engine === engine, account != nil, publicationGeneration == generation {
                if updateStoppingTransfers {
                    if state == .syncing { state = .idle(lastSynced: lastSynced) }
                } else {
                    startTicker()
                    let followUp = resyncRequested
                    resyncRequested = false
                    if followUp, case .idle = state {
                        Task { await sync(reason: "同步期间有改动") }
                    }
                }
            }
        }
        ticker?.invalidate(); ticker = nil
        state = .syncing
        do {
            onCollectWorkspaces?()
            // Collect committed model values on the UI executor. Encryption,
            // outbox encoding and fsync run on the publisher's serial queue.
            let snapshot = SyncLocalPublisher.Snapshot(machine: MachineIdentity.id(),
                tasks: onCollectTasks?(), tabs: onCollectTabs?(), sidebars: onCollectSidebars?())
            let currentPublication = await withCheckedContinuation { continuation in
                localPublisher.publish(snapshot) { continuation.resume(returning: $0) }
            }
            guard currentPublication, self.engine === engine, account != nil,
                  publicationGeneration == generation else { return }
            guard !updateStoppingTransfers else { return }
            let id = UUID()
            let transfer = Task {
                try Task.checkCancellation()
                _ = self.agentHistoryReplica()
                if let service = self.historyService { Task { try? await service.synchronize() } }
                guard await self.publishSelf(for: engine), self.publicationGeneration == generation else { return false }
                try Task.checkCancellation()
                try await engine.sync()
                try Task.checkCancellation()
                guard self.engine === engine, self.account != nil, self.publicationGeneration == generation else { return false }
                self.hasRecovery = engine.hasRecovery
                if !NativeBusinessHost.isHeadless { await self.prepareRelay(engine) }
                return true
            }
            transfers[id] = transfer
            defer { transfers.removeValue(forKey: id) }
            let completed = try await withTaskCancellationHandler {
                try await transfer.value
            } onCancel: { transfer.cancel() }
            guard completed, !updateStoppingTransfers, self.engine === engine, account != nil,
                  publicationGeneration == generation else { return }
            notifyVaultChanges()
            lastSynced = Date()
            state = .idle(lastSynced: lastSynced)
        } catch {
            guard self.engine === engine, account != nil, publicationGeneration == generation else { return }
            guard !updateStoppingTransfers else { return }
            Self.logger.notice("同步失败（\(reason, privacy: .public)）：\(String(describing: error), privacy: .public)")
            debounce?.cancel()
            state = .failed(Self.explain(error))
        }
    }

    private func notifyVaultChanges() {
        let stamp = vaultStamp.current
        var changes = stamp.changes(since: notifiedVaultStamp)
        if case .resolved(let history) = historyGenerationState, history != notifiedHistoryGeneration {
            changes.insert(.historyAccess)
            notifiedHistoryGeneration = history
        }
        notifiedVaultStamp = stamp
        guard !changes.isEmpty else { return }
        vaultNotificationCount += 1
        onVaultChanged?(changes)
    }

    /// Exercises the same delivery path without network/timer nondeterminism.
    func notifyVaultChangesForProbe() { notifyVaultChanges() }

    private func credentialsChanged() {
        guard account != nil,!stoppingBusinessHost else { return }
        // Peer commits must reach the UI even while the cloud is unreachable.
        notifyVaultChanges()
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.debounce = nil
            guard await VaultDebounceReads.hasPendingReplicaChanges(self.vault) else { return }
            await self.sync(reason: "本机数据变化", queueIfBusy: true)
        }
    }

    private func publishSelf(for engine: SyncEngine) async -> Bool {
        let account = engine.account
        let endpoint = await endpointLookup()
        guard !Task.isCancelled, self.engine === engine,
              account != nil, engine.account == account else { return false }
        vault.publishSelf(name: MachineIdentity.name(), texoBin: WorkspaceModel.texoBinary,
                          relayName: MachineIdentity.relayName(), endpoint: endpoint)
        return true
    }

    private func prepareRelay(_ engine: SyncEngine) async {
        do {
            if try await engine.prepareRelay(name: MachineIdentity.relayName()) { onRelayChanged?() }
            relayError = nil
        } catch {
            relayError = L10n.tr("Could not prepare the relay connection: %@", Self.explain(error))
        }
        do {
            if try await engine.prepareNetwork(name: MachineIdentity.relayName()) { onRelayChanged?() }
            networkError = nil
        } catch { networkError = L10n.tr("Could not prepare the virtual network: %@", Self.explain(error)) }
        networkStatus = NetworkConfiguration.status()
    }

    func enableNetworkIfNeeded(force: Bool = false) async {
        _ = await enableNetwork(force:force,settingsValidation:nil)
    }
    private func enableNetworkForSettings(validating:@escaping @MainActor ()throws->Void)async->String {
        await enableNetwork(force:true,settingsValidation:validating)
    }
    private func enableNetwork(force:Bool,settingsValidation:(@MainActor ()throws->Void)?)async->String {
        guard (!NativeBusinessHost.isHeadless || settingsValidation != nil),!stoppingBusinessHost else {return "rejected"}
        do{try settingsValidation?()}catch{return "rejected"}
        guard !networkBusy else { return "rejected" }
        networkBusy=true;defer{networkBusy=false;networkStatus=NetworkConfiguration.status()}
        let originalEngine=engine,originalServer=server,generation=publicationGeneration
        if force, let engine { await prepareRelay(engine) }
        guard self.engine===originalEngine,self.server==originalServer,publicationGeneration==generation else{return "unknown"}
        do{try settingsValidation?()}catch{return "unknown"}
        guard NetworkConfiguration.load() != nil else { return "returned" }
        if NetworkConfiguration.systemServiceReady(), FileManager.default.fileExists(atPath: "/var/run/texo-network/engine.sock"), networkStatus.phase != "NeedsPermission" {
            onRelayChanged?(); return "returned"
        }
        guard force || !networkAuthorizationAttempted else { return "returned" }
        guard FileManager.default.isExecutableFile(atPath: URL(fileURLWithPath: WorkspaceModel.texoBinary).deletingLastPathComponent().appendingPathComponent("texo-netd").path) else {
            networkError = L10n.tr("This build does not include virtual networking"); return "returned"
        }
        networkAuthorizationAttempted = true
        let binary = WorkspaceModel.texoBinary
        let ok = await Task.detached {
            let process = Process(); process.executableURL = URL(fileURLWithPath: binary); process.arguments = ["network", "install"]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            do { try process.run(); process.waitUntilExit(); return process.terminationStatus == 0 } catch { return false }
        }.value
        networkError = ok ? nil : L10n.tr("Virtual network access has not been granted. Try again later.")
        if ok { onRelayChanged?() }
        return "returned"
    }

    private func runNetworkLogout() async -> Bool {
        let binary = WorkspaceModel.texoBinary, root = Paths.root()
        let ok = await Task.detached {
            let process = Process(); process.executableURL = URL(fileURLWithPath: binary); process.arguments = ["network", "logout"]
            var environment = ProcessInfo.processInfo.environment; environment["TEXO_HOME"] = root; process.environment = environment
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            do { try process.run(); process.waitUntilExit(); return process.terminationStatus == 0 } catch { return false }
        }.value
        networkStatus = NetworkConfiguration.status()
        return ok
    }

    @objc private func becameActive() {
        networkMonitor?.refresh()
        guard Date().timeIntervalSince(lastActive) > 60 else { return }
        Task { await sync(reason: "切回 app") }
    }

    @objc private func resignedActive() {
        lastActive = Date()
    }

    private func startTicker() {
        guard !stoppingBusinessHost else { return }
        ticker?.invalidate()
        // A real sync already performs the fallback pull. Start its next deadline
        // from completion so an old periodic tick cannot duplicate it moments later.
        ticker = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.sync(reason: "定时") }
        }
        ticker?.tolerance = 1
    }

    /// Preserve local publication and the durable outbox while interrupting remote work.
    func cancelTransfersForUpdate() {
        updateStoppingTransfers = true
        for transfer in transfers.values { transfer.cancel() }
    }

    /// Timeout retains this process's ownership; a replacement cannot take over.
    func stopForBusinessHost() async -> Bool {
        stoppingBusinessHost=true
        invalidateHistoryGeneration()
        debounce?.cancel();debounce=nil;ticker?.invalidate();ticker=nil
        networkMonitor?.stop()
        resyncRequested=false
        // Unpublish before suspending. Keep historyAccount until resolution so
        // even a sign-out during shutdown invalidates the panels' old binding.
        if let service = historyService {
            historyService = nil
            await service.stop()
        }
        let until=Date().addingTimeInterval(8)
        while activeSyncs+settingsWork>0,Date()<until {try? await Task.sleep(for:.milliseconds(20))}
        return activeSyncs+settingsWork==0
    }

    func resumeAfterCancelledShutdown() {
        // The updater pauses transfers before even the first drain barrier.
        updateStoppingTransfers = false
        guard stoppingBusinessHost else { return }
        stoppingBusinessHost = false
        networkMonitor?.start()
        // stop() permanently closes the old replica. Resolve a fresh service
        // off the main thread and rebind open panels through the usual callback.
        if account != nil || historyAccount != nil { resolveHistoryGeneration() }
        if account != nil { startTicker() }
    }

    ///
    static func explain(_ error: any Error) -> String {
        guard let failure = error as? SyncEngine.Failure else {
            return error.localizedDescription
        }
        switch failure {
        case .vaultUnavailable:
            return L10n.tr("Could not open the local vault. Reopen the app to retry the sync.")
        case .notLoggedIn:
            return L10n.tr("Not signed in")
        case .cannotUnwrap:
            return L10n.tr("Could not decrypt the server vault key with the supplied password. The stored key may be damaged.")
        case let .client(client):
            switch client {
            case .badCredentials: return L10n.tr("Incorrect email or password")
            case .emailTaken: return L10n.tr("This email is already registered")
            case .unauthorized: return L10n.tr("Your sign-in expired. Sign in again.")
            case .conflict: return L10n.tr("Another device is editing. Sync will retry automatically.")
            case let .server(status, message): return L10n.tr("Server returned %lld: %@", status, message)
            case let .transport(message): return L10n.tr("Could not connect to the sync service: %@", message)
            case .malformedResponse: return L10n.tr("Unrecognized sync server response. Check version compatibility.")
            }
        }
    }
}

///
/// The call sequence is `credentialsChanged → hasPendingReplicaChanges → NSRecursiveLock`.
enum VaultDebounceReads {
    static func hasPendingReplicaChanges(_ vault: WebCredentialVault) async -> Bool {
        await Task.detached(priority: .userInitiated) { vault.hasPendingReplicaChanges }.value
    }
}
