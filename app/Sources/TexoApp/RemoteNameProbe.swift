import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=remotename app/.build/debug/Context
/// ```
///
///
///
enum RemoteNameProbe {
    private static let short = "builder"
    private static let machineName = "build-node-box"
    private static let chosen = "uwa2"
    private static let machineID = "00000000-0001-4cf0-85eb-26aa0bb7ecdd"
    private static let socket = "/tmp/texo-probe-not-real.sock"

    @MainActor
    static func run() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let vault = WebCredentialVault.shared
        // The host reports build-node-box and uses the short name builder until the user assigns a label.
        vault.putRemote(
            SyncedRemote(
                name: short, host: "probe.invalid", texoHome: nil, auto: true,
                machineName: machineName
            )
        )
        let relay = MachineIdentity.relayName(id: machineID)
        vault.putRemote(
            SyncedRemote(
                name: relay, host: "relay:\(relay)", texoHome: nil, auto: true,
                desktop: true, displayName: chosen
            )
        )

        let model = WorkspaceModel()
        let shortRemote = Remote(name: short, host: "probe.invalid", auto: true, state: .down, socket: socket)
        let relayRemote = Remote(name: relay, host: "relay:\(relay)", auto: true, state: .down, socket: socket)
        model.enqueueForProbe(.remoteChanged(shortRemote), from: nil)
        model.enqueueForProbe(.remoteChanged(relayRemote), from: nil)
        model.flushEventsForProbe()
        model.refreshRemoteLabels()

        check(
            model.remoteLabel(short) == machineName,
            "没人起名字时，摆那台机器自称的电脑名（不是机器 id 那种短名）",
            model.remoteLabel(short)
        )
        check(
            model.remoteLabel(forMachine: machineID) == chosen,
            "别的机器栏／同步过来的待办按机器 id 查得到名字",
            "\(machineID) → \(model.remoteLabel(forMachine: machineID) ?? "nil")"
        )

        guard let raw = ProbeSupport.fakeSession(
            id: "r1", socket: socket, pid: 1, title: "远端会话", state: "idle"
        ), let local = ProbeSupport.fakeSession(
            id: "l1", socket: socket, pid: 2, title: "本机会话", state: "idle"
        ) else {
            check(false, "造得出假会话", "fakeSession 解码失败")
            return ledger.ok
        }
        let remote = raw.tagged(origin: RemoteOrigin(name: short, socket: socket))
        model.ingestForProbe([remote, local])
        let window = model.activeWindow
        let remoteRow = Tree.Row(node: .session(remote), depth: 1)
        let localRow = Tree.Row(node: .session(local), depth: 1)

        check(
            model.rowSnapshot(localRow, in: window).machineLabel == nil,
            "本机的会话不挂机器标签（本机是绝大多数，挂着就是噪音）",
            "\(model.rowSnapshot(localRow, in: window).machineLabel ?? "nil")"
        )

        // This fixture has no remote broker connection. Keep the established
        // offline suffix while verifying display-name replacement and reversion.
        let before = model.rowSnapshot(remoteRow, in: window)
        let directoryFolder = SidebarLayout.Folder(id: "directory-names", name: "目录",
            remoteCwds: [short: "/srv/work", "@" + relay: "/Users/peer/work", "@mac-07a8c8133595": "/Users/gone/work"])
        let directoryRow = Tree.Row(node: .folder(directoryFolder, children: []), depth: 0)
        let beforeDirectory = model.rowSnapshot(directoryRow, in: window)
        check(beforeDirectory.folder?.directories.subtitle.contains(machineName + ":work") == true
            && beforeDirectory.folder?.directories.subtitle.contains(chosen + ":work") == true
            && beforeDirectory.folder?.directories.subtitle.contains("mac-07a8c8133595") == false
            && beforeDirectory.folder?.directories.subtitle.contains("gone") == false,
            "目录副标题只显示在列表中的机器名称，不显示已移除机器")
        check(beforeDirectory.folder?.directories.tooltip.contains(chosen + "  /Users/peer/work") == true
            && beforeDirectory.folder?.directories.tooltip.contains("mac-07a8c8133595") == false
            && beforeDirectory.folder?.directories.tooltip.contains("/Users/gone/work") == false,
            "目录悬浮提示按稳定机器身份找到名称并隐藏已移除机器")
        check(
            before.machineLabel == machineName + " · 离线",
            "侧栏那一行先说那台机器自称的电脑名",
            before.machineLabel ?? "nil"
        )
        check(
            SessionPlace.machine(of: remote, labels: model.remoteLabels) == machineName,
            "顶栏那枚「在哪台机器上」同理",
            SessionPlace.machine(of: remote, labels: model.remoteLabels)
        )
        check(
            SessionPlace.machine(of: local, labels: model.remoteLabels) == "本机",
            "本机的顶栏那枚写着「本机」，不是留白",
            SessionPlace.machine(of: local, labels: model.remoteLabels)
        )
        model.setRemoteDisplayName(chosen, for: short)

        check(
            model.remoteLabel(short) == chosen,
            "改完名，名字表当场就是新的",
            model.remoteLabel(short)
        )
        let after = model.rowSnapshot(remoteRow, in: window)
        let afterDirectory = model.rowSnapshot(directoryRow, in: window)
        check(afterDirectory.folder?.directories.subtitle.contains(chosen + ":work") == true
            && afterDirectory != beforeDirectory,
            "机器改名同时改变目录展示快照，触发侧栏文字刷新")
        check(
            after.machineLabel == chosen + " · 离线",
            "侧栏那一行跟着换成新名字",
            after.machineLabel ?? "nil"
        )
        check(after.session?.runtimeMetadata?.machineLabel == chosen + " · 离线",
            "侧栏可见副标题优先显示用户起的名字",
            after.session?.runtimeMetadata?.machineLabel ?? "nil")
        check(
            before != after,
            "改名让那一行的快照真的变了（否则判等跳过，屏幕不动）",
            "快照前后相同"
        )
        check(
            SessionPlace.machine(of: remote, labels: model.remoteLabels) == chosen,
            "顶栏那枚 chip 跟着换",
            SessionPlace.machine(of: remote, labels: model.remoteLabels)
        )
        check(
            model.remoteLabel(forSession: remote) == chosen + " · 离线",
            "待办箱那一行后缀跟着换（同一份名字表）",
            model.remoteLabel(forSession: remote) ?? "nil"
        )
        model.setRemoteDisplayName(nil, for: short)
        check(
            model.remoteLabel(short) == machineName,
            "撤掉名字退回电脑名",
            model.remoteLabel(short)
        )
        check(
            model.rowSnapshot(remoteRow, in: window).machineLabel == machineName + " · 离线",
            "侧栏那一行跟着退回去",
            model.rowSnapshot(remoteRow, in: window).machineLabel ?? "nil"
        )
        check(
            model.remoteLabel(forMachine: machineID) == chosen,
            "撤的是这一台的名字，别的机器那一份还在",
            model.remoteLabel(forMachine: machineID) ?? "nil"
        )
        model.enqueueForProbe(.remoteRemoved(relay), from: nil)
        model.flushEventsForProbe()
        let afterRemovedDirectory = model.rowSnapshot(directoryRow, in: window)
        check(
            afterRemovedDirectory.folder?.directories.subtitle == machineName + ":work"
                && afterRemovedDirectory.folder?.directories.tooltip == machineName + "  /srv/work"
                && afterRemovedDirectory != afterDirectory,
            "移除远端机器后，分组目录不再显示该机器且刷新快照",
            afterRemovedDirectory.folder?.directories.subtitle ?? "nil"
        )

        return ledger.ok
    }

    private struct Ledger {
        var ok = true

        mutating func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
    }
}
