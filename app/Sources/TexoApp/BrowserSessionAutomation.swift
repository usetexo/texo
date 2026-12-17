import AppKit
import TexoCore

/// Per-pane transport service. It borrows the actual Model-owned browser and
/// never selects a tab, creates an identity, or owns a second business model.
@MainActor
final class BrowserSessionAutomation {
    private var busy = Set<String>()
    private var profileChanges = Set<String>()
    func beginProfileChange(session: String, tab: String) -> Bool {
        guard !profileChanges.contains(session), !busy.contains(tab) else { return false }
        profileChanges.insert(session)
        return true
    }
    func endProfileChange(session: String) { profileChanges.remove(session) }
    private var handled: [String: Double] = [:]
    struct Failure: LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { message }
    }
    @MainActor private final class Pending {
        var continuation: CheckedContinuation<Data, Error>?
        init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }
        func finish(_ result: Result<Data, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }
    static func publicURL(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw) else { return "[invalid URL]" }
        parts.user = nil
        parts.password = nil
        return parts.string ?? "[invalid URL]"
    }
    static func error(_ code: String, _ message: String) -> [String: Any] {
        ["ok": false, "error": ["code": code, "message": message]]
    }
    func checkDeadline(_ request: [String: Any]) -> [String: Any]? {
        let now = Date().timeIntervalSince1970 * 1000
        guard request["request_id"] is String,
              let expires = request["expires_ms"] as? Double,
              expires > now, expires <= now + 26_000 else {
            return Self.error("expired_or_duplicate", "请求已过期或重复；先观察当前状态，不自动重放")
        }
        return nil
    }
    func accept(_ request: [String: Any]) -> [String: Any]? {
        let now = Date().timeIntervalSince1970 * 1000
        handled = handled.filter { $0.value > now }
        if let error=checkDeadline(request){return error}
        let id=request["request_id"] as! String
        guard handled[id]==nil else{return Self.error("expired_or_duplicate", "请求已过期或重复；先观察当前状态，不自动重放")}
        handled[id]=request["expires_ms"] as? Double
        return nil
    }
    func perform(_ request: [String: Any], pane: WebPane,
                 isCurrent: @escaping @MainActor () -> Bool) async -> [String: Any] {
        let now = Date().timeIntervalSince1970 * 1000
        guard let expires = request["expires_ms"] as? Double else {
            return Self.error("invalid_request", "请求缺少过期时间")
        }
        let tab = pane.automationTabID
        guard !busy.contains(tab), !profileChanges.contains(pane.sessionID) else { return Self.error("busy", "该网页正在执行另一操作") }
        busy.insert(tab)
        defer { busy.remove(tab) }
        let chromium = pane.chromiumView
        let current = { isCurrent() && pane.chromiumView === chromium && !pane.chromiumDiscarded && !pane.profileRetired }
        do {
            guard current(), chromium?.hasBrowser == true else {
                throw Failure(code: "not_ready", message: "实际网页尚未就绪或已回收；显式 connect 或打开原 session 后重试")
            }
            pane.touch()
            var arguments = request
            let action = request["action"] as? String ?? ""
            if action == "wait" {
                guard let timeout = request["timeout_ms"] as? Int, (1...20_000).contains(timeout),
                      let selector = request["selector"] as? String, !selector.isEmpty else {
                    throw Failure(code: "invalid_request", message: "wait 需要 selector 和 1–20000ms 超时")
                }
                let end = min(expires, now + Double(timeout))
                while true {
                    guard current() else { throw Failure(code: "disconnected", message: "原网页宿主已替换或关闭") }
                    let value = try await evaluate(arguments, pane: pane, deadline: end)
                    if value["ok"] as? Bool != true { return value }
                    if value["ready"] as? Bool == true { break }
                    guard Date().timeIntervalSince1970 * 1000 < end else {
                        throw Failure(code: "timeout", message: "等待元素超时；没有重放动作")
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                arguments["action"] = "observe"
                arguments["expires_ms"] = expires
            } else if !["observe", "act", "navigate"].contains(action) {
                throw Failure(code: "invalid_action", message: "不支持的网页动作")
            }
            guard current() else { throw Failure(code: "disconnected", message: "原网页宿主已替换或关闭") }
            let result = try await evaluate(arguments, pane: pane, deadline: expires)
            guard current() else { throw Failure(code: "disconnected", message: "原网页宿主已替换；结果未确认，请观察，勿重放") }
            return result.merging(["session_id": pane.sessionID, "tab_id": tab, "host": pane.engine.rawValue]) { _, new in new }
        } catch let error as Failure { return Self.error(error.code, error.message) }
        catch { return Self.error("execution_failed", "网页调用未完成；动作可能已执行，请先观察。\(error.localizedDescription)") }
    }
    private func evaluate(_ arguments: [String: Any], pane: WebPane, deadline: Double) async throws -> [String: Any] {
        let now = Date().timeIntervalSince1970 * 1000
        guard deadline > now else { throw Failure(code: "timeout", message: "网页请求超时；先观察，勿重放") }
        var args = arguments
        // Lease authority belongs to the native host, never the untrusted page.
        args.removeValue(forKey: "target")
        // Renderer checks this too: a timed-out queued callback cannot act later.
        args["expires_ms"] = min(deadline, now + 5_000)
        let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
        let expression = "JSON.stringify((\(BrowserDocument.script))(\(String(decoding: data, as: UTF8.self))))"
        let result: Data = try await withCheckedThrowingContinuation { continuation in
            let pending = Pending(continuation)
            let timeout = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(min(5_000, deadline - now)))
                if !Task.isCancelled { pending.finish(.failure(Failure(code: "timeout", message: "网页响应超时；动作可能已执行，先观察，勿重放"))) }
            }
            let completion: @MainActor @Sendable (Any?, Error?) -> Void = { value, error in
                timeout.cancel()
                if let error { pending.finish(.failure(error)); return }
                guard let string = value as? String, let bytes = string.data(using: .utf8), bytes.count <= 524_288 else {
                    pending.finish(.failure(Failure(code: "invalid_result", message: "网页响应无效或超过 512 KiB；缩小读取范围")))
                    return
                }
                pending.finish(.success(bytes))
            }
            if let chromium = pane.chromiumView, chromium.hasBrowser {
                chromium.evaluateJavaScript(expression) { value, error in
                    MainActor.assumeIsolated { completion(value, error) }
                }
            } else { pending.finish(.failure(Failure(code: "disconnected", message: "网页宿主已断开"))) }
        }
        guard let value = try JSONSerialization.jsonObject(with: result) as? [String: Any] else {
            throw Failure(code: "invalid_result", message: "网页没有返回结构化结果")
        }
        return value
    }
}

extension WorkspaceModel {
    func handleBrowserCommand(_ request: [String: Any]) async -> [String: Any] {
        if NativeBusinessHost.isHeadless {
            if let error=browserSessionAutomation.checkDeadline(request){return error}
            // Only an already-received exact original request can bypass the
            // outer duplicate fence. This reads its receipt, never the action.
            if let received=webBrowserEnvironments.receivedBrowserRequest(request){return received}
        }
        if let error = browserSessionAutomation.accept(request) { return error }
        let action = request["action"] as? String ?? ""
        let catalog = BrowserProfileCatalog(profiles: WebCredentialVault.shared.syncedProfiles())
        let page = request["page"] as? [String: Any] ?? [:]
        let offset = page["offset"] as? Int ?? 0, limit = page["limit"] as? Int ?? 40
        guard (0...100_000).contains(offset), (1...200).contains(limit) else {
            return BrowserSessionAutomation.error("invalid_page", "offset 需要 0–100000，limit 需要 1–200")
        }
        if action == "profiles" { return catalog.page(offset: offset, limit: limit) }
        if action == "resolve-profile" {
            do {
                let token = try catalog.resolve(request["profile"] as? [String: String] ?? [:])
                return ["ok": true, "profile": catalog.identity(token: token)]
            } catch let error as BrowserProfileCatalog.Failure { return BrowserSessionAutomation.error(error.code, error.message) }
            catch { return BrowserSessionAutomation.error("invalid_profile", "身份选择器无效") }
        }
        // Web borrows only a previously enrolled Chromium page. Never let a
        // headless command prepare a Native WebPane/CEF or another identity.
        if NativeBusinessHost.isHeadless {return await webBrowserEnvironments.browser(request)}
        if action == "tabs" {
            let filter = request["session"] as? String
            let matching = sessions.filter { session in
                guard case .web = session.kind else { return false }
                return !session.archived && (filter == nil || filter == session.id)
            }.sorted { $0.id < $1.id }
            let tabs: [[String: Any]] = matching.dropFirst(offset).prefix(limit).compactMap { session in
                guard case let .web(url, _, _) = session.kind, !session.archived else { return nil }
                let pane = webPane(for: session)
                let owner = workspaces.owner(of: session.id)
                let workspace = owner.flatMap { workspaces[$0] }
                let ready = !session.usesRemoteBrowser && (pane.map { !$0.chromiumDiscarded && !$0.contentProcessStopped && $0.chromiumView?.hasBrowser == true } ?? false)
                return ["session_id": session.id, "workspace_id": owner as Any? ?? NSNull(),
                        "folder_id": workspace?.layout.placement[session.id] as Any? ?? NSNull(), "tab_id": pane?.automationTabID as Any? ?? NSNull(),
                        "title": String(session.displayName.prefix(512)), "url": String(BrowserSessionAutomation.publicURL(pane?.currentURL ?? url).prefix(2048)),
                        "profile": catalog.identity(token: session.webProfile),
                        "host_profile": pane.map { catalog.identity(token: $0.profile) } as Any? ?? NSNull(),
                        "profile_consistent": pane.map { $0.profile == session.webProfile } as Any? ?? NSNull(),
                        "host": session.usesRemoteBrowser ? "remote_unsupported" : pane?.engine.rawValue ?? "unloaded",
                        "host_process": ProcessInfo.processInfo.processIdentifier,
                        "capabilities": ["ready": ready, "structured_read": ready, "element_actions": ready,
                                         "background_execution": ready, "snapshot_guard": true, "main_document_only": true]]
            }
            return ["ok": true, "tabs": tabs, "offset": offset, "limit": limit,
                    "total": matching.count, "has_more": offset + tabs.count < matching.count]
        }
        if (request["action"] as? String)?.hasPrefix("environment_") == true {
            return handleBrowserEnvironmentCommand(request)
        }
        var request = request
        var environmentID: String?
        do {
            let target = request["target"] as? [String: Any] ?? [:]
            if let id = target["environment"] as? String {
                guard ["observe", "wait", "act", "navigate"].contains(action) else {
                    return BrowserSessionAutomation.error("invalid_action", "环境访问仅支持读取和页面操作；保留原浏览身份")
                }
                let environment = try browserEnvironments.environment(id)
                let actor = target["actor"] as? String ?? ""
                let token = target["lease"] as? String ?? ""
                try requireBrowserEnvironmentActor(actor)
                try browserEnvironments.begin(id, actor: actor, token: token, now: Date().timeIntervalSince1970 * 1000)
                environmentID = id
                var resolved = target
                resolved["session"] = environment.sessionID
                request["target"] = resolved
            } else if let session = (target["session"] ?? request["session"]) as? String,
                      browserEnvironments.environment(forSession: session) != nil {
                return BrowserSessionAutomation.error("environment_required", "此网页已登记为浏览器环境，请通过绑定任务和环境占用操作")
            }
        } catch { return browserEnvironmentFailure(error) }
        defer { if let environmentID { browserEnvironments.finish(environmentID) } }
        let target = request["target"] as? [String: Any] ?? [:]
        guard let id = (target["session"] ?? request["session"]) as? String,
              let session = sessions.first(where: { $0.id == id && !$0.archived }),
              case .web = session.kind else {
            return BrowserSessionAutomation.error("session_not_found", "需要精确、未归档的 web session ID；先用 browser tabs 查询")
        }
        guard !session.usesRemoteBrowser else { return BrowserSessionAutomation.error("unsupported_host", "当前接口仅支持本机实际网页宿主") }
        if action == "set-profile" {
            guard let tab = target["tab"] as? String, let pane = webPane(for: session), pane.automationTabID == tab else {
                return BrowserSessionAutomation.error("stale_tab", "需要当前精确 tab ID；先查询 tabs，未加载时显式 connect")
            }
            guard browserSessionAutomation.beginProfileChange(session: id, tab: tab) else {
                return BrowserSessionAutomation.error("busy", "该网页正在执行另一操作或换身份")
            }
            defer { browserSessionAutomation.endProfileChange(session: id) }
            do {
                let token = try catalog.resolve(request["profile"] as? [String: String] ?? [:])
                try await changeWebProfile(token, for: id)
                guard let updated = sessions.first(where: { $0.id == id && !$0.archived }), updated.webProfile == token,
                      let replacement = webPane(for: updated), replacement.profile == token else {
                    return BrowserSessionAutomation.error("profile_change_unconfirmed", "身份切换尚未确认；先查询 tabs，勿自动重放")
                }
                return ["ok": true, "session_id": id, "previous_tab_id": tab,
                        "tab_id": replacement.automationTabID, "profile": catalog.identity(token: token),
                        "host": replacement.engine.rawValue, "reloaded": replacement.automationTabID != tab,
                        "ready": !replacement.chromiumDiscarded && replacement.chromiumView?.hasBrowser == true,
                        "requires_observe": true]
            } catch let error as BrowserProfileCatalog.Failure { return BrowserSessionAutomation.error(error.code, error.message) }
            catch { return BrowserSessionAutomation.error("profile_change_unconfirmed", "身份切换未确认；先查询 tabs，勿自动重放") }
        }
        if request["action"] as? String == "connect" {
            prepareWebPane(for: session)
            guard let pane = webPane(for: session) else { return BrowserSessionAutomation.error("not_ready", "网页尚未准备好") }
            return ["ok": true, "session_id": id, "tab_id": pane.automationTabID, "host": pane.engine.rawValue,
                    "profile": catalog.identity(token: session.webProfile),
                    "ready": !pane.chromiumDiscarded && pane.chromiumView?.hasBrowser == true]
        }
        guard let pane = webPane(for: session) else { return BrowserSessionAutomation.error("not_loaded", "网页尚未加载；显式 browser connect --session ID，或打开原 session") }
        if let tab = target["tab"] as? String {
            guard tab == pane.automationTabID else { return BrowserSessionAutomation.error("stale_tab", "原 tab 已替换；重新查询并观察") }
        } else if action != "observe" { return BrowserSessionAutomation.error("tab_required", "动作和等待必须携带精确 tab ID") }
        if let environmentID {
            do { try validateBrowserEnvironmentIdentity(environmentID, pane: pane) }
            catch { return browserEnvironmentFailure(error) }
        }
        let leaseActor = target["actor"] as? String ?? ""
        let leaseToken = target["lease"] as? String ?? ""
        let guardedEnvironment = environmentID
        return await browserSessionAutomation.perform(request, pane: pane) { [weak self, weak pane] in
            guard let self, let pane else { return false }
            if let guardedEnvironment {
                do {
                    try self.requireBrowserEnvironmentActor(leaseActor)
                    try self.browserEnvironments.validate(guardedEnvironment, actor: leaseActor, token: leaseToken,
                                                         now: Date().timeIntervalSince1970 * 1000)
                    try self.validateBrowserEnvironmentIdentity(guardedEnvironment, pane: pane)
                } catch { return false }
            }
            return self.sessions.contains(where: { $0.id == id && !$0.archived }) && self.webPane(for: session) === pane
        }
    }
}
