import TexoCore
import Combine
import CoreFoundation
import Foundation

/// The external presentation of the ORIGINAL WebPeek. This is one transient
/// page and the original FileBrowser, not a Core session or another data store.
/// Native GUI continues to use WebPeek's NSPanel implementation.
@MainActor final class WebPeekExternalPresentation {
    struct Page {
        let instance = UUID().uuidString.lowercased()
        let viewID: String
        var origin: WebPeek.Origin
        let machine: String
        var url: String?
        var browser: FileBrowser?
        var revision = 0
        var shown = true
        var busy = false
    }
    private(set) var page: Page?
    private let activity: FileActivity
    init(activity: FileActivity = .shared) { self.activity = activity }
    private var browserChange: AnyCancellable?
    private var observation: Task<Void, Never>?
    private var observationBrowser: ObjectIdentifier?
    private var observationPath: String?
    private func observeCurrent() {
        guard let current = page, current.shown, let browser = current.browser else {
            observation?.cancel(); observation = nil; observationBrowser = nil; observationPath = nil; return
        }
        let identity = ObjectIdentifier(browser), path = browser.viewing ?? browser.directory
        guard observationBrowser != identity || observationPath != path else { return }
        observation?.cancel(); observationBrowser = identity; observationPath = path
        let activity = self.activity
        observation = Task { await browser.observe(activity: activity) }
    }
    private func bindBrowser() {
        browserChange?.cancel(); browserChange = nil
        observation?.cancel(); observation = nil; observationBrowser = nil; observationPath = nil
        if let browser = page?.browser {
            browserChange = browser.objectWillChange.sink { [weak self, weak browser] _ in
                Task { @MainActor [weak self, weak browser] in
                    guard let self, let browser, self.page?.browser === browser else { return }
                    self.page?.revision += 1; self.observeCurrent()
                }
            }
        }
        observeCurrent()
    }
    @discardableResult func present(url: String, origin: WebPeek.Origin, machine: String) -> String {
        if let current = page, current.browser == nil, current.origin.owner == origin.owner, current.origin.profile == origin.profile, current.machine == machine {
            page = Page(viewID: current.viewID, origin: origin, machine: machine, url: url, revision: current.revision + 1)
            bindBrowser(); return page!.instance
        }
        page = Page(viewID: UUID().uuidString.lowercased(), origin: origin, machine: machine, url: url)
        bindBrowser(); return page!.instance
    }
    @discardableResult func present(file: String, line: Int?, origin: WebPeek.Origin, machine: String) async -> String {
        if let current = page, current.browser?.root == Files.directory(containing: file),
           !current.busy, current.browser?.viewing == file, current.origin == origin, current.machine == machine {
            if let line { current.browser?.reveal(line: line) }
            page = Page(viewID: current.viewID, origin: origin, machine: machine, browser: current.browser, revision: current.revision + 1)
            bindBrowser(); return page!.instance
        }
        let browser = FileBrowser(path: file, line: line)
        page = Page(viewID: UUID().uuidString.lowercased(), origin: origin, machine: machine, browser: browser, busy: true)
        let instance = page!.instance
        await browser.refresh()
        guard page?.instance == instance else { return instance }
        page?.busy = false; page?.revision += 1; bindBrowser()
        return instance
    }
    func close() { page = nil; bindBrowser() }
    func shown(_ shown: Bool) { if page?.shown != shown { page?.shown = shown; page?.revision += 1; observeCurrent() } }
    func navigate(_ url: String) { page?.url = url; page?.revision += 1 }
    func editFile(_ action: String, path: String? = nil, hidden: Bool? = nil) async throws {
        guard let current = page, let browser = current.browser, !current.busy else { throw CocoaError(.fileReadUnknown) }
        let instance = current.instance
        page?.busy = true
        defer { if page?.instance == instance { page?.busy = false; page?.revision += 1; observeCurrent() } }
        switch action {
        case "refresh": await browser.refresh()
        case "back": browser.closeViewing()
        case "up": await browser.goUp()
        case "hidden": guard let hidden else { throw CocoaError(.coderInvalidValue) }; browser.showsHidden = hidden
        case "open":
            guard let path, let entry = browser.entries.first(where: { $0.path == path }) else { throw CocoaError(.coderInvalidValue) }
            await browser.open(entry)
        case "directory":
            guard let path, browser.breadcrumbs.contains(where: { $0.path == path }) else { throw CocoaError(.coderInvalidValue) }
            await browser.go(to: path)
        default: throw CocoaError(.coderInvalidValue)
        }
        guard page?.instance == instance else { throw CocoaError(.fileReadUnknown) }
    }
}

/// Finite document/source adapter. It resolves through the original Model and
/// WebPeek, never opens a panel, starts a runtime, or creates a persistent row.
@MainActor final class NativeWebPeek {
    typealias Scope = NativeAgentConnection.Scope
    struct Target {
        let origin: RuntimeDraftRead.Origin
        let web: WebPeek.Origin
        let file: WebPeek.Origin
        let localPath: @MainActor (String) async throws -> String
    }
    struct Bound {
        let scope: Scope
        let source: RuntimeDraftRead.Origin
        let target: Target
        let requestID: String
    }
    private let presentation: WebPeekExternalPresentation
    private let resolve: @MainActor (Scope, RuntimeDraftRead.Origin) async throws -> Target
    private var bound: Bound?
    private struct Request { let fingerprint: String; let scope: Scope; var outcome: String; var instance: String? }
    private var cancelled: [String: Scope] = [:]
    private var latestOpening: String?
    private func opening(_ request: String) -> Bool { latestOpening == request && requests[request]?.outcome == "pending" }
    private var requests: [String: Request] = [:]
    init(presentation: WebPeekExternalPresentation,
         resolve: @escaping @MainActor (Scope, RuntimeDraftRead.Origin) async throws -> Target) {
        self.presentation = presentation; self.resolve = resolve
    }
    private func invalid() -> CocoaError { CocoaError(.coderInvalidValue) }
    private func fields(_ value: [String: Any], _ expected: Set<String>) throws {
        guard Set(value.keys) == expected else { throw invalid() }
    }
    private func string(_ value: Any?, max: Int = 8192) throws -> String {
        guard let s = value as? String, !s.isEmpty, s.utf8.count <= max, !s.contains("\0") else { throw invalid() }; return s
    }
    private func uuid(_ value: Any?) throws -> String {
        let s = try string(value, max: 36); guard UUID(uuidString: s)?.uuidString.lowercased() == s else { throw invalid() }; return s
    }
    private func origin(_ value: Any?) throws -> RuntimeDraftRead.Origin {
        guard let raw = value as? [String: Any], let source = raw["source"] as? [String: Any] else { throw invalid() }
        try fields(raw, ["protocol", "machine", "source", "session", "created", "kind"])
        try fields(source, ["protocol", "resource", "root", "incarnation"])
        let value = try JSONDecoder().decode(RuntimeDraftRead.Origin.self, from: JSONSerialization.data(withJSONObject: raw))
        guard value.valid, value.created <= 9_007_199_254_740_991 else { throw invalid() }; return value
    }
    static func webURL(_ raw: String) throws -> String {
        guard let url = URL(string: raw), ["http", "https", "file"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, !raw.contains("\0"), raw.utf8.count <= 8192,
              url.scheme?.lowercased() != "file" || (url.host == nil || url.host == "" || url.host?.lowercased() == "localhost") else { throw CocoaError(.coderInvalidValue) }
        return url.absoluteString
    }
    private func own(_ scope: Scope) -> Bool {
        guard let bound else { return false }
        return bound.scope == scope
    }
    private func openReply(_ scope: Scope, request: String) throws -> [String: Any] {
        var value = try snapshot(scope)
        guard let record = requests[request] else { throw invalid() }
        let outcome = record.outcome == "external" || record.outcome == "opened" && record.instance != presentation.page?.instance ? "retired" : record.outcome
        value["operation"] = ["requestID": request, "outcome": outcome, "instance": record.instance as Any? ?? NSNull()]
        return value
    }
    func retire(client: String) {
        if bound?.scope.client == client { presentation.close(); bound = nil }
        // The original host has revoked this client lease before calling us;
        // its old requests can no longer be admitted or resurrect a page.
        requests = requests.filter { $0.value.scope.client != client }
        cancelled = cancelled.filter { $0.value.client != client }
        if let latestOpening, requests[latestOpening] == nil { self.latestOpening = nil }
    }
    private func snapshot(_ scope: Scope) throws -> [String: Any] {
        guard own(scope), let p = presentation.page, let b = bound else { return ["format": 1, "peek": NSNull()] }
        func nullable(_ value: String?) -> Any { value as Any? ?? NSNull() }
        var value: [String: Any] = ["instance": p.instance, "viewID": p.viewID, "revision": p.revision, "shown": p.shown,
            "machine": p.machine, "busy": p.busy, "kind": p.browser == nil ? "web" : "file",
            "url": nullable(p.url), "origin": try JSONSerialization.jsonObject(with: JSONEncoder().encode(b.source)),
            "folder": nullable(p.origin.folder), "parent": nullable(p.origin.parent), "profile": nullable(p.origin.profile),
            "profileName": nullable(p.origin.profileName), "owner": nullable(p.origin.owner)]
        if let browser = p.browser {
            var file: [String: Any] = ["root": browser.root, "directory": browser.directory,
                "viewing": nullable(browser.viewing), "selected": nullable(browser.selected), "failure": nullable(browser.failure),
                "showsHidden": browser.showsHidden, "canGoUp": browser.canGoUp,
                "entries": browser.entries.map { ["path": $0.path, "name": $0.name, "isDirectory": $0.isDirectory,
                    "isSymlink": $0.isSymlink, "isHidden": $0.isHidden, "size": $0.size,
                    "modified": $0.modified.timeIntervalSince1970] as [String: Any] },
                "breadcrumbs": browser.breadcrumbs.map { ["path": $0.path, "name": $0.name] }]
            if let request = browser.lineRequest { file["line"] = request.line; file["lineSerial"] = request.serial }
            if let preview = browser.preview {
                switch preview {
                case let .text(text): file["preview"] = ["kind": Files.isMarkdown(browser.viewing ?? "") ? "markdown" : "text", "text": text]
                case .empty: file["preview"] = ["kind": "empty"]
                case .image: file["preview"] = ["kind": "image"]
                case .word: file["preview"] = ["kind": "word"]
                case let .binary(size): file["preview"] = ["kind": "binary", "size": size]
                case let .tooLarge(size): file["preview"] = ["kind": "tooLarge", "size": size]
                case let .directory(count): file["preview"] = ["kind": "directory", "count": count]
                case let .unreadable(message): file["preview"] = ["kind": "unreadable", "message": message]
                }
            }
            value["file"] = file
        }
        return ["format": 1, "peek": value]
    }
    func handle(_ scope: Scope, command: [String: Any], validate: @escaping @MainActor () throws -> Void) async throws -> [String: Any] {
        try validate(); guard scope.valid else { throw invalid() }
        let action = try string(command["action"], max: 24)
        if action == "cancel-open" {
            try fields(command, ["action", "requestID"])
            let request = try uuid(command["requestID"])
            if let record = requests[request] { guard record.scope == scope else { throw invalid() }; requests[request]?.outcome = "retired" }
            else { guard cancelled.count < 4096, cancelled[request] == nil || cancelled[request] == scope else { throw invalid() }; cancelled[request] = scope }
            if latestOpening == request { latestOpening = nil }
            if bound?.scope == scope, bound?.requestID == request { presentation.close(); bound = nil }
            // Old-document cleanup is metadata only; it never returns page data.
            return ["format": 1, "peek": NSNull()]
        }
        if action == "read" {
            try fields(command, ["action"])
            if own(scope), let original = bound {
                let instance = presentation.page?.instance
                do { _ = try await resolve(scope, original.source); try validate() }
                catch { if own(scope), presentation.page?.instance == instance { presentation.close(); bound = nil }; return try snapshot(scope) }
            }
            return try snapshot(scope)
        }
        if action == "open" {
            try fields(command, ["action", "requestID", "origin", "target"])
            let request = try uuid(command["requestID"]), source = try origin(command["origin"])
            guard let raw = command["target"] as? [String: Any], let kind = raw["kind"] as? String else { throw invalid() }
            let fingerprint = RuntimeDraftRead.hash(try JSONSerialization.data(withJSONObject: ["scope": [scope.nativeEpoch, scope.resource, scope.client, scope.window, scope.document, scope.source, scope.workspace], "command": command], options: .sortedKeys))
            if let old = requests[request] { guard old.fingerprint == fingerprint else { throw invalid() }; return try openReply(scope, request: request) }
            guard requests.count < 4096 else { throw CocoaError(.fileWriteUnknown) }
            if let retired = cancelled[request] { guard retired == scope else { throw invalid() }; return ["format": 1, "peek": NSNull(), "operation": ["requestID": request, "outcome": "retired", "instance": NSNull()]] }
            requests[request] = Request(fingerprint: fingerprint, scope: scope, outcome: "pending")
            latestOpening = request
            do {
            let target = try await resolve(scope, source); try validate()
            guard opening(request) else { requests[request]?.outcome = "retired"; return try openReply(scope, request: request) }
            guard target.origin == source else { throw invalid() }
            let isWeb: Bool, path: String?, url: String?, line: Int?
            switch kind {
            case "web": try fields(raw, ["kind", "url"]); isWeb = true; url = try Self.webURL(string(raw["url"])); path = nil; line = nil
            case "file":
                guard Set(raw.keys) == ["kind", "path"] || Set(raw.keys) == ["kind", "path", "line"] else { throw invalid() }
                let supplied = try string(raw["path"]); guard supplied.hasPrefix("/") else { throw invalid() }
                if let n = raw["line"] as? NSNumber { guard CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.rounded() == n.doubleValue, n.intValue > 0, n.intValue <= 9_007_199_254_740_991 else { throw invalid() }; line = n.intValue }
                else { guard raw["line"] == nil else { throw invalid() }; line = nil }
                let local = try await target.localPath(supplied)
                guard opening(request) else { requests[request]?.outcome = "retired"; return try openReply(scope, request: request) }
                let fileTarget = await Task.detached(priority: .utility) { Files.openTarget(path: local) }.value
                switch fileTarget {
                case .files: isWeb = false; path = local; url = nil
                case .web: isWeb = true; path = nil; url = URL(fileURLWithPath: local).absoluteString
                case .system:
                    try validate(); _ = try await resolve(scope, source); try validate()
                    guard opening(request) else { requests[request]?.outcome = "retired"; return try openReply(scope, request: request) }
                    requests[request]?.outcome = "external"
                    // A finite, single-delivery system-open preparation. Native
                    // never invokes NSWorkspace in the business helper. A lost
                    // reply is not another invitation to launch an external app.
                    var reply = try snapshot(scope)
                    reply["operation"] = ["requestID": request, "outcome": "external", "instance": NSNull()]
                    reply["external"] = ["path": local]
                    return reply
                }
                try validate()
                guard try await resolve(scope, source).origin == source else { throw invalid() }
            default: throw invalid()
            }
            try validate()
            guard opening(request) else { requests[request]?.outcome = "retired"; return try openReply(scope, request: request) }
            if let old = bound, old.source != source || old.scope != scope { presentation.close() }
            bound = Bound(scope: scope, source: source, target: target, requestID: request)
            let instance: String
            if isWeb { instance = presentation.present(url: url!, origin: target.web, machine: "local") }
            else { instance = await presentation.present(file: path!, line: line, origin: target.file, machine: "local") }
            requests[request]?.instance = instance
            guard opening(request), own(scope), bound?.requestID == request, presentation.page?.instance == instance else {
                requests[request]?.outcome = "retired"; return try openReply(scope, request: request)
            }
            try validate(); requests[request]?.outcome = "opened"
            return try openReply(scope, request: request)
            } catch {
                if bound?.requestID == request, bound?.scope == scope { presentation.close(); bound = nil }
                if requests[request]?.outcome == "pending" { requests[request]?.outcome = "not-opened" }
                throw error
            }
        }
        guard own(scope), let p = presentation.page, let b = bound else { throw invalid() }
        let instance = try uuid(command["instance"])
        guard p.instance == instance else { throw invalid() }
        if action == "close" { try fields(command, ["action", "instance"]); presentation.close(); bound = nil; return try snapshot(scope) }
        if action == "shown" {
            try fields(command, ["action", "instance", "shown"])
            guard let n = command["shown"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw invalid() }
            if n.boolValue { _ = try await resolve(scope, b.source); try validate(); guard own(scope), presentation.page?.instance == instance else { throw invalid() } }
            presentation.shown(n.boolValue); return try snapshot(scope)
        }
        _ = try await resolve(scope, b.source); try validate()
        guard own(scope), presentation.page?.instance == instance else { throw invalid() }
        if action == "watch" {
            try fields(command, ["action", "instance", "revision"])
            guard let revision = command["revision"] as? NSNumber, CFGetTypeID(revision) != CFBooleanGetTypeID(),
                  revision.doubleValue.rounded() == revision.doubleValue, revision.intValue >= 0 else { throw invalid() }
            if presentation.page?.revision == revision.intValue { return ["format": 1, "peek": NSNull(), "unchanged": true] }
            return try snapshot(scope)
        }
        if action == "navigate" {
            try fields(command, ["action", "instance", "url"]); guard p.browser == nil else { throw invalid() }
            presentation.navigate(try Self.webURL(string(command["url"]))); return try snapshot(scope)
        }
        if action == "promote" {
            try fields(command, ["action", "instance"])
            var reply = try snapshot(scope)
            let target: [String: Any]
            if let browser = p.browser { target = ["kind": "file", "path": browser.viewing ?? browser.directory] }
            else { guard let url = p.url else { throw invalid() }; target = ["kind": "web", "url": url, "profile": p.origin.profile as Any? ?? NSNull(), "onHost": false] }
            // Preparation is read-only. Main persists the existing creation UUID
            // before closing this original peek and attempting Core creation.
            reply["promotion"] = ["instance": instance, "target": target, "machine": p.machine]
            return reply
        }
        if action == "file" {
            guard let operation = command["operation"] as? String else { throw invalid() }
            switch operation {
            case "refresh", "back", "up": try fields(command, ["action", "instance", "operation"])
            case "hidden":
                try fields(command, ["action", "instance", "operation", "hidden"])
                guard let n = command["hidden"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw invalid() }
            case "open", "directory": try fields(command, ["action", "instance", "operation", "path"])
            default: throw invalid()
            }
            try await presentation.editFile(operation, path: command["path"] as? String, hidden: command["hidden"] as? Bool)
            try validate(); guard own(scope), presentation.page?.instance == instance else { throw invalid() }
            return try snapshot(scope)
        }
        throw invalid()
    }
}
