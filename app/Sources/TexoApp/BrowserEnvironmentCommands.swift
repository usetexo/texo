import AppKit
import TexoCore

extension WorkspaceModel {
    func browserEnvironmentFailure(_ error: Error) -> [String: Any] {
        if let error = error as? BrowserEnvironmentStore.Failure {
            return BrowserSessionAutomation.error(error.code, error.message)
        }
        return BrowserSessionAutomation.error("environment_failed", error.localizedDescription)
    }
    func requireBrowserEnvironmentActor(_ id: String) throws {
        guard sessions.contains(where: { $0.id == id && !$0.archived && $0.isAgentSession }) else {
            throw BrowserEnvironmentStore.Failure("actor_not_found", "需要精确、未归档的 Agent 任务 ID")
        }
    }
    func validateBrowserEnvironmentIdentity(_ id: String, pane: WebPane) throws {
        let environment = try browserEnvironments.environment(id)
        guard pane.sessionID == environment.sessionID, pane.profile == environment.profile,
              pane.engine.rawValue == environment.engine else {
            throw BrowserEnvironmentStore.Failure("identity_changed", "原网页浏览身份或内核已改变，环境操作已停止")
        }
    }
    func environmentSource(_ environment: BrowserEnvironmentStore.Environment) throws -> Session {
        guard let source = sessions.first(where: { $0.id == environment.sessionID && !$0.archived }),
              case .web = source.kind, !source.usesRemoteBrowser,
              (!NativeBusinessHost.isHeadless && environment.created == nil) || environment.created == source.createdAt else {
            throw BrowserEnvironmentStore.Failure("source_unavailable", "原网页未连接或已归档，请恢复原网页；没有新建替代身份")
        }
        if NativeBusinessHost.isHeadless {
            guard let authority=environment.sourceAuthority,let browserAuthority=environment.browserAuthority,browserAuthority==self.browserAccountAuthority,let workspace=workspaces.owner(of:source.id),
                  (try? validateBrowserEnvironmentSource(source:authority,workspace:workspace)) != nil else {
                throw BrowserEnvironmentStore.Failure("identity_changed","原环境账号来源未确认，不能改用此账号下的另一个 Chromium 身份")
            }
        }
        return source
    }
    private func encodedEnvironment(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
    func handleBrowserEnvironmentCommand(_ request: [String: Any]) -> [String: Any] {
        do {
            let action = request["action"] as? String ?? ""
            let id = request["environment"] as? String ?? ""
            let actor = request["actor"] as? String ?? ""
            let now = Date().timeIntervalSince1970 * 1000
            if let error = browserEnvironments.loadError {
                throw BrowserEnvironmentStore.Failure("catalog_unavailable", error)
            }
            switch action {
            case "environment_list":
                let rows = try browserEnvironments.catalog.environments.map { environment -> [String: Any] in
                    let source = try? environmentSource(environment)
                    let headless=NativeBusinessHost.isHeadless
                    let pane = headless ? nil:source.flatMap { webPane(for: $0) }
                    let executor = headless ? source.flatMap { webBrowserEnvironments.executor(for:$0) }:nil
                    let identityMatches = executor.map { webBrowserEnvironments.matches(environment,$0) } ?? (pane.map { $0.profile == environment.profile && $0.engine.rawValue == environment.engine } ?? false)
                    let ready = executor != nil || (pane.map { !$0.chromiumDiscarded && !$0.contentProcessStopped && $0.chromiumView?.hasBrowser == true } ?? false)
                    let lease = browserEnvironments.leases[environment.id].flatMap { $0.expiresMS > now ? $0 : nil }
                    var row = try encodedEnvironment(environment) as! [String: Any]
                    // Tokens are only returned to the acquiring actor, never in discovery.
                    row["host"] = Host.current().localizedName ?? "This Mac"
                    row["host_id"] = MachineIdentity.relayName()
                    row["ready"] = ready && identityMatches
                    row["state"] = browserEnvironments.isPaused(environment.id) ? "paused" : source == nil ? "source_unavailable" : (pane != nil || executor != nil) && !identityMatches ? "identity_changed" : browserEnvironments.inFlight.contains(environment.id) ? "executing" : lease != nil ? "in_use" : ready && identityMatches ? "available" : "not_ready"
                    row["actor"] = lease?.actor as Any? ?? NSNull()
                    row["expires_ms"] = lease?.expiresMS as Any? ?? NSNull()
                    row["login_state"] = "unverified"
                    return row
                }
                return ["ok": true, "environments": rows, "bindings": browserEnvironments.catalog.bindings]
            case "environment_register":
                if NativeBusinessHost.isHeadless {
                    guard let id=request["session"] as? String,let source=session(withID:id),!source.archived,
                          case .web=source.kind,!source.usesRemoteBrowser,let executor=webBrowserEnvironments.executor(for:source) else {
                        throw BrowserEnvironmentStore.Failure("not_ready","请先打开要复用的原 Chromium 网页，再将它保存为浏览器环境")
                    }
                    let value=try browserEnvironments.register(name:request["name"] as? String ?? "",session:source.id,profile:executor.profile,engine:"electron",created:source.createdAt,sourceAuthority:executor.scope.source,browserAuthority:executor.account.browserAuthority)
                    return ["ok":true,"environment":try encodedEnvironment(value)]
                }
                guard let sessionID = request["session"] as? String,
                      let source = sessions.first(where: { $0.id == sessionID && !$0.archived }),
                      case .web = source.kind, !source.usesRemoteBrowser,
                      let pane = webPane(for: source), !pane.chromiumDiscarded,
                      !pane.contentProcessStopped, pane.chromiumView?.hasBrowser == true else {
                    throw BrowserEnvironmentStore.Failure("not_ready", "请先打开要复用的原网页，再将它保存为浏览器环境")
                }
                let value = try browserEnvironments.register(name: request["name"] as? String ?? "",
                    session: source.id, profile: pane.profile, engine: pane.engine.rawValue, created: source.createdAt)
                installBrowserEnvironmentMonitor()
                return ["ok": true, "environment": try encodedEnvironment(value)]
            case "environment_bind":
                try requireBrowserEnvironmentActor(actor)
                _ = try environmentSource(browserEnvironments.environment(id))
                try browserEnvironments.bind(actor: actor, environment: id, actorCreated:NativeBusinessHost.isHeadless ? session(withID:actor)?.createdAt:nil)
            case "environment_unbind":
                // Unbinding remains available after a task has been archived.
                if NativeBusinessHost.isHeadless,browserEnvironments.catalog.bindings[actor] != nil {
                    guard let current=session(withID:actor),browserEnvironments.catalog.bindingCreated?[actor]==current.createdAt else {
                        throw BrowserEnvironmentStore.Failure("identity_changed","原任务创建身份已改变，不能解除另一次创建留下的绑定")
                    }
                }
                try browserEnvironments.bind(actor: actor, environment: nil)
            case "environment_remove":
                try browserEnvironments.remove(id, now: now)
            case "environment_acquire":
                try requireBrowserEnvironmentActor(actor)
                let environment = try browserEnvironments.environment(id)
                let source = try environmentSource(environment)
                guard source.webProfile == environment.profile else {
                    throw BrowserEnvironmentStore.Failure("identity_changed", "原网页浏览身份已改变，请核对环境")
                }
                if NativeBusinessHost.isHeadless {
                    guard let executor=webBrowserEnvironments.executor(for:source),webBrowserEnvironments.matches(environment,executor) else {
                        throw BrowserEnvironmentStore.Failure("not_ready","原 Chromium 页面执行端尚未连接或浏览身份不同；请打开原网页，不会新建替代身份")
                    }
                    let lease=try browserEnvironments.acquire(id,actor:actor,seconds:request["seconds"] as? Int ?? 60,now:now,actorCreated:session(withID:actor)?.createdAt)
                    return ["ok":true,"lease":try encodedEnvironment(lease),"session_id":source.id,"tab_id":executor.tab,"login_state":"unverified"]
                }
                if webPane(for: source) == nil {
                    guard case let .web(url, _, _) = source.kind,
                          WebEngine.resolve(url: url, settings: settings).rawValue == environment.engine else {
                        throw BrowserEnvironmentStore.Failure("identity_changed", "网页内核设置已改变，未创建替代身份")
                    }
                }
                // Check binding/paused/busy before restoring or touching the source.
                let lease = try browserEnvironments.acquire(id, actor: actor,
                    seconds: request["seconds"] as? Int ?? 60, now: now)
                prepareWebPane(for: source)
                guard let pane = webPane(for: source) else {
                    try browserEnvironments.release(id, actor: actor, token: lease.token, now: now)
                    throw BrowserEnvironmentStore.Failure("not_ready", "原网页尚未准备好，请查看原网页后重试")
                }
                do { try validateBrowserEnvironmentIdentity(id, pane: pane) }
                catch {
                    try? browserEnvironments.release(id, actor: actor, token: lease.token, now: now)
                    throw error
                }
                installBrowserEnvironmentMonitor()
                return ["ok": true, "lease": try encodedEnvironment(lease), "session_id": source.id,
                        "tab_id": pane.automationTabID, "login_state": "unverified"]
            case "environment_release":
                try browserEnvironments.release(id, actor: actor, token: request["lease"] as? String ?? "", now: now)
            case "environment_pause":
                try browserEnvironments.setPaused(true, environment: id)
            default:
                throw BrowserEnvironmentStore.Failure("invalid_action", "不支持的浏览器环境操作")
            }
            return ["ok": true]
        } catch { return browserEnvironmentFailure(error) }
    }
    /// The monitor runs before AppKit dispatches input to the actual page. It does
    /// not watch global input, synthesize events or change keyboard focus.
    func installBrowserEnvironmentMonitor() {
        guard browserEnvironmentMonitor == nil else { return }
        browserEnvironmentMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                for environment in self.browserEnvironments.catalog.environments where !self.browserEnvironments.isPaused(environment.id) {
                    guard let source = self.sessions.first(where: { $0.id == environment.sessionID }),
                          let view = self.webPane(for: source)?.hostedView,
                          let window = view.window, event.window === window else { continue }
                    let interacts: Bool
                    if event.type == .keyDown {
                        let responder = window.firstResponder as? NSView
                        interacts = responder.map { $0 === view || $0.isDescendant(of: view) } ?? false
                    } else { interacts = view.bounds.contains(view.convert(event.locationInWindow, from: nil)) }
                    if interacts { try? self.browserEnvironments.setPaused(true, environment: environment.id) }
                }
            }
            return event
        }
    }
}
