import Foundation
import Darwin

public enum TelemetryFeature: String, Codable, Sendable {
    case terminal, claude, codex, opencode, deepseek, web, files, workspace, remote
}

/// Selects only an existing product's crash identities. It does not grant
/// consent or collection eligibility and never accepts caller supplied IDs.
public enum TelemetryProduct: Sendable, Equatable {
    case native, web
    var crashBundles: Set<String> {
        switch self {
        case .native: ["com.usetexo.app", "com.usetexo.app.dev"]
        case .web: ["org.coai.texo.web", "org.coai.texo.web.business"]
        }
    }
    func acceptsCrashFilename(_ name:String)->Bool {
        let prefixes = self == .native ? ["Context-", "texo-"] : ["Context-", "texo Web-", "texo-web-"]
        return prefixes.contains(where:name.hasPrefix)
    }
}

/// Pure admission checks, separate from the App's signature/process inspection.
/// A true result here alone can never start a collector.
public enum TelemetryCollectionPolicy {
    public static func activeSeconds(delta:TimeInterval,foreground:Bool,idle:TimeInterval)->Int {
        foreground && idle<60 && delta>0 && delta<10 ? Int(delta):0
    }
    public static func webHelper(environment:[String:String],arguments:[String],root:String,defaultRoot:String)->Bool {
        guard environment["TEXO_HOME"] == defaultRoot,root == defaultRoot,
              arguments.contains("--business-host-stdio") else{return false}
        let denied=["TEXO_PROBE","TEXO_SMOKE","TEXO_TELEMETRY_DISABLED","TEXO_NATIVE_BUSINESS_BIN","TEXO_NATIVE_BUSINESS_BINDING"]
        return !denied.contains(where:{environment[$0] != nil}) && !arguments.contains(where:{
            $0 == "--business-host-gui-lifecycle-check" || $0.hasPrefix("--shot") || $0 == "--live-data-readonly"
        })
    }
}

public struct TelemetryCrash: Codable, Sendable, Equatable {
    public struct Frame: Codable, Sendable, Equatable {
        public var image_uuid: String
        public var offset: UInt64
    }
    public var exception: String
    public var signal: String
    public var frames: [Frame]
}

public struct TelemetryEvent: Codable, Sendable {
    public var id: String
    public var install_id: String
    public var session_id: String
    public var kind: String
    public var at: Int64
    public var version: String
    public var os: String
    public var arch: String
    public var active_seconds: Int
    public var feature: TelemetryFeature?
    public var crash: TelemetryCrash?
}

/// Only allowlisted, structured fields leave the device. No log text or report files are uploaded.
public enum TelemetryCrashParser {
    public struct Report: Sendable {
        public var id: String
        public var version: String
        public var crash: TelemetryCrash
    }

    public static func parse(_ data: Data, product:TelemetryProduct = .native) -> Report? {
        guard data.count < 8 * 1024 * 1024,
              let newline = data.firstIndex(of: 10),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["bug_type"] as? String == "309",
              let bundleID=header["bundleID"] as? String,product.crashBundles.contains(bundleID),
              let id = header["incident_id"] as? String, UUID(uuidString: id) != nil,
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any],
              let bundle = body["bundleInfo"] as? [String: Any],
              bundle["CFBundleIdentifier"] as? String == bundleID,
              let version = bundle["CFBundleVersion"] as? String, safeToken(version, limit: 48),
              let exception = body["exception"] as? [String: Any],
              let type = exception["type"] as? String, safeToken(type, limit: 64),
              let signal = exception["signal"] as? String, safeToken(signal, limit: 32),
              signal != "SIGKILL", signal != "SIGTERM",
              let threads = body["threads"] as? [[String: Any]],
              let images = body["usedImages"] as? [[String: Any]] else { return nil }
        let fault = body["faultingThread"] as? Int
        let thread = fault.flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { $0["triggered"] as? Bool == true }
        guard let thread, let rawFrames = thread["frames"] as? [[String: Any]] else { return nil }
        let frames = rawFrames.prefix(64).compactMap { frame -> TelemetryCrash.Frame? in
            guard let index = frame["imageIndex"] as? Int, images.indices.contains(index),
                  let uuid = images[index]["uuid"] as? String, UUID(uuidString: uuid) != nil,
                  let offset = frame["imageOffset"] as? UInt64 else { return nil }
            return .init(image_uuid: uuid.lowercased(), offset: offset)
        }
        return .init(id: id.lowercased(), version: version,
                     crash: .init(exception: type, signal: signal, frames: frames))
    }

    static func safeToken(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }
}

/// A bounded disk queue with stable event IDs: retrying a successful but unacknowledged POST is safe.
/// The actor serializes disk writes and removes only the events acknowledged by the current request.
public actor TelemetryClient {
    struct Store: Codable {
        var installID = UUID().uuidString.lowercased()
        var enabledSince: Date?
        var pending: [TelemetryEvent] = []
        var seenCrashes: [String: Date] = [:]
    }
    private var store: Store
    private let file: URL
    private let endpoint: URL
    private var version: String
    private let os: String
    private let arch: String
    private let sessionID = UUID().uuidString.lowercased()
    private var enabled = false
    private var launched = false
    private var request: Task<(Data, URLResponse), Error>?
    private var generation = 0
    private let session: URLSession
    private var product:TelemetryProduct
    private var collectionUntil:TimeInterval?
    public typealias CollectionAuthority = @MainActor @Sendable () async -> Bool
    private var collectionAuthority:CollectionAuthority?
    private var collectionRevision:UInt64=0
    private struct Permit:Equatable,Sendable {
        let generation:Int,revision:UInt64,product:TelemetryProduct,until:TimeInterval?
    }
    private var permit:Permit {.init(generation:generation,revision:collectionRevision,product:product,until:collectionUntil)}
    private var collectionAdmitted:Bool {product == .native || collectionUntil.map{ProcessInfo.processInfo.systemUptime < $0}==true}
    /// Validation is a linearized decision at the ORIGINAL MainActor owner.
    /// Reentrancy cannot exchange that decision for a newer actor lease/run.
    private func validatedPermit(matching expected:Permit?=nil)async->Permit? {
        let captured=permit
        guard expected==nil || expected==captured,collectionAdmitted else{return nil}
        if product == .native{return captured}
        guard let authority=collectionAuthority,await authority(),permit==captured,collectionAdmitted else{return nil}
        return captured
    }
    private func clearCollectionAuthority() {
        collectionRevision &+= 1;collectionUntil=nil;collectionAuthority=nil
    }

    public init(file: URL, endpoint: URL, version: String, os: String, arch: String,
                session: URLSession? = nil, product:TelemetryProduct = .native) {
        self.file = file; self.endpoint = endpoint
        self.version = version; self.os = os; self.arch = arch
        self.product=product
        self.store = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Store.self, from: $0) } ?? Store()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.urlCache = nil
        self.session = session ?? URLSession(configuration: config)
    }

    /// The same actor/queue may have been constructed by an opt-out before
    /// the product parent was admitted. Binding cannot replace an active run.
    public func bindProduct(_ product:TelemetryProduct,version:String)->Bool {
        if self.product==product && self.version==version{return true}
        guard !enabled,!launched else{return false}
        self.product=product;self.version=version;clearCollectionAuthority();return true
    }

    /// Web authorization is checked again on the original actor at execution
    /// time, including after a cross-actor await. It cannot extend an old lease.
    public func authorizeCollection(until:TimeInterval,validating authority:@escaping CollectionAuthority)async->Bool {
        let captured=permit
        guard product == .web,until.isFinite,until>ProcessInfo.processInfo.systemUptime,
              until<=ProcessInfo.processInfo.systemUptime+12 else{return false}
        guard await authority(),permit==captured,until>ProcessInfo.processInfo.systemUptime else{return false}
        collectionRevision &+= 1;collectionUntil=until;collectionAuthority=authority;return true
    }
    /// Losing a UI lease pauses this product; only explicit consent off deletes
    /// the original queue. An old HTTP completion cannot acknowledge it.
    public func suspendCollection() {
        guard product == .web else{return}
        clearCollectionAuthority();generation+=1;request?.cancel();request=nil
    }

    /// Completion confirms the local opt-out, including removal of the disk
    /// queue. It never waits for, starts or retries an HTTP request.
    @discardableResult public func setEnabled(_ value: Bool, now: Date = Date()) async -> Bool {
        if value,product == .web {guard await validatedPermit() != nil else{return false}}
        // Even an already-off Web run fences a true request awaiting authority.
        if !value,product == .web {clearCollectionAuthority();generation+=1}
        guard value != enabled else {
            if !value { store = Store(); return removePendingFile() }
            return true
        }
        enabled = value; generation += 1
        if value {
            if store.enabledSince == nil { store.enabledSince = now }
            if !launched {
                launched = true
                append(kind: "launch", at: now)
            }
            return true
        } else {
            request?.cancel(); request = nil
            if product == .web {clearCollectionAuthority()}
            store = Store(); launched = false
            return removePendingFile()
        }
    }

    private func removePendingFile() -> Bool {
        // Never recursively remove a substituted directory or follow a link.
        guard unlink(file.path)==0 || errno==ENOENT else{return false}
        let directory=file.deletingLastPathComponent()
        let fd=open(directory.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        guard fd>=0 else{return errno==ENOENT};defer{close(fd)}
        return fsync(fd)==0
    }

    public func feature(_ feature: TelemetryFeature, now: Date = Date()) async {
        guard enabled else{return}
        if product == .web {guard await validatedPermit() != nil,enabled else{return}}
        append(kind: "feature", feature: feature, at: now)
    }

    public func active(seconds: Int, now: Date = Date()) async {
        guard enabled,(1...60).contains(seconds) else { return }
        if product == .web {guard await validatedPermit() != nil,enabled else{return}}
        append(kind: "active", seconds: seconds, at: now)
    }

    public func collectCrashes(in directory: URL, now: Date = Date()) async {
        guard enabled,let since = store.enabledSince else { return }
        let captured=permit
        if product == .web {guard await validatedPermit(matching:captured) != nil,enabled else{return}}
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for file in files where file.pathExtension == "ips" && product.acceptsCrashFilename(file.lastPathComponent) {
            guard permit==captured,collectionAdmitted else{break}
            guard let attributes = try? file.resourceValues(forKeys: Set(keys)), attributes.isRegularFile == true,
                  let at = attributes.contentModificationDate, at >= since, at >= now.addingTimeInterval(-7 * 86400),
                  let size = attributes.fileSize, size < 8 * 1024 * 1024,
                  let data = try? Data(contentsOf: file), let report = TelemetryCrashParser.parse(data,product:product),
                  store.seenCrashes[report.id] == nil else { continue }
            if product == .web {guard await validatedPermit(matching:captured) != nil,enabled else{break}}
            guard store.seenCrashes[report.id]==nil else{continue}
            store.seenCrashes[report.id] = at
            append(kind: "crash", at: at, id: report.id, crash: report.crash, crashVersion: report.version)
        }
        guard permit==captured,enabled else{return}
        store.seenCrashes = store.seenCrashes.filter { $0.value >= now.addingTimeInterval(-7 * 86400) }
        save()
    }

    public func flush(now: Date = Date()) async {
        guard enabled,request == nil else { return }
        let captured=permit
        if product == .web {guard await validatedPermit(matching:captured) != nil,enabled,request==nil else{return}}
        store.pending.removeAll { $0.at < Int64(now.timeIntervalSince1970) - 7 * 86400 }
        save()
        let batch = Array(store.pending.prefix(5))
        guard !batch.isEmpty else { return }
        let currentGeneration = generation
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(["events": batch])
        let task = Task { [self] in
            guard !Task.isCancelled else{throw URLError(.cancelled)}
            if captured.product == .web {
                guard await validatedPermit(matching:captured) != nil,!Task.isCancelled,enabled else{throw URLError(.cancelled)}
            }
            return try await session.data(for:req)
        }
        request = task
        let result = try? await task.value
        guard generation == currentGeneration else { return }
        request = nil
        guard enabled,permit==captured,collectionAdmitted,let (_, response) = result, let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return }
        let sent = Set(batch.map(\.id))
        store.pending.removeAll { sent.contains($0.id) }
        save()
    }

    private func append(kind: String, feature: TelemetryFeature? = nil, seconds: Int = 0,
                        at: Date, id: String = UUID().uuidString.lowercased(),
                        crash: TelemetryCrash? = nil, crashVersion: String? = nil) {
        guard enabled,collectionAdmitted else{return}
        store.pending.append(.init(id: id, install_id: store.installID, session_id: sessionID,
            kind: kind, at: Int64(at.timeIntervalSince1970), version: crashVersion ?? version,
            os: os, arch: arch, active_seconds: seconds, feature: feature, crash: crash))
        // Preserve launch/crash events ahead of repetitive usage while offline.
        while store.pending.count > 500 {
            let index = store.pending.firstIndex { $0.kind == "active" || $0.kind == "feature" } ?? 0
            store.pending.remove(at: index)
        }
        save()
    }

    private func save() {
        guard enabled, let data = try? JSONEncoder().encode(store) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
