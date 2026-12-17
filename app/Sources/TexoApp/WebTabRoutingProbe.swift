import TexoCore
import Foundation

/// Uses isolated records and real pane preparation; no user data or remote browser processes.
enum WebTabRoutingProbe {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("webtabrouting")
        defer { ProbeSupport.releaseProbeRoot(home) }
        var ok = true
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)")
            ok = value && ok
        }
        for remote in ["machine-a", "machine-b"] {
            func session(_ id: String, onHost: Bool? = nil) -> Session {
                var body: [String: Any] = ["id": id, "kind": "web", "url": "about:blank",
                    "title": id, "state": "idle", "liveness": "restorable"]
                body["on_host"] = onHost
                return try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
            }
            let ordinary = session("ordinary").tagged(origin: RemoteOrigin(name: remote, socket: "/tmp/unused-web-route.sock"))
            let pinned = session("pinned", onHost: true).tagged(origin: ordinary.origin!)
            let localPinned = session("owner", onHost: true)
            let model = WorkspaceModel()
            model.ingestForProbe([ordinary, pinned, localPinned])
            model.preparePanel(for: ordinary)
            check(model.webPane(for: ordinary) != nil, "\(remote): received ordinary tab prepares a local browser")
            check(!model.isRemoteOffline(ordinary), "\(remote): ordinary tab opens while its record owner is offline")
            check(model.remoteLabel(forSession: ordinary) == nil, "\(remote): ordinary tab has no remote-browser machine badge")
            check(!model.isRemoteOffline(pinned), "\(remote): legacy on_host tab also opens locally without offline gate")
            model.prepareWebPane(for: pinned)
            check(model.webPane(for: pinned) != nil, "\(remote): legacy on_host tab prepares a local browser")
            model.preparePanel(for: localPinned)
            check(model.webPane(for: localPinned) != nil, "\(remote): local tab renders locally")
            for item in [ordinary, pinned, localPinned] { model.removeForProbe(item.id) }
        }
        return ok
    }
}
