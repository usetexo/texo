import TexoCore
import Foundation

enum RemoteEventScopeProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("remotescope")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        var ok = true
        func check(_ passed: Bool, _ title: String) {
            print("\(passed ? "✓" : "✗") \(title)")
            ok = passed && ok
        }
        func remote(_ name: String, host: String) -> Remote {
            Remote(name: name, host: host, auto: false, state: .failed(message: "Connection refused"),
                   socket: root.appendingPathComponent("\(name).sock").path)
        }
        func receive(_ event: BrokerEvent, from origin: RemoteOrigin? = nil) {
            model.enqueueForProbe(event, from: origin)
            model.flushEventsForProbe()
        }
        let source = RemoteOrigin(name: "other-mac", socket: root.appendingPathComponent("other.sock").path)
        let local = remote("builder", host: "build.host")
        receive(.remoteChanged(local))
        check(model.remotes == [local], "本机广播仍能更新本机远端列表")
        receive(.remoteChanged(remote("macbook-pro", host: "demo@MacBook-Pro.local")), from: source)
        check(model.remotes == [local], "另一台 Mac 的失败设备不会成为本机删不掉的条目")
        receive(.remoteChanged(remote("builder", host: "other.invalid")), from: source)
        check(model.remotes.first { $0.name == "builder" } == local, "远端同名设备不能覆盖本机地址和状态")
        receive(.remoteRemoved("builder"), from: source)
        check(model.remotes.contains(local), "远端删除同名设备不能移除本机设备")

        let session = ProbeSupport.fakeSession(id: "session", socket: root.appendingPathComponent("session.sock").path,
                                              pid: 0, state: "exited", code: 0)!
        receive(.sessionAdded(session), from: source)
        check(model.sessions.contains { $0.id == "other-mac/session" }, "远端会话新增仍按来源加前缀")
        let updated = ProbeSupport.fakeSession(id: "session", socket: root.appendingPathComponent("session.sock").path,
                                              pid: 0, title: "updated", state: "exited", code: 0)!
        receive(.sessionChanged(updated), from: source)
        check(model.sessions.first { $0.id == "other-mac/session" }?.title == "updated", "远端会话更新仍正常接收")
        receive(.sessionRemoved(session.id), from: source)
        check(!model.sessions.contains { $0.id == "other-mac/session" }, "远端会话移除仍正常接收")
        receive(.remoteRemoved("builder"))
        check(model.remotes.isEmpty, "本机移除广播仍能清掉设备")
        model.stop()
        return ok
    }
}
