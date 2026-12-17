import TexoCore
import Foundation

/// Real WorkspaceModel + NDJSON transport, with deterministic Git responses.
/// Native filesystem delivery is independently covered by broker integration tests.
enum GitRefreshProbe {
    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("gitrefresh")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ condition: Bool, _ name: String) {
            print("\(condition ? "PASS" : "FAIL") \(name)")
            ok = ok && condition
        }
        let script = root.appendingPathComponent("fixture.py")
        let source = #"""
import json, pathlib, socket, sys, threading
root = pathlib.Path(sys.argv[1]); (root/'run').mkdir(exist_ok=True)
for name in ['a','b']: (root/name).mkdir(exist_ok=True)
lock = threading.Lock()
def serve(c):
    try:
        for line in c.makefile('rb'):
            q=json.loads(line); req=q['req']; out=dict(seq=q.get('seq'),res='ok')
            if req=='hello': out.update(res='hello',build='unknown',pid=0,features=['run_git','paths_exist','watch_git'])
            elif req=='list_sessions':
                out.update(res='sessions', sessions=[dict(id=n,kind='terminal',command=['bash'],cwd=str(root/n),title=n,state='exited',code=0,liveness='hosted',socket=str(root/'absent.sock'),pid=0,created_at=1) for n in ['a','b']])
            elif req=='list_remotes': out.update(res='remotes',remotes=[])
            elif req=='paths_exist': out.update(res='exists',exists=[pathlib.Path(p).is_dir() for p in q['paths']])
            elif req=='watch_git':
                (root/'watched.json').write_text(json.dumps(q['paths']))
                if (root/'old-core').exists(): out.update(res='error',message='unsupported watch_git')
            elif req=='run_git':
                with lock:
                    with (root/'calls.jsonl').open('a') as f: f.write(json.dumps(q)+'\n')
                args=q['args']; value=q['cwd']+'\n' if 'rev-parse' in args else ''
                if args==['rev-parse','--verify','HEAD']:
                    head=root/'head'; value=head.read_text() if head.exists() else 'a'*40
                if 'log' in args:
                    value='1\t0\t新增.swift\n'
                if 'status' in args:
                    status=root/(pathlib.Path(q['cwd']).name+'-status')
                    if status.exists(): value=status.read_text()
                out.update(res='git',stdout=value,stderr='',code=1 if 'log' in args and (root/'fail-log').exists() else 0,truncated=False)
                if 'status' in args and (root/'hold').exists():
                    (root/'held').touch()
                    import time
                    while (root/'hold').exists(): time.sleep(.01)
            c.sendall((json.dumps(out)+'\n').encode())
    except (OSError, ValueError): pass
server=socket.socket(socket.AF_UNIX); server.bind(str(root/'run/broker.sock')); server.listen()
def accept():
    while True:
        c,_=server.accept(); threading.Thread(target=serve,args=(c,),daemon=True).start()
threading.Thread(target=accept,daemon=True).start(); (root/'ready').touch(); sys.stdin.read()
"""#
        do { try source.write(to: script, atomically: true, encoding: .utf8) }
        catch { print("FAIL fixture write: \(error)"); return false }
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path]
        process.standardInput = input
        do { try process.run() } catch { print("FAIL fixture start: \(error)"); return false }
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        guard ProbeSupport.waitFor(timeout: 5, { FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path) }) else {
            print("FAIL fixture readiness"); return false
        }
        func calls(_ repo: String? = nil, operation: String = "status") -> Int {
            let text = (try? String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").filter { line in
                guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      (row["args"] as? [String])?.contains(operation) == true else { return false }
                return repo == nil || row["cwd"] as? String == repo
            }.count
        }
        let model = WorkspaceModel()
        model.settings.telemetryEnabled = false
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        var started = false
        Task { await model.start(); started = true }
        defer { model.stop() }
        guard ProbeSupport.waitFor(timeout: 10, { started && calls() >= 2 }) else {
            print("FAIL initial Git refresh"); return false
        }
        check(calls() == 2, "initial snapshot queries each clean repository once")
        let watched = (try? Data(contentsOf: root.appendingPathComponent("watched.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String] } ?? []
        check(watched.sorted() == [root.appendingPathComponent("a").path, root.appendingPathComponent("b").path], "repository watches are installed before reading snapshots")
        let initial = calls()
        ProbeSupport.settle(4)
        let idleCalls = calls() - initial
        check(idleCalls == 0, "idle for four seconds starts zero Git processes")
        let a = root.appendingPathComponent("a").path, b = root.appendingPathComponent("b").path
        let beforeA = calls(a), beforeB = calls(b)
        let sourcesBefore = model.changeSourceBuildCount
        for _ in 0..<50 { model.enqueueForProbe(.gitChanged(paths: [a])) }
        model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a) > beforeA }), "repository event refreshes its snapshot")
        ProbeSupport.settle(1)
        let burstCalls = calls(a) - beforeA
        check(burstCalls == 1, "fifty duplicate notifications become one Git query")
        check(calls(b) == beforeB, "unaffected repository is not queried")
        check(model.changeSourceBuildCount == sourcesBefore, "repository notifications reuse session directory parsing")
        if let first = model.sessions.first(where: { $0.id == "a" }),
           let second = model.sessions.first(where: { $0.id == "b" }) {
            _ = model.changeCounts(for: first); _ = model.changeCounts(for: second)
            do { try " M changed.swift\0".write(to: root.appendingPathComponent("a-status"), atomically: true, encoding: .utf8) }
            catch { check(false, "write changed status fixture"); return false }
            model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
            check(ProbeSupport.waitFor(timeout: 4, { model.changeCounts(for: first).total == 1 }),
                  "changed repository invalidates and recomputes its visible answer")
            let computed = model.changeCalculationCount
            _ = model.changeCounts(for: second)
            check(model.changeCalculationCount == computed, "repository A changes retain the cached answer for repository B")
            _ = model.changeCounts(for: first)
            check(model.changeCalculationCount == computed, "repeated reads reuse the refreshed repository answer")
            check(model.uncommittedChanges(for: first).count == 1, "a modified file counts as uncommitted")
            model.requestClose(first)
            let closing = model.sessionConfirmation
            check(closing?.action == .close && closing?.uncommitted.count == 1
                    && closing?.uncommittedNote?.contains("changed.swift") == true && closing?.confirmLabel == L10n.tr("End anyway"),
                  "closing an exited session that still has uncommitted code asks first and names the file")
            model.sessionConfirmation = nil
            model.requestDelete(first)
            check(model.sessionConfirmation?.uncommitted.count == 1 && model.sessionConfirmation?.confirmLabel == L10n.tr("Delete anyway"),
                  "deleting a session with uncommitted code lists it in the confirmation")
            model.sessionConfirmation = nil
            check(model.uncommittedChanges(for: second).isEmpty
                    && WorkspaceModel.SessionConfirmation(session: second, action: .delete).uncommittedNote == nil,
                  "a clean session's confirmation has no uncommitted note")
        } else { check(false, "cache fixture sessions exist"); return false }
        func updatedSession(touched: [String] = [], command: String = "bash") -> Session {
            let json: [String: Any] = ["id": "a", "kind": "terminal", "command": [command],
                "cwd": a, "title": "renamed", "state": "exited", "code": 0, "liveness": "hosted",
                "socket": root.appendingPathComponent("absent.sock").path, "pid": 0,
                "created_at": 1, "touched": touched]
            return try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        }
        if model.sessions.contains(where: { $0.id == "a" }) {
            let updated = updatedSession()
            model.enqueueForProbe(.sessionChanged(updated)); model.flushEventsForProbe()
            let beforeTitle = calls(a)
            model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
            check(ProbeSupport.waitFor(timeout: 4, { calls(a) > beforeTitle }), "renamed session remains in Git refresh")
            check(model.changeSourceBuildCount == sourcesBefore, "title updates retain derived directory inputs")
            let touched = updatedSession(touched: [a + "/新增.swift"])
            let beforeTouched = calls(a)
            model.enqueueForProbe(.sessionChanged(touched)); model.flushEventsForProbe()
            check(ProbeSupport.waitFor(timeout: 4, { calls(a) > beforeTouched }), "new touched files trigger refresh")
            check(model.changeSourceBuildCount == sourcesBefore + 1, "only changed session rebuilds directory inputs")
        } else { check(false, "fixture session exists") }

        func currentWatches() -> Set<String> {
            guard let data = try? Data(contentsOf: root.appendingPathComponent("watched.json")),
                  let paths = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
            return Set(paths)
        }
        do { try FileManager.default.removeItem(atPath: b) }
        catch { check(false, "delete fixture directory"); return false }
        model.enqueueForProbe(.gitChanged(paths: [b])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, {
            let paths = currentWatches(); return paths.contains(a) && !paths.contains(b)
        }), "cached directory inputs still detect a removed repository")
        do { try FileManager.default.createDirectory(atPath: b, withIntermediateDirectories: true) }
        catch { check(false, "recreate fixture directory"); return false }
        let beforeRecreated = calls(b)
        model.enqueueForProbe(.gitChanged(paths: [b])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { currentWatches().contains(b) && calls(b) > beforeRecreated }),
              "recreated directory is resolved and watched again")
        check(model.changeSourceBuildCount == sourcesBefore + 1, "existence changes do not require reparsing stable paths")
        let agent = updatedSession(touched: [a + "/新增.swift"], command: "codex")
        let historyBefore = calls(a, operation: "log")
        model.enqueueForProbe(.sessionChanged(agent)); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a, operation: "log") > historyBefore }),
              "clean agent-touched file loads committed history")
        ProbeSupport.settle(1)
        check(model.changes(for: agent).contains(where: { $0.path == "新增.swift" && $0.status == .committed }),
              "committed history remains visible")
        let historyLoaded = calls(a, operation: "log"), beforeWrite = calls(a)
        for _ in 0..<50 { model.enqueueForProbe(.gitChanged(paths: [a])) }
        model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a) > beforeWrite }), "file writes still update status")
        ProbeSupport.settle(1)
        check(calls(a, operation: "log") == historyLoaded, "unchanged HEAD reuses history across fifty file events")
        do { try String(repeating: "b", count: 40).write(to: root.appendingPathComponent("head"), atomically: true, encoding: .utf8) }
        catch { check(false, "write new HEAD fixture"); return false }
        let failure = root.appendingPathComponent("fail-log")
        FileManager.default.createFile(atPath: failure.path, contents: Data())
        model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a, operation: "log") > historyLoaded }), "new HEAD requests history")
        ProbeSupport.settle(1)
        check(model.changes(for: agent).contains(where: { $0.status == .committed }), "failed history query retains the last visible result")
        try? FileManager.default.removeItem(at: failure)
        let failedCalls = calls(a, operation: "log")
        model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a, operation: "log") > failedCalls }), "failed history is retried even with unchanged HEAD")
        ProbeSupport.settle(1)
        let beforeRemote = calls()
        model.enqueueForProbe(.gitChanged(paths: [a]), from: .init(name: "another-machine", socket: "/absent"))
        model.flushEventsForProbe(); ProbeSupport.settle(1)
        check(calls() == beforeRemote, "same path on another machine does not invalidate local Git")
        let hold = root.appendingPathComponent("hold")
        FileManager.default.createFile(atPath: hold.path, contents: Data())
        let beforeHeld = calls(a)
        model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { FileManager.default.fileExists(atPath: root.appendingPathComponent("held").path) }), "refresh can be held in flight")
        model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
        try? FileManager.default.removeItem(at: hold)
        check(ProbeSupport.waitFor(timeout: 4, { calls(a) >= beforeHeld + 2 }), "event during a query is retained for the next batch")
        let old = root.appendingPathComponent("old-core")
        FileManager.default.createFile(atPath: old.path, contents: Data())
        let beforeOld = calls(a)
        model.enqueueForProbe(.gitChanged(paths: [a])); model.flushEventsForProbe()
        check(ProbeSupport.waitFor(timeout: 4, { calls(a) > beforeOld }), "unsupported watch request still permits Git reads")
        model.enqueueForProbe(.sessionRemoved("a")); model.flushEventsForProbe()
        check(model.changeSourceCacheCount == 1, "removing a session drops its derived input cache")
        model.stop(); let stopped = calls()
        ProbeSupport.settle(1)
        check(calls() == stopped, "stopping workspace cancels pending refreshes")
        check(model.changeSourceCacheCount == 0, "stopping workspace releases derived source inputs")
        print("METRIC gitrefresh idleGitCalls=\(idleCalls) burstEvents=50 burstGitCalls=\(burstCalls)")
        return ok
    }
}
