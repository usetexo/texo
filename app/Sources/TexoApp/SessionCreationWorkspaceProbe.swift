import AppKit
import TexoCore
import Foundation
import SwiftUI

enum SessionCreationWorkspaceProbe {
    @MainActor
    static func run() -> Bool {
        if ProcessInfo.processInfo.environment["TEXO_PROBE_CREATION_PHASE"] == "connected" {
            let root = ProbeSupport.probeRoot("creationworkspace-transport")
            guard Paths.root() == root.path,
                  FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path) else {
                print("✗ connected phase requires the isolated broker fixture")
                return false
            }
            return connectedPhase(root: root)
        }
        let root = ProbeSupport.claimProbeRoot("creationworkspace")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [
            Workspace(id: "source", name: "创建处"),
            Workspace(id: "other", name: "另一工作区", remoteCwds: ["remote": "/home/remote"]),
        ])
        model.switchTo(workspace: "source")
        model.layout.addFolder(name: "无目录分组", id: "folder")
        model.filter.tags = ["创建时标签"]
        var ok = true
        func check(_ passed: Bool, _ title: String) {
            print("\(passed ? "✓" : "✗") \(title)")
            ok = passed && ok
        }
        func agent(_ id: String, cwd: String = "/home/remote") -> Session {
            ProbeSupport.fakeSession(
                id: id, socket: root.appendingPathComponent("absent.sock").path, pid: 0,
                kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: cwd),
                state: "exited", code: 0
            )!.tagged(origin: RemoteOrigin(name: "remote", socket: root.appendingPathComponent("broker.sock").path))
        }

        check(model.workspaces.current.resolvedCwd(of: "folder", on: "remote") == nil,
              "原工作区和分组均未设置远端工作目录")
        let destination = model.creationDestination(in: "folder")
        let created = agent("early-broadcast")
        model.switchTo(workspace: "other")
        model.filter.tags = ["另一工作区标签"]
        model.ingestForProbe([created])
        check(model.workspaces.owner(of: created.id) == "source", "无提示广播进入固定收件工作区，不跟随等待期间的活动工作区")
        model.placeCreatedSession(created, at: destination)
        check(model.workspaces.owner(of: created.id) == "source", "创建响应纠正提前认领，仍归创建时的工作区")
        check(model.workspaces["source"]?.layout.placement[created.id] == "folder", "无工作目录也保留原分组")
        check(model.workspaces["source"]?.layout.tags(of: created.id) == ["创建时标签"], "使用发起创建时的标签")
        check(model.workspaces["other"]?.layout.placement[created.id] == nil
              && model.workspaces["other"]?.members.contains(created.id) == false,
              "其他工作区没有残留归属或分组位置")
        check(model.workspaces.currentID == "other" && model.selection == nil
              && model.filter.tags == ["另一工作区标签"], "迟到响应不切换当前工作区或改动当前选择与筛选")
        model.updateForProbe(created)
        check(model.workspaces.owner(of: created.id) == "source", "后续普通广播不再抢走归属")

        model.switchTo(workspace: "source")
        let atRoot = model.creationDestination(in: nil)
        model.switchTo(workspace: "other")
        let inOther = model.creationDestination(in: nil)
        let first = agent("response-first")
        let second = agent("concurrent")
        model.placeCreatedSession(second, at: inOther)
        model.ingestForProbe([second])
        model.placeCreatedSession(first, at: atRoot)
        model.ingestForProbe([first])
        check(model.workspaces.owner(of: first.id) == "source"
              && model.workspaces["source"]?.layout.placement[first.id] == nil,
              "先响应后广播：根级远端 agent 不按家目录匹配到另一个工作区")
        check(model.workspaces.owner(of: second.id) == "other", "并发创建各自保留原工作区")

        model.workspaces.updateLayout(of: "source") { $0.removeFolder("folder") }
        let removedFolder = agent("deleted-folder")
        model.placeCreatedSession(removedFolder, at: destination)
        model.ingestForProbe([removedFolder])
        check(model.workspaces.owner(of: removedFolder.id) == "source"
              && model.workspaces["source"]?.layout.placement[removedFolder.id] == nil,
              "等待期间删除原分组，会话留在原工作区根级")
        check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites }), "异步布局保存完成")
        let persisted = WorkspacesStore.loadMigrating()
        check(persisted.owner(of: created.id) == "source" && persisted.owner(of: second.id) == "other",
              "正确归属已经落盘，重载后保持")

        model.workspaces.remove("source")
        let deletedWorkspace = agent("deleted-workspace")
        model.placeCreatedSession(deletedWorkspace, at: atRoot)
        check(model.banner != nil && model.workspaces.owner(of: deletedWorkspace.id) == nil,
              "原工作区删除时提示用户，不凭目录指定新的归属")
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ creation writes pending"); return false }
        model.stop()
        let transport = transportCheck()
        let shared = sharedRemoteCheck(vaultRoot: root)
        return liveSessionDeletionCheck(vaultRoot: root) && shared && transport && ok
    }

    /// A real incident erased five live local tabs in a single peer publication. A
    /// subsequent status broadcast adopted them into whichever workspace was selected.
    @MainActor
    private static func liveSessionDeletionCheck(vaultRoot: URL) -> Bool {
        let root = ProbeSupport.claimProbeRoot("creationworkspace-live")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [
            .init(id: "live-source", name: "原工作区"), .init(id: "live-other", name: "当前工作区"),
        ])
        model.layout.addFolder(name: "原分组", id: "live-folder")
        let destination = model.creationDestination(in: "live-folder")
        let sessions = (1...5).map {
            ProbeSupport.fakeSession(id: "live-new-\($0)",
                socket: root.appendingPathComponent("absent.sock").path, pid: 0,
                kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/tmp"), state: "idle", code: 0)!
        }
        model.ingestForProbe(sessions)
        for session in sessions { model.placeCreatedSession(session, at: destination) }
        model.ignoreSyncedWorkspaceLayoutForProbe = false
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局初始同步未完成"); return false }
        let vault = WebCredentialVault.shared
        let peer = WebCredentialVault(url: root.appendingPathComponent("deleting-peer.json"),
            keySource: FileVaultKey(root: vaultRoot.path), clock: { Date().timeIntervalSince1970 + 3600 })
        guard let container = vault.exportContainer() else { return false }
        _ = peer.merge(remoteContainer: container)
        guard let baseline = peer.syncedWorkspaces() else { return false }
        let canonical = Set(sessions.map { MachineIdentity.relayName() + "/" + $0.id })
        // Deliberately force the old client's erroneous tombstones, not the fixed
        // snapshot publication. This also exercises recovery for already affected users.
        peer.publishWorkspaces(baseline, previous: baseline, writer: "old-peer", excludingSessions: canonical)
        guard let deleted = peer.exportContainer() else { return false }
        _ = vault.merge(remoteContainer: deleted)
        model.switchTo(workspace: "live-other")
        model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
        var ok = true
        func check(_ passed: Bool, _ title: String) { print("\(passed ? "✓" : "✗") \(title)"); ok = passed && ok }
        check(sessions.allSatisfy { model.workspaces.owner(of: $0.id) == "live-source" },
              "另一台误删五个新 tab 时，来源 broker 仍有会话，保留原工作区")
        check(sessions.allSatisfy { model.workspaces["live-source"]?.layout.placement[$0.id] == "live-folder" },
              "错误墓碑不清掉五个新 tab 的原分组")
        if let repaired = vault.syncedWorkspaces() {
            let identity = WorkspaceSyncIdentity(machine: MachineIdentity.relayName())
            let shared = repaired.applying(to: Workspaces(), identity: identity)
            check(sessions.allSatisfy { shared.owner(of: $0.id) == "live-source"
                && shared["live-source"]?.layout.placement[$0.id] == "live-folder" },
                  "来源机器将恢复的位置重新同步，错误墓碑不会反复清空布局")
        } else { check(false, "恢复后的共享布局存在") }
        for session in sessions { model.updateForProbe(session) }
        _ = vault.merge(remoteContainer: deleted)
        model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
        check(model.workspaces.currentID == "live-other"
            && sessions.allSatisfy { model.workspaces.owner(of: $0.id) == "live-source" },
              "重放旧删除和状态广播后不重新认领到当前工作区，也不抢焦点")
        model.removeForProbe(sessions[0].id)
        model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
        check(model.workspaces.owner(of: sessions[0].id) == nil,
              "来源 broker 真正删除后不被恢复逻辑复活")
        return ok
    }

    /// Two encrypted vaults see the same Core broadcast before either receives peer layout.
    /// Exercise the actual model publication path, including an unchanged workspace value
    /// between the source broadcast and create response.
    @MainActor
    private static func sharedRemoteCheck(vaultRoot: URL) -> Bool {
        let root = ProbeSupport.claimProbeRoot("creationworkspace-shared")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.settings.telemetryEnabled = false
        var initial = Workspaces(list: [.init(id: "sync-proton", name: "proton"), .init(id: "sync-demo", name: "demo")])
        initial.updateLayout(of: "sync-proton") {
            $0.addFolder(name: "来源分组", id: "sync-folder")
            // Legacy placement can already equal the eventual create response exactly.
            $0.placement["sync-core/native-race"] = "sync-folder"
            $0.order["sync-core/native-race"] = 0
        }
        let vault = WebCredentialVault.shared
        vault.putRemote(.init(name: "sync-core", host: "relay:core-probe", texoHome: nil,
            auto: false, relayName: "core-probe", desktop: false))
        // Direct fixture writes bypass the sync coordinator's remote-change callback.
        model.refreshRemoteLabels()
        model.workspaces = initial
        model.switchTo(workspace: "sync-proton")
        model.ignoreSyncedWorkspaceLayoutForProbe = false
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局初始同步未完成"); return false }
        let peer = WebCredentialVault(url: root.appendingPathComponent("peer-vault.json"),
            keySource: FileVaultKey(root: vaultRoot.path), clock: { Date().timeIntervalSince1970 + 3600 })
        guard let container = vault.exportContainer() else { print("✗ 无法导出隔离布局"); return false }
        _ = peer.merge(remoteContainer: container)
        let identity = WorkspaceSyncIdentity(machine: "mac-peer", remoteMachines: ["sync-core": "core-probe"])
        guard let projection = peer.syncedWorkspaces() else { print("✗ 隔离接收端没有初始布局"); return false }
        var receiving = projection.applying(to: initial, identity: identity)
        let before = WorkspaceSyncProjection(receiving, identity: identity)
        let destination = model.creationDestination(in: "sync-folder")
        let session = ProbeSupport.fakeSession(id: "native-race", socket: root.appendingPathComponent("absent.sock").path,
            pid: 0, kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/home/core"), state: "exited", code: 0)!
            .tagged(origin: .init(name: "sync-core", socket: root.appendingPathComponent("core.sock").path))
        model.ingestForProbe([session])
        model.placeCreatedSession(session, at: destination)
        receiving.adopt(session.id, into: "sync-demo")
        peer.publishWorkspaces(WorkspaceSyncProjection(receiving, identity: identity), previous: before,
            writer: identity.machine, automaticallyAdopting: ["core-probe/native-race"])
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 明确创建归属尚未保存"); return false }
        guard let late = peer.exportContainer(), let created = vault.exportContainer() else {
            print("✗ 无法交换隔离布局"); return false
        }
        _ = vault.merge(remoteContainer: late)
        _ = peer.merge(remoteContainer: created)
        model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
        var ok = true
        func check(_ passed: Bool, _ title: String) { print("\(passed ? "✓" : "✗") \(title)"); ok = passed && ok }
        check(model.workspaces.owner(of: session.id) == "sync-proton", "真实模型收到另一台 Mac 迟到认领后仍归 proton")
        check(model.workspaces["sync-proton"]?.layout.placement[session.id] == "sync-folder", "跨机器同步保留新建分组")
        check(peer.syncedWorkspaces()?.applying(to: receiving, identity: identity).owner(of: session.id) == "sync-proton",
              "接收端的 demo 自动归属也收敛回创建端 proton")
        check(model.workspaces.currentID == "sync-proton", "合并远端自动认领不切换当前工作区")
        model.move(session: session.id, toWorkspace: "sync-demo")
        _ = vault.merge(remoteContainer: late)
        model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
        check(model.workspaces.owner(of: session.id) == "sync-demo", "之后明确手动移动仍生效，旧自动认领不覆盖")
        check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites })
              && WorkspacesStore.loadMigrating().owner(of: session.id) == "sync-demo", "合并与手动移动的最终归属已落盘")

        // Reverse the roles: this model is the receiving Mac, whose broadcast arrives
        // later than creation on a peer with a clock one hour behind.
        let creator = WebCredentialVault(url: root.appendingPathComponent("creator-vault.json"),
            keySource: FileVaultKey(root: vaultRoot.path), clock: { Date().timeIntervalSince1970 - 3600 })
        if let snapshot = vault.exportContainer() { _ = creator.merge(remoteContainer: snapshot) }
        if let snapshot = creator.syncedWorkspaces() {
            var source = snapshot.applying(to: initial, identity: identity)
            let baseline = WorkspaceSyncProjection(source, identity: identity)
            source.adopt("sync-core/receive-race", into: "sync-proton")
            do {
                try creator.recordWorkspaceEdit(from: baseline, to: WorkspaceSyncProjection(source, identity: identity),
                    writer: identity.machine, placing: ["core-probe/receive-race"])
            } catch { check(false, "创建端的明确 OP 已落盘") }
            let inbox = model.workspaces.list[0].id
            let active = model.workspaces.list.first { $0.id != inbox }!.id
            model.switchTo(workspace: active)
            let received = ProbeSupport.fakeSession(id: "receive-race", socket: root.appendingPathComponent("absent.sock").path,
                pid: 0, kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/home/core"), state: "exited", code: 0)!
                .tagged(origin: .init(name: "sync-core", socket: root.appendingPathComponent("core.sock").path))
            model.ingestForProbe([received])
            check(model.workspaces.owner(of: received.id) == inbox, "接收端无提示广播进入固定收件工作区，不跟随活动窗口")
            if let snapshot = creator.exportContainer() { _ = vault.merge(remoteContainer: snapshot) }
            model.adoptSyncedWorkspaces()
        guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ 布局合并保存未完成"); return false }
            check(model.workspaces.owner(of: received.id) == "sync-proton", "接收端较晚的真实自动认领不能覆盖另一台的创建落点")
        } else { check(false, "另一台创建端已收到初始布局") }
        model.stop()
        return ok
    }

    @MainActor
    private static func transportCheck() -> Bool {
        // Each phase owns a separate persistence destination. Multiple models
        // left alive by these scenarios must not act as writers for one fixture.
        let root = ProbeSupport.claimProbeRoot("creationworkspace-transport")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let script = root.appendingPathComponent("broker-fixture.py")
        let python = #"""
        import json, os, pathlib, socket, sys, threading, time
        root = pathlib.Path(sys.argv[1])
        os.chmod(root, 0o700)
        (root / 'run').mkdir(mode=0o700, exist_ok=True)
        os.chmod(root / 'run', 0o700)
        subscribers = []
        local_count = 0
        def send(c, value):
            c.sendall((json.dumps(value) + '\n').encode())
        def serve(c, remote):
            global local_count
            try:
                for line in c.makefile('rb'):
                    q = json.loads(line); req = q['req']; seq = q.get('seq', 0)
                    reply = dict(seq=seq, res='ok')
                    if req == 'hello': reply.update(res='hello', build='unknown', pid=os.getpid(), features=['creation_intent', 'session_cleanup', 'isolation_standby'])
                    elif req == 'session_cleanup':
                        control = q['control']
                        result = {}
                        if control['op'] == 'warm_isolated':
                            with (root/'idle-warm').open('a') as log: log.write(control['source']+'\n')
                        if control['op'] == 'prepare_isolated':
                            mode = (root/'feedback-mode').read_text()
                            (root/(mode+'-preparing')).touch()
                            while not (root/(mode+'-prepared')).exists(): time.sleep(.01)
                            result = dict(path='/fixture/copy', managed=dict(path='/fixture/copy', kind='isolated_workspace'))
                        reply.update(res='session_cleanup', result=result)
                    elif req == 'creation_scope': reply.update(res='creation_scope', scope='probe-remote' if remote else 'probe-local')
                    elif req == 'list_sessions':
                        rows = []
                        if remote and q.get('include_archived', True):
                            rows = [dict(id=name, title=name, kind='agent_stream', command=['texo-agent', '--stdio'],
                                cwd='/home/fixture', state='exited', code=0, liveness='restorable',
                                created_at=1, archived=name.endswith('restore'))
                                for name in ['offline-archive', 'offline-dropped', 'offline-restore']]
                        reply.update(res='sessions', sessions=rows)
                    elif req == 'list_remotes':
                        reply.update(res='remotes', remotes=[dict(name='fixture', host='fixture',
                            state='up', home='/home/fixture', socket=str(root/'remote.sock'))])
                    elif req == 'subscribe':
                        subscribers.append((c, remote))
                    elif req == 'close_session':
                        name = q['session']
                        with (root/(name+'-close-calls')).open('a') as log: log.write('close\n')
                        while not (root/(name+'-close-respond')).exists(): time.sleep(.01)
                        if (root/(name+'-close-fail')).exists():
                            reply.update(res='error', message='fixture delete failed')
                    elif req == 'set_session_archived':
                        action = 'archive' if q['archived'] else 'restore'
                        if q['session'] == 'offline-dropped' and not (root/'offline-drop-once').exists():
                            (root/'offline-drop-once').touch()
                            c.shutdown(socket.SHUT_RDWR)
                            c.close()
                            return
                        if q['session'].startswith('offline-'):
                            with (root/'offline-replay-calls').open('a') as log:
                                log.write(q['session']+':'+action+'\n')
                            if q['session'] == 'offline-archive' and action == 'archive':
                                (root/'offline-replay-request').touch()
                                while not (root/'offline-replay-respond').exists(): time.sleep(.01)
                            send(c, reply)
                            continue
                        with (root/(action+'-calls')).open('a') as log: log.write(action+'\n')
                        while not (root/(action+'-respond')).exists(): time.sleep(.01)
                        if (root/(action+'-fail')).exists():
                            reply.update(res='error', message='fixture '+action+' failed')
                    elif req == 'rename_session':
                        with (root/'rename-calls').open('a') as log: log.write((q.get('title') or '')+'\n')
                        while not (root/'rename-respond').exists(): time.sleep(.01)
                        if (root/'rename-fail').exists():
                            reply.update(res='error', message='fixture rename failed')
                    elif req == 'clear_touched_files':
                        with (root/'clear-touched-calls').open('a') as log: log.write('clear\n')
                        while not (root/'clear-touched-respond').exists(): time.sleep(.01)
                        if (root/'clear-touched-fail').exists():
                            reply.update(res='error', message='fixture clear touched failed')
                    elif req in ('create_session', 'create_session_once'):
                        if req == 'create_session_once' and not isinstance(q.get('creation', {}).get('requestId'), str):
                            send(c, dict(seq=seq, res='error', message='missing field requestId'))
                            continue
                        if not remote:
                            local_count += 1
                            name = 'ui-' + str(local_count)
                            (root/(name + '.json')).write_text(json.dumps(q))
                            session = dict(q, id=name, title='fixture', state='exited', code=0,
                                liveness='hosted', socket=str(root/'absent.sock'), pid=0, created_at=local_count)
                            session.pop('req', None); session.pop('seq', None)
                            for sub, is_remote in subscribers:
                                if not is_remote: send(sub, dict(event='session_added', session=session))
                            send(c, dict(seq=seq, res='session', session=session))
                            continue
                        if (root/'feedback-mode').exists():
                            mode = (root/'feedback-mode').read_text()
                            if mode.startswith('isolation-'):
                                (root/(mode+'-cwd')).write_text(q['cwd'])
                            (root/(mode+'-request')).touch()
                            if mode.startswith('order-'):
                                def complete(c=c, q=q, seq=seq, mode=mode):
                                    while not (root/(mode+'-respond')).exists(): time.sleep(.01)
                                    send(c, dict(seq=seq, res='session', session=dict(id=mode,
                                        kind='agent_stream', command=q['command'], cwd=q['cwd'], creation=q.get('creation'),
                                        title='顺序测试', state='exited', code=0, liveness='hosted',
                                        socket=str(root/'absent.sock'), pid=0, created_at=2)))
                                threading.Thread(target=complete, daemon=True).start()
                                continue
                            while not (root/(mode+'-respond')).exists(): time.sleep(.01)
                            if mode == 'create-failure':
                                reply.update(res='error', message='fixture create failed')
                            else:
                                reply.update(res='session', session=dict(id=mode, kind='agent_stream',
                                    command=q['command'], cwd=q['cwd'], creation=q.get('creation'), title='反馈测试', state='exited',
                                    code=0, liveness='hosted', socket=str(root/'absent.sock'), pid=0, created_at=2))
                            send(c, reply)
                            continue
                        (root/'request.tmp').write_text(json.dumps(q))
                        os.replace(root/'request.tmp', root/'request.json')
                        while not (root/'broadcast').exists(): time.sleep(.01)
                        session = dict(id='transport', kind='agent_stream', command=q['command'],
                            cwd=q['cwd'], creation=q.get('creation'), env=q.get('env', []), title='fixture', state='exited', code=0, liveness='hosted',
                            socket=str(root/'host.sock'), pid=0, created_at=1)
                        for sub, is_remote in subscribers:
                            if is_remote: send(sub, dict(event='session_added', session=session))
                        while not (root/'respond').exists(): time.sleep(.01)
                        reply.update(res='session', session=session)
                    send(c, reply)
            except (OSError, ValueError): pass
        def listen(path, remote):
            server = socket.socket(socket.AF_UNIX); server.bind(str(path)); server.listen()
            def accept():
                while True:
                    c, _ = server.accept()
                    threading.Thread(target=serve, args=(c, remote), daemon=True).start()
            threading.Thread(target=accept, daemon=True).start()
        listen(root/'run/broker.sock', False)
        listen(root/'remote.sock', True)
        (root/'ready').touch()
        sys.stdin.read()
        """#
        do { try python.write(to: script, atomically: true, encoding: .utf8) }
        catch { print("✗ 无法写入 broker fixture：\(error)"); return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path]
        let input = Pipe()
        process.standardInput = input
        do { try process.run() }
        catch { print("✗ 无法启动 broker fixture：\(error)"); return false }
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        guard ProbeSupport.waitFor(timeout: 5, { FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path) }) else {
            print("✗ broker fixture 未就绪"); return false
        }
        // Keep the broker alive across a real client exit. A connected model
        // may be retained by AppKit after its window closes.
        let client = Process()
        guard let executable = Bundle.main.executableURL else { return false }
        client.executableURL = executable
        client.arguments = Array(CommandLine.arguments.dropFirst())
        var environment = ProcessInfo.processInfo.environment
        environment["TEXO_HOME"] = root.path
        environment["TEXO_PROBE_CREATION_PHASE"] = "connected"
        client.environment = environment
        do { try client.run() }
        catch { print("✗ launching connected phase: \(error)"); return false }
        client.waitUntilExit()
        guard client.terminationReason == .exit, client.terminationStatus == 0,
              (try? WorkspaceCommandLease(root: root.path)) != nil else {
            print("✗ connected phase failed or its workspace is still locked")
            return false
        }
        return offlineReplayCheck(root: root)
    }

    @MainActor
    private static func connectedPhase(root: URL) -> Bool {
        let model = WorkspaceModel()
        guard model.layoutReliabilityOwnsReplica else { print("✗ connected writer unavailable"); return false }
        defer { model.stop() }
        let passed: Bool
        let preReplayOK: Bool
        do {
            model.settings.telemetryEnabled = false
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            model.workspaces = Workspaces(list: [Workspace(id: "request-source", name: "创建处"),
                                                Workspace(id: "request-other", name: "等待处")])
            model.switchTo(workspace: "request-source")
            var connected = false
            Task { await model.start(); connected = true }
            guard ProbeSupport.waitFor(timeout: 10, { connected }) else { print("✗ fixture 连接失败"); return false }
            var done = false
            Task { await model.newSession(in: nil, program: .ctxAgent, on: "fixture"); done = true }
            let request = root.appendingPathComponent("request.json")
            guard ProbeSupport.waitFor(timeout: 10, { FileManager.default.fileExists(atPath: request.path) }),
                  let data = try? Data(contentsOf: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["cwd"] as? String == "/home/fixture"
            else { print("✗ 未指定目录时未使用远端家目录"); return false }
            print("✓ 真新建远端 agent 未指定目录时使用远端家目录")
            guard json["req"] as? String == "create_session_once",
                  let creation = json["creation"] as? [String: Any],
                  creation["resource"] as? String == "probe-remote",
                  let requestID = creation["requestId"] as? String,
                  UUID(uuidString: requestID) != nil, creation["requestID"] == nil else {
                print("✗ 创建请求未绑定来源资源身份");return false
            }
            print("✓ 真实 socket 创建在发送前绑定资源身份与原请求 ID")
            guard let env = json["env"] as? [[String]],
                  let hint = env.first(where: { $0.count == 2 && $0[0] == "TEXO_CREATION_PLACEMENT" }),
                  let hintData = hint[1].data(using: .utf8),
                  let placement = try? JSONDecoder().decode(SessionCreationPlacement.self, from: hintData),
                  placement.workspace == "request-source", placement.folder == nil else {
                print("✗ 创建请求没有携带发起时的工作区落点"); return false
            }
            print("✓ 真实 socket 创建请求携带发起时工作区，broker 广播保留落点")
            let pendingCreation = model.sessionOperationFeedback.workspaces["request-source"] ?? []
            guard pendingCreation.count == 1, pendingCreation[0].sessionID == nil,
                  model.sessions.isEmpty else {
                print("✗ 创建响应和广播前静默记录请求，不伪造真实会话"); return false
            }
            print("✓ 创建响应和广播前静默记录请求，不伪造真实会话")
            let localTab = model.selection
            model.switchTo(workspace: "request-other")
            model.switchTo(workspace: "request-source")
            guard localTab != nil, model.selection == localTab else {
                print("✗ 切回工作区丢失待创建 tab"); return false
            }
            print("✓ 后台未完成时，切回工作区仍选中原待创建 tab")
            model.switchTo(workspace: "request-other")
            let sourcePreviewWindow = WindowState(workspaceID: "request-source")
            FileManager.default.createFile(atPath: root.appendingPathComponent("broadcast").path, contents: Data())
            guard ProbeSupport.waitFor(timeout: 5, { model.workspaces.owner(of: "fixture/transport") == "request-source" }) else {
                print("✗ 广播未按创建意图落回原工作区"); return false
            }
            print("✓ 切换工作区后广播先到，创建响应前也没有误入当前工作区")
            let entriesBeforeRespond = SidebarListViewModel(model: model, window: sourcePreviewWindow).snapshot.entries.map(\.id)
            guard localTab.map({ entriesBeforeRespond.contains($0) }) == true,
                  !entriesBeforeRespond.contains("s:fixture/transport") else {
                print("✗ 广播早到时侧栏同时展示待创建 tab 与底部重复 tab：\(entriesBeforeRespond)"); return false
            }
            print("✓ 广播早到时侧栏只保留原位待创建 tab，不在底部重复闪出真实 tab")
            FileManager.default.createFile(atPath: root.appendingPathComponent("respond").path, contents: Data())
            passed = ProbeSupport.waitFor(timeout: 5, { done })
                && model.workspaces.owner(of: "fixture/transport") == "request-source"
                && model.workspaces.currentID == "request-other"
            let entriesAfterRespond = SidebarListViewModel(model: model, window: sourcePreviewWindow).snapshot.entries.map(\.id)
            guard localTab.map({ !entriesAfterRespond.contains($0) }) == true,
                  entriesAfterRespond.contains("s:fixture/transport") else {
                print("✗ 创建完成后未原位替换为真实 tab：\(entriesAfterRespond)"); return false
            }
            print("✓ 创建响应完成后原位替换为真实 tab，无重复条目")
            print("\(passed ? "✓" : "✗") 真新建请求跨工作区等待，先广播后响应仍保留创建时归属")
            preReplayOK = autoreleasepool {
                creationOrderCheck(model: model, root: root)
                    && feedbackCheck(model: model, root: root) && menuCheck(model: model, root: root)
                    && prepareDroppedOfflineArchive(model: model, root: root)
            }
            guard ProbeSupport.flushWorkspaceWrites(model) else { print("✗ transport writes pending"); return false }
        }
        return preReplayOK && passed
    }

    @MainActor
    private static func prepareDroppedOfflineArchive(model: WorkspaceModel, root: URL) -> Bool {
        guard let dropping = ProbeSupport.fakeSession(id: "offline-dropped", socket: "/tmp/absent.sock", pid: 0,
            kind: .agentStream(), state: "exited", code: 0) else { return false }
        let origin = RemoteOrigin(name: "fixture", socket: root.appendingPathComponent("remote.sock").path)
        let dropped = dropping.tagged(origin: origin)
        model.ingestForProbe([dropped])
        model.requestArchive(dropped)
        guard ProbeSupport.waitFor({ RemoteArchiveStore.load().entries[dropped.id]?.pending == true
            && model.session(withID: dropped.id)?.archived == true }) else {
            print("✗ 归档请求发送时断线转为本机持久化"); return false
        }
        print("✓ 归档请求发送时断线转为本机持久化")
        return true
    }

    @MainActor
    private static func offlineReplayCheck(root: URL) -> Bool {
        let droppedID = "fixture/offline-dropped"
        let sessionID = "fixture/offline-archive"
        let restoringID = "fixture/offline-restore"
        let deletedID = "fixture/offline-deleted"
        var offlineModel: WorkspaceModel? = WorkspaceModel()
        defer { offlineModel?.stop() }
        do {
            let offline = offlineModel!
            offline.ignoreSyncedWorkspaceLayoutForProbe = true
            guard let raw = ProbeSupport.fakeSession(id: "offline-archive", socket: "/tmp/absent.sock", pid: 0,
                kind: .agentStream(), state: "exited", code: 0) else { return false }
            let session = raw.tagged(origin: .init(name: "fixture", socket: root.appendingPathComponent("remote.sock").path))
            var restoring = session; restoring.id = restoringID
            var deleted = session; deleted.id = deletedID
            offline.ingestForProbe([session, restoring, deleted])
            offline.requestArchive(session)
            offline.requestArchive(restoring)
            offline.requestArchive(deleted)
            guard ProbeSupport.waitFor({ RemoteArchiveStore.load().entries[session.id]?.pending == true }),
                  ProbeSupport.waitFor({ RemoteArchiveStore.load().entries[restoring.id]?.pending == true
                      && RemoteArchiveStore.load().entries[deleted.id]?.pending == true }) else {
                print("✗ 离线归档待同步操作已落盘"); return false
            }
            var cancelled = false
            Task { await offline.restoreArchived(session: restoring.id); cancelled = true }
            guard ProbeSupport.waitFor({ cancelled && !offline.hasPendingWorkspaceWrites }) else { return false }
            guard ProbeSupport.flushWorkspaceWrites(offline) else { print("✗ offline writes pending"); return false }
        }
        guard ProbeSupport.retireWorkspaceWriter(&offlineModel, at: root) else { return false }
        let restarted = WorkspaceModel()
        guard restarted.layoutReliabilityOwnsReplica else { print("✗ archive replay lost ownership"); return false }
        restarted.ignoreSyncedWorkspaceLayoutForProbe = true
        restarted.settings.telemetryEnabled = false
        defer { restarted.stop() }
        var connected = false
        Task { await restarted.start(); connected = true }
        guard ProbeSupport.waitFor(timeout: 10, { FileManager.default.fileExists(atPath: root.appendingPathComponent("offline-replay-request").path) }) else {
            print("✗ 已进入真实重连补发"); return false
        }
        var changed = false
        Task { await restarted.restoreArchived(session: droppedID); changed = true }
        guard ProbeSupport.waitFor({ RemoteArchiveStore.load().entries[droppedID]?.session.archived == false }) else {
            print("✗ 补发期间新的恢复操作先落盘"); return false
        }
        FileManager.default.createFile(atPath: root.appendingPathComponent("offline-replay-respond").path, contents: Data())
        guard ProbeSupport.waitFor(timeout: 10, { connected && RemoteArchiveStore.load().entries[sessionID]?.pending == false
            && changed && RemoteArchiveStore.load().entries[droppedID] == nil
            && RemoteArchiveStore.load().entries[restoringID] == nil }),
              restarted.archivedSessions.contains(where: { $0.id == sessionID }),
              restarted.sidebarSessions.allSatisfy({ $0.id != sessionID }),
              restarted.session(withID: restoringID)?.archived == false,
              restarted.session(withID: deletedID) == nil,
              RemoteArchiveStore.load().entries[deletedID] == nil else {
            print("✗ 重启重连后补发归档并保留归档入口"); return false
        }
        print("✓ 重启重连后通过真实 broker 协议补发归档，活动列表不闪回")
        var restored = false
        Task { await restarted.restoreArchived(session: sessionID); restored = true }
        guard ProbeSupport.waitFor({ restored }),
              restarted.session(withID: sessionID)?.archived == false,
              RemoteArchiveStore.load().entries[sessionID] == nil,
              (try? String(contentsOf: root.appendingPathComponent("offline-replay-calls"), encoding: .utf8))
                == "offline-archive:archive\noffline-dropped:restore\noffline-restore:restore\noffline-archive:restore\n" else {
            print("✗ 确认后可恢复，仅向来源机器发送原始 ID"); return false
        }
        guard ProbeSupport.flushWorkspaceWrites(restarted) else { print("✗ replay writes pending"); return false }
        print("✓ 补发期间撤销也只发送最新恢复，来源已删除的不补发；始终发送原始 ID")
        return true
    }

    /// Exercise the actual request/response handoff, not only layout insertion.
    @MainActor
    private static func creationOrderCheck(model: WorkspaceModel, root: URL) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ title: String) { print("\(passed ? "✓" : "✗") \(title)"); ok = passed && ok }
        model.switchTo(workspace: "request-source")
        // Saved root rows and folders must not become anchors on the temporary axis.
        model.layout.addFolder(name: "保留分组", id: "saved-root-folder")
        if var saved = ProbeSupport.fakeSession(id: "saved-root", socket: root.appendingPathComponent("absent.sock").path,
                                               pid: 0, state: "exited", code: 0) {
            saved.creation = SessionCreationIntent(workspace: "request-source")
            model.ingestForProbe([saved])
            model.setTemporary(false, session: saved.id)
        }
        let window = model.activeWindow
        let sidebar = SidebarListViewModel(model: model, window: window)
        let permutations = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        for (group, folder) in [nil, "order-folder"].enumerated() {
            if let folder {
                model.layout.addFolder(name: "顺序分组", id: folder)
                model.layout.addFolder(name: "嵌套分组", parent: folder, id: "nested")
                model.layout.addFolder(name: "下一组", id: "next-group")
            }
            for (run, replies) in permutations.enumerated() {
                var names: [String] = [], ids: [String] = [], completed: Set<Int> = []
                var done: Set<Int> = []
                var middleGroup: String?
                for index in 0..<3 {
                    let name = "order-\(group)-\(run)-\(index)"
                    names.append(name)
                    try? name.write(to: root.appendingPathComponent("feedback-mode"), atomically: true, encoding: .utf8)
                    Task { await model.newSession(in: folder, program: .ctxAgent, on: "fixture"); done.insert(index) }
                    guard ProbeSupport.waitFor(timeout: 5, {
                        FileManager.default.fileExists(atPath: root.appendingPathComponent(name + "-request").path)
                    }), let id = window.selection, model.pendingSessionTabs[id] != nil else {
                        check(false, "连续新建请求已发出并显示本地 tab"); return false
                    }
                    ids.append(id)
                    check(model.scrollTarget == id, "新建时滚动目标指向本次占位行")
                    if index == 1, let folder, run == 0 {
                        model.newFolder(under: folder)
                        if let group = model.renaming {
                            model.rename(folder: group, to: "交错创建")
                            middleGroup = "f:" + group
                        }
                    }
                }
                func expectedTail() -> [String] {
                    var rows = ids.indices.map { completed.contains($0) ? "s:fixture/" + names[$0] : ids[$0] }
                    if let middleGroup { rows.insert(middleGroup, at: 2) }
                    return rows
                }
                func atEnd(_ snapshot: SidebarListSnapshot) -> Bool {
                    let entries = snapshot.entries.map(\.id)
                    let tail = expectedTail()
                    if folder != nil {
                        guard let end = entries.firstIndex(of: "f:next-group") else { return false }
                        return entries[..<end].suffix(tail.count) == tail[...]
                    }
                    return entries.suffix(tail.count) == tail[...]
                }
                check(ProbeSupport.waitFor { atEnd(sidebar.snapshot) },
                      "\(group)-\(run)：连续新建按发起顺序追加到本级末尾")
                for reply in replies {
                    // The original reveal has finished. A response must not enqueue another.
                    model.scrollTarget = nil
                    FileManager.default.createFile(atPath: root.appendingPathComponent(names[reply] + "-respond").path, contents: Data())
                    completed.insert(reply)
                    check(ProbeSupport.waitFor(timeout: 5, { done.contains(reply) && atEnd(sidebar.snapshot) }),
                          "\(group)-\(run)-\(reply)：乱序回包原位接续，其他 tab 不换位")
                    check(model.scrollTarget == nil, "会话接续不再次居中滚动侧栏")
                }
                let reloaded = SidebarListViewModel(model: model, window: window)
                check(atEnd(reloaded.snapshot),
                      "全部回包后重建展示仍保留创建顺序")
            }
        }
        try? FileManager.default.removeItem(at: root.appendingPathComponent("feedback-mode"))
        return ok
    }

    /// Hold replies behind explicit gates: assertions run while the request is still pending.
    @MainActor
    private static func feedbackCheck(model: WorkspaceModel, root: URL) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ title: String) { print("\(passed ? "✓" : "✗") \(title)"); ok = passed && ok }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        func touch(_ name: String) { FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: Data()) }
        func pending() -> [SessionOperationFeedback.Item] { model.sessionOperationFeedback.workspaces["request-source"] ?? [] }
        model.switchTo(workspace: "request-source")
        let sourceWindow = WindowState(workspaceID: "request-source")
        let otherWindow = WindowState(workspaceID: "request-other")
        model.register(sourceWindow); model.register(otherWindow)
        model.activate(sourceWindow)
        defer { model.unregister(otherWindow); model.unregister(sourceWindow) }
        check(model.sessionOperationFeedback.workspaces.isEmpty, "创建成功后清除等待状态")
        model.workspaces.updateLayout(of: "request-source") {
            $0.addFolder(name: "创建分组", id: "pending-folder")
            $0.toggleCollapsed("pending-folder")
        }
        for mode in ["isolation-closed", "isolation-ready", "response-only", "delete-failure", "archive-feedback", "create-failure", "late-closed", "late-selected"] {
            try? mode.write(to: root.appendingPathComponent("feedback-mode"), atomically: true, encoding: .utf8)
            var done = false
            let isolate = mode.hasPrefix("isolation-")
            let start = ContinuousClock.now
            Task { await model.newSession(in: mode == "response-only" ? "pending-folder" : nil,
                                          program: .ctxAgent, cwd: isolate ? "/fixture/source" : nil,
                                          on: "fixture", isolate: isolate); done = true }
            var earlyTab: PendingSessionTab?
            if isolate {
                guard ProbeSupport.waitFor(timeout: 5, { exists(mode + "-preparing") }),
                      let tab = model.selection.flatMap({ model.pendingSessionTabs[$0] }),
                      tab.acceptsDraft, !exists(mode + "-request"),
                      WorkspaceRootCoordinator(model: model, window: sourceWindow).snapshot.pending?.value === tab
                else { print("✗ 隔离目录准备期间未展示草稿面板"); return false }
                print("✓ 隔离目录仍在准备，草稿面板已选中，耗时 \(start.duration(to: .now))")
                earlyTab = tab
                if mode == "isolation-closed" { model.closePendingTab(tab.id) }
                else { check(pendingPaneCheck(tab, typing: "draft-" + mode), "隔离过程中可以编辑草稿") }
                touch(mode + "-prepared")
                if mode == "isolation-closed" {
                    check(ProbeSupport.waitFor(timeout: 5, { done }) && !exists(mode + "-request")
                          && model.pendingSessionTabs[tab.id] == nil, "准备期间关闭后不启动会话")
                    continue
                }
            }
            guard ProbeSupport.waitFor(timeout: 5, { exists(mode + "-request") }) else {
                check(false, "延迟创建请求已发出"); return false
            }
            check(!done && pending().count == 1, "\(mode)：服务端未响应时已有创建反馈")
            let tab = model.selection.flatMap { model.pendingSessionTabs[$0] }
            check(tab != nil && tab?.workspace == "request-source", "后台创建未完成时本地 tab 已出现并选中")
            if let earlyTab {
                let cwd = try? String(contentsOf: root.appendingPathComponent(mode + "-cwd"), encoding: .utf8)
                check(cwd == "/fixture/copy" && tab === earlyTab && earlyTab.composer.draft == "draft-" + mode,
                      "隔离完成后沿用原标签和草稿，仅向副本目录创建会话")
            } else {
                tab?.composer.draft = "draft-" + mode
            }
            let localRows = SidebarListViewModel(model: model, window: sourceWindow)
            check(localRows.snapshot.entries.contains { if case let .creation(row) = $0 { return row.id == tab?.id }; return false },
                  "本地待创建 tab 已进入真实侧栏展示投影")
            let root = WorkspaceRootCoordinator(model: model, window: sourceWindow)
            check(root.snapshot.pending?.value === tab, "正文区域已展示同一待创建 tab，尚不依赖 broker 会话")
            if mode == "response-only", let tab {
                check(localRows.snapshot.entries.contains {
                    if case let .creation(row) = $0 { return row.folder == "pending-folder" && row.depth == 1 }
                    return false
                } && model.focusedFolder(in: sourceWindow) == "pending-folder",
                      "待创建 tab 已展开原分组并保留后续新建的目录上下文")
                check(pendingPaneCheck(tab), "待创建面板在屏幕外实际挂载，草稿输入区可呈现")
            }
            if mode == "late-closed", let tab { model.closePendingTab(tab.id) }
            if mode == "late-selected" { model.select("s:fixture/response-only", in: sourceWindow) }
            let selectionBeforeReply = sourceWindow.selection
            check(model.sessionOperationFeedback.workspaces["request-other"] == nil, "等待提示只属于发起创建的工作区")
            touch(mode + "-respond")
            check(ProbeSupport.waitFor(timeout: 5, { done }) && pending().isEmpty, "\(mode)：请求结束后清除创建反馈")
            if mode == "late-closed" || mode == "late-selected" {
                check(sourceWindow.selection == selectionBeforeReply, "迟到回包不抢回已关闭或已切走的 tab")
            }
            if mode == "create-failure" {
                check(tab?.composer.draft == "draft-create-failure" && tab.map { model.pendingSessionTabs[$0.id] != nil } == true,
                      "失败保留本地 tab 和草稿")
                check(!model.sessions.contains { $0.rawID == mode }
                    && model.banner?.contains("fixture create failed") == true, "创建失败保留原错误，不留下假 tab")
            } else {
                check(model.sessions.contains { $0.id == "fixture/" + mode }
                    && model.workspaces.owner(of: "fixture/" + mode) == "request-source",
                      "\(mode)：仅收到响应也立即展示新 tab，无需等待广播")
                let composer = AgentComposerViewModel()
                composer.bindDraft(to: "local/fixture/" + mode)
                check(composer.draft == "draft-" + mode, "后台会话接续本地 tab 草稿，未自动发送")
                check(tab.map { model.pendingSessionTabs[$0.id] == nil } == true, "完成后移除待创建展示，不留下重复 tab")
            }
        }
        try? FileManager.default.removeItem(at: root.appendingPathComponent("feedback-mode"))
        let sidebar = SidebarListViewModel(model: model, window: sourceWindow)
        let chrome = SidebarChromeViewModel(model: model, window: sourceWindow)
        let presentation = WorkspaceRootCoordinator(model: model, window: sourceWindow)
        let sourceFeedback = FeedbackViewModel(model: model, window: sourceWindow)
        let otherFeedback = FeedbackViewModel(model: model, window: otherWindow)
        func visible(_ id: String) -> Bool {
            sidebar.snapshot.rows.contains { $0.id == DragPayload.session(id).text }
        }
        model.workspaces.updateLayout(of: "request-source") { $0.addFolder(name: "删除恢复位置", id: "delete-folder") }
        for name in ["response-only", "delete-failure"] {
            let id = "fixture/" + name
            guard var updated = model.sessions.first(where: { $0.id == id }) else { return false }
            model.workspaces.updateLayout(of: "request-source") {
                $0.move(id, kind: .session, to: "delete-folder", index: 0, sessions: [id])
                if name == "delete-failure" { $0.rightPane = id }
            }
            model.select(DragPayload.session(id).text, in: sourceWindow)
            ProbeSupport.settle(0.04)
            let previousWorkspace = model.workspaces["request-source"]
            let previousRows = sidebar.snapshot.rows.map(\.id)
            let previousCount = model.sessionCountsByWorkspace["request-source"] ?? 0
            if name == "delete-failure" { touch(name + "-close-fail") }
            var done = false
            Task { await model.close(session: id, deleting: true); done = true }
            guard ProbeSupport.waitFor(timeout: 5, { exists(name + "-close-calls") }) else {
                check(false, "延迟删除请求已发出"); return false
            }
            check(!done && pending().count == 1 && model.sessionOperationFeedback.isPending(id),
                  "\(name)：删除等待期间不显示进度，仍记录请求状态")
            check(model.sessions.contains { $0.id == id } && model.workspaces.owner(of: id) == "request-source",
                  "删除未确认前保留真实会话和布局")
            check(ProbeSupport.waitFor { !visible(id) && presentation.snapshot.left?.id != id
                && presentation.snapshot.right?.id != id }, "\(name)：响应前侧栏和内容区立即移除 tab")
            check(chrome.snapshot.workspaces.chips.first { $0.workspace.id == "request-source" }?.sessions == previousCount - 1
                && !presentation.snapshot.welcome.recentSessions.contains { $0.id == id }
                && model.selectedSessionID(in: sourceWindow) == nil,
                  "\(name)：工作区计数、最近会话和选中命令同步排除待删除 tab")
            check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites })
                && model.workspaces["request-source"] == previousWorkspace
                && WorkspaceLocalViewState(model.workspaces).applying(to:WorkspacesStore.loadMigrating())["request-source"] == previousWorkspace,
                  "\(name)：提前隐藏不改变真实布局及持久化位置")
            updated.handoff = "删除等待期间的新交接内容"
            model.updateForProbe(updated)
            ProbeSupport.settle(0.04)
            check(!visible(id) && model.sessions.first { $0.id == id }?.handoff == updated.handoff,
                  "\(name)：迟到状态广播更新真实记录，不让待删除 tab 闪回")
            var duplicateDone = false
            Task { await model.close(session: id, deleting: true); duplicateDone = true }
            check(ProbeSupport.waitFor { duplicateDone } && pending().count == 1
                && model.sessionOperationFeedback.isPending(id)
                && (try? String(contentsOf: root.appendingPathComponent(name + "-close-calls"), encoding: .utf8)) == "close\n",
                  "重复点击删除只发送一次请求")
            if name == "response-only" { ok = feedbackScreenshot(model: model, root: root) && ok }
            if name == "delete-failure" {
                model.select(DragPayload.session("fixture/archive-feedback").text, in: sourceWindow)
                model.activate(otherWindow)
            }
            touch(name + "-close-respond")
            check(ProbeSupport.waitFor(timeout: 5, { done }) && pending().isEmpty
                && !model.sessionOperationFeedback.isPending(id) && model.isSessionPresented(id),
                  "\(name)：删除请求结束后清除等待状态")
            if name == "delete-failure" {
                check(model.sessions.contains { $0.id == id }
                    && model.workspaces.owner(of: id) == "request-source"
                    && model.banner?.contains("fixture delete failed") == true,
                      "删除失败显示原因，原 tab 和布局仍可操作")
                check(ProbeSupport.waitFor { visible(id) && presentation.snapshot.right?.id == id }
                    && sidebar.snapshot.rows.map(\.id) == previousRows
                    && presentation.snapshot.right?.handoff == updated.handoff,
                      "删除失败恢复原行位置、右栏和最新内容")
                check(model.activeWindow === otherWindow && model.workspaces.currentID == "request-other"
                    && sourceWindow.selection == DragPayload.session("fixture/archive-feedback").text,
                      "失败恢复不抢回窗口，也不覆盖等待期间的新选择")
                check(ProbeSupport.waitFor { sourceFeedback.items.contains { $0.scope.session == id } }
                    && !otherFeedback.items.contains { $0.scope.session == id },
                      "迟到的删除失败只更新来源工作区，不串到等待期间切换的窗口")
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name + "-close-fail"))
                var retried = false
                Task { await model.close(session: id, deleting: true); retried = true }
                check(ProbeSupport.waitFor { retried } && !model.sessions.contains { $0.id == id }
                    && model.banner?.contains("fixture delete failed") != true, "删除失败后可重试，成功移除并清除旧错误")
            } else {
                check(!model.sessions.contains { $0.id == id } && model.workspaces.owner(of: id) == nil,
                      "成功响应立即移除 tab 和布局，不等待删除广播")
                model.removeForProbe(name, from: .init(name: "fixture", socket: root.appendingPathComponent("remote.sock").path))
                check(!model.sessions.contains { $0.id == id }, "迟到的删除广播保持幂等")
            }
            model.activate(sourceWindow)
        }
        guard var archive = model.sessions.first(where: { $0.id == "fixture/archive-feedback" }) else { return false }
        let archiveView = ArchiveViewModel(model: model)
        func rowSnapshot(_ id: String) -> SidebarRowSnapshot? {
            for entry in sidebar.snapshot.entries {
                if case let .row(snap) = entry, snap.row.id == DragPayload.session(id).text { return snap }
            }
            return nil
        }

        let originalDisplayName = archive.displayName
        touch("rename-fail")
        model.submitRename(session: archive.id, to: "乐观重命名")
        guard ProbeSupport.waitFor({ exists("rename-calls") }) else { check(false, "重命名请求已发出"); return false }
        check(ProbeSupport.waitFor {
            if case let .session(presented)? = rowSnapshot(archive.id)?.row.node {
                return presented.displayName == "乐观重命名"
            }
            return false
        } && model.session(withID: archive.id)?.renamed == false,
              "重命名响应前侧栏立即显示新名称，真实会话记录保持未确认")
        touch("rename-respond")
        check(ProbeSupport.waitFor {
            model.banner?.contains("fixture rename failed") == true
                && {
                    if case let .session(presented)? = rowSnapshot(archive.id)?.row.node {
                        return presented.displayName == originalDisplayName
                    }
                    return false
                }()
        }, "重命名失败提示错误并立即恢复侧栏原名")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("rename-fail"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("rename-calls"))
        model.submitRename(session: archive.id, to: "乐观重命名")
        check(ProbeSupport.waitFor { model.session(withID: archive.id)?.displayName == "乐观重命名" }
            && model.banner?.contains("fixture rename failed") != true,
              "重命名重试成功后提交本地记录并清除错误")

        if var withTouched = model.session(withID: archive.id) {
            withTouched.touched = ["/home/fixture/edited.swift"]
            model.updateForProbe(withTouched)
            archive = withTouched
        }
        ProbeSupport.settle(0.04)
        check(ProbeSupport.waitFor { (rowSnapshot(archive.id)?.changeCount ?? 0) > 0 }, "初始展示待看改动徽标")
        touch("clear-touched-fail")
        model.requestClearTouched(archive, confirm: { _ in true })
        guard ProbeSupport.waitFor({ exists("clear-touched-calls") }) else { check(false, "清除改动请求已发出"); return false }
        check(ProbeSupport.waitFor { rowSnapshot(archive.id)?.changeCount == 0 }
            && model.session(withID: archive.id)?.touched == ["/home/fixture/edited.swift"],
              "清除改动响应前侧栏立即清空徽标，真实记录保持未确认")
        touch("clear-touched-respond")
        check(ProbeSupport.waitFor {
            model.banner?.contains("fixture clear touched failed") == true
                && (rowSnapshot(archive.id)?.changeCount ?? 0) > 0
        }, "清除改动失败提示错误并恢复侧栏改动徽标")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("clear-touched-fail"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("clear-touched-calls"))
        if let retryTarget = model.session(withID: archive.id) {
            model.requestClearTouched(retryTarget, confirm: { _ in true })
        }
        check(ProbeSupport.waitFor { model.session(withID: archive.id)?.touched.isEmpty == true }
            && rowSnapshot(archive.id)?.changeCount == 0
            && model.banner?.contains("fixture clear touched failed") != true,
              "清除改动重试成功后清空记录并清除错误")

        guard let archiveTarget = model.session(withID: archive.id) else { return false }
        touch("archive-fail")
        model.requestArchive(archiveTarget)
        guard ProbeSupport.waitFor({ exists("archive-calls") }) else { check(false, "归档请求已发出"); return false }
        check(pending().count == 1 && pending()[0].sessionID == archive.id
            && model.sessions.first(where: { $0.id == archive.id })?.archived == false
            && ProbeSupport.waitFor { !visible(archive.id) },
              "归档响应前侧栏立即收起 tab，真实记录保持未确认")
        model.requestArchive(archiveTarget)
        model.requestDelete(archiveTarget)
        check(model.sessionConfirmation == nil
            && (try? String(contentsOf: root.appendingPathComponent("archive-calls"), encoding: .utf8)) == "archive\n",
              "归档等待期间不重复请求，也不再次弹删除确认")
        touch("archive-respond")
        check(ProbeSupport.waitFor { pending().isEmpty && visible(archive.id) }
            && model.sessions.first(where: { $0.id == archive.id })?.archived == false
            && model.banner?.contains("fixture archive failed") == true,
              "归档失败提示错误并立即恢复侧栏 tab")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("archive-fail"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("archive-calls"))
        if let retryArchive = model.session(withID: archive.id) { model.requestArchive(retryArchive) }
        check(ProbeSupport.waitFor { pending().isEmpty && model.sessions.first(where: { $0.id == archive.id })?.archived == true }
            && !visible(archive.id)
            && model.banner?.contains("fixture archive failed") != true,
              "仅收到归档成功响应也保持收起 tab 并清除旧错误")
        archiveView.refreshForProbe()
        check(archiveView.snapshot.ids.contains(archive.id), "归档成功后出现在归档列表")

        touch("restore-fail")
        var restored = false
        Task { await model.restoreArchived(session: archive.id); restored = true }
        guard ProbeSupport.waitFor({ exists("restore-calls") }) else { check(false, "恢复归档请求已发出"); return false }
        archiveView.refreshForProbe()
        check(!restored && pending().count == 1 && pending()[0].sessionID == archive.id
            && !archiveView.snapshot.ids.contains(archive.id),
              "恢复归档响应前归档列表立即移除该条目")
        touch("restore-respond")
        check(ProbeSupport.waitFor { restored } && pending().isEmpty
            && model.sessions.first(where: { $0.id == archive.id })?.archived == true
            && model.banner?.contains("fixture restore failed") == true,
              "恢复归档失败显示错误并保留真实归档状态")
        archiveView.refreshForProbe()
        check(archiveView.snapshot.ids.contains(archive.id), "恢复归档失败后条目恢复回归档列表")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("restore-fail"))
        restored = false
        Task { await model.restoreArchived(session: archive.id); restored = true }
        check(ProbeSupport.waitFor { restored } && pending().isEmpty
            && model.sessions.first(where: { $0.id == archive.id })?.archived == false
            && model.banner?.contains("fixture restore failed") != true,
              "恢复归档可重试，成功后立即显示 tab 并清除旧错误")
        return ok
    }

    @MainActor
    private static func feedbackScreenshot(model: WorkspaceModel, root: URL) -> Bool {
        let created = model.sessionOperationFeedback.begin(in: "request-source")!
        defer { model.sessionOperationFeedback.finish(created) }
        let view = NSHostingView(rootView: SidebarView(model: model).background(AppTheme.sidebar))
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 600)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("✗ 等待反馈可在最窄侧栏渲染"); return false
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? root.appendingPathComponent("feedback.png").path
        do { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
        catch { print("✗ 等待反馈截图失败：\(error)"); return false }
        print("✓ 新建和删除同时等待时，220 点侧栏不再包含操作进度卡片：\(path)")
        return true
    }

    @MainActor
    private static func menuCheck(model: WorkspaceModel, root: URL) -> Bool {
        let source = WindowState(workspaceID: "request-source")
        let other = WindowState(workspaceID: "request-other")
        model.register(source)
        model.register(other)
        defer { model.omnibar.dismiss(); model.unregister(source); model.unregister(other) }
        model.workspaces.setCwd("/fixture/source", for: "request-source")
        model.workspaces.setCwd("/fixture/other", for: "request-other")
        model.workspaces.setWebProfile("source-profile", for: "request-source")
        var filter = SessionFilter()
        filter.tags = ["来源标签"]
        model.setFilter(filter, in: source)
        var ok = true
        func check(_ passed: Bool, _ title: String) {
            print("\(passed ? "✓" : "✗") \(title)")
            ok = passed && ok
        }
        func invoke(_ title: String, in menu: NSMenu) {
            guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
                check(false, "菜单中存在\(title)"); return
            }
            menu.performActionForItem(at: index)
        }
        func request(_ id: String) -> [String: Any]? {
            guard let data = try? Data(contentsOf: root.appendingPathComponent(id + ".json")) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        func landed(_ id: String, folder: String? = nil) -> Bool {
            // The broadcast can make a session visible before the create reply
            // commits its destination. Wait for the complete expected state;
            // seeing the session alone does not mean creation has settled.
            ProbeSupport.waitFor(timeout: 5, {
                model.sessions.contains { $0.id == id }
                    && model.workspaces.owner(of: id) == "request-source"
                    && model.workspaces["request-source"]?.layout.placement[id] == folder
                    && model.workspaces["request-source"]?.layout.isTemporary(id) == (folder == nil)
                    && model.workspaces["request-source"]?.layout.tags(of: id) == ["来源标签"]
            })
        }

        func creationMenu() -> NSMenu {
            let menu = SnapshotMenu(of: SidebarNativeMenus.creationMenu(
                model: model, folder: nil, window: source))
            menu.update()
            ProbeSupport.settle(0.1)
            return menu
        }
        model.settings.isolateNewSessionsByDefault = true
        model.activate(other)
        model.activate(source)
        let hints = root.appendingPathComponent("idle-warm")
        check(ProbeSupport.waitFor(timeout: 4, {
            (try? String(contentsOf: hints, encoding: .utf8)) == "/fixture/source\n"
        }), "快速切换工作区后只提前准备最终本机目录，无需打开新建菜单")
        model.settings.isolateNewSessionsByDefault = false
        let menu = creationMenu()
        model.activate(other)
        invoke(L10n.tr("New…"), in: menu)
        ProbeSupport.settle(0.2)
        check(model.omnibar.current?.resolvedToken == "source-profile", "非当前窗口的新建菜单仍继承来源工作区身份")
        model.omnibar.current?.query = "https://example.invalid/creation-workspace"
        model.omnibar.handle(.run)
        check(landed("ui-1") && request("ui-1")?["profile"] as? String == "source-profile",
              "demo 菜单打开网页，焦点到 proton 后仍落回原工作区临时区和标签")
        check(model.activeWindow === other && other.selection == nil, "新网页不抢另一扇窗的焦点和选择")

        model.activate(source)
        let terminal = creationMenu()
        invoke(L10n.tr("New…"), in: terminal)
        ProbeSupport.settle(0.2)
        model.omnibar.create(.program(.shell))
        model.activate(other)
        check(landed("ui-2") && request("ui-2")?["cwd"] as? String == "/fixture/source",
              "菜单动作入队后切窗，终端仍使用来源工作区的目录与归属")

        model.workspaces.updateLayout(of: "request-source") { $0.addFolder(name: "来源分组", id: "menu-folder") }
        model.activate(source)
        model.promptForNewSession(in: "menu-folder", window: source)
        ProbeSupport.settle(0.2)
        model.omnibar.current?.directory = "/fixture/direct-create"
        model.omnibar.current?.query = "https://example.invalid/ignore-this-search"
        model.omnibar.create(.program(.shell))
        check(model.omnibar.current == nil, "直接创建后浮层立即关闭")
        model.activate(other)
        check(landed("ui-3", folder: "menu-folder")
              && request("ui-3")?["cwd"] as? String == "/fixture/direct-create",
              "分组浮层直接新建使用编辑目录和原分组，不执行残留的网址")

        model.unregister(other)
        model.activate(source)
        model.promptForWebSession(in: nil)
        ProbeSupport.settle(0.2)
        model.omnibar.current?.query = "https://example.invalid/same-window"
        model.switchTo(workspace: "request-other", in: source)
        model.omnibar.handle(.run)
        check(landed("ui-4") && model.workspaces.currentID == "request-other",
              "同一窗口在输入地址后切工作区，新网页仍留在打开输入栏的工作区")
        model.switchTo(workspace: "request-source", in: source)
        model.saveDocument(FloatingBrowserSave(
            url: "https://example.invalid/saved-document", profile: "source-profile",
            agentSessionID: "fixture/transport"))
        let savedLanded = ProbeSupport.waitFor(timeout: 5, {
            model.sessions.contains { $0.id == "ui-5" }
                && model.workspaces.owner(of: "ui-5") == "request-source"
        })
        let savedRequest = request("ui-5")
        check(savedLanded
              && savedRequest?["url"] as? String == "https://example.invalid/saved-document"
              && savedRequest?["profile"] as? String == "source-profile"
              && savedRequest?["parent"] as? String == "fixture/transport",
              "存为资料经真实创建请求保存地址、身份和来源 Agent")
        check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites }), "真实 UI 请求的异步保存完成")
        let saved = WorkspacesStore.loadMigrating()
        check(["ui-1", "ui-2", "ui-3", "ui-4", "ui-5"].allSatisfy { saved.owner(of: $0) == "request-source" },
              "五个真实 UI 请求的归属落盘后均保留")
        guard let parent = model.session(withID: "fixture/transport") else { return false }
        model.requestArchive(parent)
        check(model.sessionConfirmation?.documents.map(\.id) == ["ui-5"],
              "归档有资料的 Agent 时提供资料去向选择")
        model.sessionConfirmation?.documentDestination = .move("menu-folder")
        model.confirmSessionAction()
        check(ProbeSupport.waitFor(timeout: 5, {
            model.session(withID: parent.id)?.archived == true
                && model.workspaces["request-source"]?.layout.placement["ui-5"] == "menu-folder"
        }) && model.session(withID: "ui-5")?.parent == parent.id,
              "归档确认后移动资料到所选分组并保留原 parent")

        // The same socket fixture acknowledges each record separately, including Undo.
        guard let main = ProbeSupport.fakeSession(id: "pages-root", socket: "", pid: 0, kind: .agentStream()),
              let child = ProbeSupport.fakeSession(id: "pages-child", socket: "", pid: 0, kind: .agentStream(), parent: main.id),
              let page = ProbeSupport.fakeSession(id: "pages-web", socket: "", pid: 0, kind: .webPage(WebAddress.blank), parent: child.id)
        else { return false }
        model.ingestForProbe([main, child, page])
        model.requestArchive(main)
        check(model.sessionConfirmation?.pages.saved.map(\.id) == [page.id], "归档父会话时列出子会话网页")
        model.sessionConfirmation?.releasePages = true
        model.confirmSessionAction()
        check(ProbeSupport.waitFor(timeout: 5) {
            model.session(withID: main.id)?.archived == true && model.session(withID: page.id)?.archived == true
        } && model.session(withID: child.id)?.archived == false, "单独勾选网页不会归档子会话")
        model.performUndo()
        check(ProbeSupport.waitFor(timeout: 5) {
            model.session(withID: main.id)?.archived == false && model.session(withID: page.id)?.archived == false
        } && model.session(withID: page.id)?.parent == child.id, "撤销恢复网页和原有父子关系")
        return ok
    }

    @MainActor
    private static func pendingPaneCheck(_ tab: PendingSessionTab, typing text: String? = nil) -> Bool {
        let view = NSHostingView(rootView: PendingSessionPane(tab: tab).frame(width: 640, height: 480))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -20000, y: -20000, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(window.frame) }) else { return false }
        window.contentView = view; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        view.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1)
        if let text {
            func editor(in node: NSView) -> NSTextView? {
                if let editor = node as? NSTextView { return editor }
                for child in node.subviews {
                    if let editor = editor(in: child) { return editor }
                }
                return nil
            }
            guard let input = editor(in: view), input.isEditable else { return false }
            input.insertText(text, replacementRange: NSRange(location: 0, length: 0))
            guard tab.composer.draft == text else { return false }
            view.layoutSubtreeIfNeeded()
        }
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(window.frame) }),
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"],
           let png = bitmap.representation(using: .png, properties: [:]) {
            let destination = URL(fileURLWithPath: path).deletingPathExtension().path + (text == nil ? "-pending.png" : "-isolation.png")
            try? png.write(to: URL(fileURLWithPath: destination))
        }
        return view.bounds.width == 640 && view.bounds.height == 480 && !tab.composer.draft.isEmpty
    }

}
