import AppKit
import TexoCore

/// Counts foreground use, excluding idle time and sleep. Tests/dev builds never contact production.
@MainActor
final class ProductTelemetry {
    static let shared = ProductTelemetry()
    private var client: TelemetryClient?
    private var timer: Task<Void, Never>?
    private var configured = false
    private var applied = false
    private var enabled = false
    private var seconds = 0
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var ticks = 0
    private var application: Task<Bool, Never>?
    private var configurationGeneration: UInt64 = 0
    private let eligibility: @MainActor () -> Bool
    private let crashDirectory: URL?
    private var probeConfigurationObserved:(@MainActor (Bool)->Void)?
    private var webProduct:(any WebTelemetryProductIdentity)?
    private var webLease:(@MainActor ()->Bool)?
    private var webDeadline:TimeInterval?

    var collectionAllowed:Bool {eligibility() || webProduct.map{$0.current && webLease?()==true}==true}
    func suspendWebCollection()async {if webProduct != nil {await client?.suspendCollection()}}

    /// The caller holds the original Model/source/client lease. Product
    /// inspection is independent from that lease and never creates consent.
    func admitWebProduct(_ product:any WebTelemetryProductIdentity,until:TimeInterval,valid:@escaping @MainActor ()->Bool)async->Bool {
        guard !eligibility(),product.current,valid(),webProduct==nil || webProduct?.version==product.version else{return false}
        webProduct=product;webLease=valid;webDeadline=until
        if let client {
            guard await client.bindProduct(.web,version:product.version),valid(),product.current,
                  await client.authorizeCollection(until:until,validating:{product.current && valid()}),valid(),product.current else{return false}
        }
        return true
    }

    /// Tests inject the original client with an intercepted private transport
    /// and a private report directory; production retains its original policy.
    init(client:TelemetryClient?=nil,eligible:@escaping @MainActor ()->Bool={ProductTelemetry.eligible},crashDirectory:URL?=nil) {
        self.client=client;self.eligibility=eligible;self.crashDirectory=crashDirectory
    }

    static var eligible: Bool {
        eligible(bundleID: Bundle.main.bundleIdentifier, info: Bundle.main.infoDictionary,
                 env: ProcessInfo.processInfo.environment, build: Build.sha)
    }

    static func eligible(bundleID: String?, info: [String: Any]?, env: [String: String], build: String) -> Bool {
        return AppSettings.telemetryEndpoint(in: info) != nil && bundleID == "com.usetexo.app"
            && env["TEXO_HOME"] == nil && env["TEXO_PROBE"] == nil && env["TEXO_SMOKE"] == nil
            && env["TEXO_TELEMETRY_DISABLED"] != "1" && build != "unknown"
    }

    /// Opt-in actual-Model probe only. Every dependency is a controlled original
    /// API object; this cannot enable collection or replace a configured client.
    func preparePrivateModelProbe(client:TelemetryClient,root:URL,observed:@escaping @MainActor (Bool)->Void)throws {
        let env=ProcessInfo.processInfo.environment
        guard env["TEXO_PROBE"]=="telemetry-preferences-model",env["TEXO_TELEMETRY_DISABLED"]=="1",env["TEXO_HOME"]==root.path,Paths.root()==root.path,
              root.path.range(of:#"^/(?:private/)?tmp/\.texo-probe-telemetry-model-[^/]+$"#,options:.regularExpression) != nil,
              !Self.eligible,!configured,self.client==nil,
              (try? String(contentsOf:root.appendingPathComponent(".telemetry-model-probe"),encoding:.utf8))=="synthetic-v1\n" else{throw CocoaError(.fileReadNoPermission)}
        try BrowserVaultOwnership.checkPaths(root:root.path,children:[".telemetry-model-probe","telemetry.json"])
        self.client=client;probeConfigurationObserved=observed
    }

    /// The original Native switch and Web adapter share this ordered completion.
    /// Ineligible builds may clear their own queue but never enable collection.
    @discardableResult func configure(enabled: Bool, confirming:Bool=false) -> Task<Bool, Never> {
        probeConfigurationObserved?(enabled)
        guard !enabled || collectionAllowed else {return Task {true}}
        if client == nil {
            guard let endpoint = AppSettings.telemetryEndpoint(in: Bundle.main.infoDictionary)
            else { return Task { true } }
            let os = ProcessInfo.processInfo.operatingSystemVersion
            #if arch(arm64)
            let arch = "arm64"
            #else
            let arch = "x86_64"
            #endif
            client = TelemetryClient(
                file: URL(fileURLWithPath: Paths.root()).appendingPathComponent("telemetry.json"),
                endpoint: endpoint,
                version: webProduct?.version ?? Build.sha, os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", arch: arch,
                product:webProduct == nil ? .native:.web)
        }
        guard confirming || !configured || self.enabled != enabled || enabled && !applied else {return application ?? Task {true}}
        guard let client else {return Task {false}}
        configured = true; self.enabled = enabled; applied = false; seconds = 0
        lastTick = ProcessInfo.processInfo.systemUptime
        timer?.cancel(); timer = nil
        configurationGeneration &+= 1
        let generation=configurationGeneration,previous=application
        // Applying a preference cannot be canceled by a later UI edit. Every
        // opt-out reaches the original actor before a later opt-in can collect.
        let applying=Task { @MainActor [self] in
            _ = await previous?.value
            if enabled,let webProduct {
                guard generation==configurationGeneration,self.enabled,collectionAllowed else{return false}
                guard await client.bindProduct(.web,version:webProduct.version),generation==configurationGeneration,self.enabled,collectionAllowed else{return false}
                guard let webDeadline,let webLease,
                      await client.authorizeCollection(until:webDeadline,validating:{webProduct.current && webLease()}),generation==configurationGeneration,self.enabled,collectionAllowed else{return false}
            }
            let confirmed=await client.setEnabled(enabled)
            guard confirmed,enabled,generation==configurationGeneration,collectionAllowed else{return confirmed}
            applied=true
            timer=Task { @MainActor [self] in
                defer {if generation==configurationGeneration{applied=false}}
                guard !Task.isCancelled,generation==configurationGeneration,collectionAllowed else{return}
                let directory = crashDirectory ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Logs/DiagnosticReports")
                await client.collectCrashes(in: directory)
                guard !Task.isCancelled,generation==configurationGeneration,collectionAllowed else{return}
                await client.flush()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard !Task.isCancelled,generation==configurationGeneration else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    let delta = now - lastTick
                    lastTick = now
                    guard collectionAllowed else {seconds=0;continue}
                    let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
                    let active=webProduct?.active ?? NSApp.isActive
                    seconds += TelemetryCollectionPolicy.activeSeconds(delta:delta,foreground:active,idle:idle)
                    ticks += 1
                    if ticks % 6 == 0 {
                        if seconds > 0,collectionAllowed { await client.active(seconds: min(seconds, 60)) }
                        seconds = 0
                        if collectionAllowed {await client.flush()}
                    }
                }
            }
            return confirmed
        }
        application=applying
        return applying
    }

    func feature(_ feature: TelemetryFeature) {
        guard enabled,collectionAllowed,let client else { return }
        let generation=configurationGeneration
        Task { @MainActor [self] in
            guard enabled,generation==configurationGeneration,collectionAllowed else{return}
            await client.feature(feature)
        }
    }
}
