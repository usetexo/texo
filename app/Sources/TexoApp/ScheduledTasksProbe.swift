import AppKit
import TexoCore
import SwiftUI
import SQLite3

/// Isolated ledger, real CLI, native settings/editor rendering. Never installs a timer or runs a paid task.
enum ScheduledTasksProbe {
    @MainActor static func run() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "✓" : "✗") \(label)"); ok = ok && value
        }
        let scratch = ProbeSupport.probeScratch("schedules")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let previous = ProcessInfo.processInfo.environment["TEXO_HOME"]
        setenv("TEXO_HOME", scratch.path, 1)
        defer {
            if let previous { setenv("TEXO_HOME", previous, 1) } else { unsetenv("TEXO_HOME") }
            try? FileManager.default.removeItem(at: scratch)
        }
        func wait(_ action: @escaping @MainActor () async -> Void) {
            var done = false
            Task { await action(); done = true }
            let deadline = Date().addingTimeInterval(15)
            while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            check(done, "operation finishes within bound")
        }
        SidebarLayoutStore.save(SidebarLayout(), to: scratch.appendingPathComponent("layout.json"))
        WorkspacesStore.save(Workspaces(), to: scratch.appendingPathComponent("workspaces.json"))
        let workspaceModel = WorkspaceModel()
        let vm = workspaceModel.scheduledTasksPresentation
        wait { await vm.refresh() }
        check(vm.loaded && vm.rows.isEmpty && vm.errors.isEmpty, "empty ledger and absent timer load successfully \(vm.errors)")
        let emptyManager = ScheduledTasksWindow.show(model: workspaceModel, from: workspaceModel.activeWindow)
        let emptyFrame = emptyManager.frame.size
        check(emptyFrame.width >= emptyManager.minSize.width && emptyFrame.height >= emptyManager.minSize.height,
            "empty ledger still opens a usable window \(emptyFrame) min=\(emptyManager.minSize)")
        let emptyContent = emptyManager.contentView?.bounds.size ?? .zero
        check(emptyContent.height >= emptyManager.contentMinSize.height,
            "empty ledger content fills the window \(emptyContent)")
        capture(emptyManager.contentView, name: "manager-empty")
        emptyManager.close()
        var draft = ScheduleDraft(cwd: scratch.path, workspace: "")
        draft.title = "项目进展日报"; draft.prompt = "查看最近的提交，整理进展、风险和下一步。"; draft.disabled = true
        vm.draft = draft
        wait {
            async let first: Void = vm.save()
            async let second: Void = vm.save()
            _ = await (first, second)
        }
        check(vm.draft == nil && vm.rows.count == 1 && !vm.rows[0].enabled, "new disabled task appears without success overlay \(vm.rows.count) \(vm.errors)")
        guard let first = vm.rows.first else { return false }
        var edit = first.draft; edit.title = "项目进展日报 · 已编辑"
        edit.frequency = .every; edit.interval = "2"; edit.intervalUnit = "h"
        vm.draft = edit
        wait { await vm.save() }
        check(vm.rows.first?.id == first.id && vm.rows.first?.title == edit.title, "editing preserves id and updates the existing row")
        var agentEdit = edit; agentEdit.agent = .claude
        vm.draft = agentEdit
        wait { await vm.save() }
        check(vm.rows.first?.draft.agent == .claude && vm.draft == nil,
            "chosen agent is stored and read back \(vm.errors)")
        var rejected = false
        wait {
            do {
                _ = try await ScheduleClient(binary: Bundle.main.executableURL!.deletingLastPathComponent()
                    .appendingPathComponent("texo"), root: scratch.path)
                    .call(["add", "--title", "拼错", "--prompt", "p", "--cwd", scratch.path,
                           "--every", "5m", "--agent", "claud", "--json"])
            } catch { rejected = true }
        }
        check(rejected && vm.rows.count == 1, "an unknown agent name is rejected instead of silently falling back")
        vm.draft = edit
        wait { await vm.save() }
        check(vm.rows.first?.draft.agent == .ctxAgent, "switching back to the builtin agent is stored too")
        if let row = vm.rows.first {
            wait { await vm.setEnabled(row, true) }
            check(vm.rows.first?.enabled == true && vm.rows.first?.next != "—", "enable shows next run")
            wait { await vm.setEnabled(vm.rows[0], false) }
            check(vm.rows.first?.enabled == false && vm.rows.first?.next == "—", "disable hides next run")
        }
        var invalid = edit; invalid.cwd = scratch.appendingPathComponent("missing-directory").path
        vm.draft = invalid
        wait { await vm.save() }
        check(vm.draft == invalid && vm.errors["save:\(invalid.id)"] != nil, "failed save retains draft and scoped error")
        vm.draft = edit
        wait { await vm.save() }
        check(vm.draft == nil && vm.errors["save:\(edit.id)"] == nil, "successful retry clears only save error")
        vm.openSession(first.id) { _ in false }
        check(vm.errors.isEmpty, "task without a session does not invent open error")
        // Seed a historical run without launching a broker, agent, or paid request.
        do {
            try seedHistoricalRun(root:scratch,id:first.id)
            check(true,"historical run fixture commits to the active SQLite ledger")
        } catch {check(false,"historical run fixture commits to the active SQLite ledger: \(error)")}
        wait { await vm.refresh() }
        var opened: String?
        vm.openSession(first.id) { opened = $0; return false }
        check(opened == "probe-session" && vm.errors["task:\(first.id):open"] != nil, "last session uses exact id and failure stays scoped")
        wait { await vm.refresh() }
        check(vm.errors["task:\(first.id):open"] != nil, "unrelated refresh does not clear an unresolved open failure")
        vm.openSession(first.id) { _ in true }
        check(vm.errors["task:\(first.id):open"] == nil, "opening successfully clears its own failure")
        check(!vm.timerActive, "isolated timer remains uninstalled")
        check(SettingsPage(rawValue: "schedules") == nil, "settings no longer has a one-button schedules page (Go menu and ⌘K open the manager)")

        func shot(_ host: NSView, width: CGFloat, height: CGFloat, name: String) {
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4)); host.layoutSubtreeIfNeeded()
            let base = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-schedules.png"
            let path = URL(fileURLWithPath: base).deletingPathExtension().path + "-\(name).png"
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path)); print("Screenshot \(path)")
                } else { check(false, "encode native screenshot") }
            } else { check(false, "capture native screenshot") }
            window.orderOut(nil)
        }
        func capture(_ view: NSView?, name: String) {
            guard let view, view.bounds.width > 1, view.bounds.height > 1 else {
                check(false, "\(name) has a drawable content view"); return
            }
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4)); view.layoutSubtreeIfNeeded()
            let base = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-schedules.png"
            let path = URL(fileURLWithPath: base).deletingPathExtension().path + "-\(name).png"
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                check(false, "capture \(name)"); return
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { check(false, "encode \(name)"); return }
            try? data.write(to: URL(fileURLWithPath: path)); print("Screenshot \(path)")
        }
        let source = workspaceModel.activeWindow
        let manager = ScheduledTasksWindow.show(model: workspaceModel, from: source)
        check(manager.title == L10n.tr("Scheduled Tasks") && manager.contentViewController != nil, "sidebar action opens task manager directly")
        let repeated = ScheduledTasksWindow.show(model: workspaceModel, from: source)
        check(manager === repeated, "repeated action reuses the manager window")
        check(manager.frame.size == emptyFrame,
            "task rows keep the window at the empty-ledger size \(manager.frame.size)")
        let context = ScheduledTasksContextViewModel(model: workspaceModel, source: source)
        check(context.snapshot.workspace == workspaceModel.workspaceID(of: source), "manager default workspace comes from the source window")
        shot(ScheduledTasksViewController(model: workspaceModel, context: context, presentation: vm).view,
            width: 620, height: 680, name: "manager")
        shot(NSHostingView(rootView: SidebarView(model: workspaceModel).environment(\.windowState, source)),
            width: 260, height: 660, name: "sidebar")
        manager.close()
        check(manager.contentViewController == nil, "closing detaches the polling page")
        vm.draft = edit
        let reopened = ScheduledTasksWindow.show(model: workspaceModel, from: source)
        check(reopened === manager && vm.draft == edit, "reopen retains the existing draft")
        check(reopened.frame.size == emptyFrame && (reopened.contentView?.bounds.size ?? .zero).height
            >= reopened.contentMinSize.height, "reopening keeps the window at its usable size \(reopened.frame.size)")
        // Close while editing, then allow SwiftUI's sheet lifecycle callbacks to settle.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        manager.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(vm.draft == edit, "closing the manager preserves an unfinished draft")
        vm.draft = edit
        let editor = ScheduleEditorController(presentation: vm, workspaces: [], initialDraft: edit)
        func showsApprovalNote(for agent: ScheduleAgent, in view: NSView) -> Bool {
            let note = L10n.tr("%@ runs the task using its own approval settings. An unattended task may pause for confirmation.", agent.label)
            if let label = view as? NSTextField, label.stringValue == note { return true }
            return view.subviews.contains { showsApprovalNote(for: agent, in: $0) }
        }
        shot(editor.view, width: 540, height: 700, name: "editor")
        var external = edit; external.agent = .claudeApp
        vm.draft = external
        check(ProbeSupport.waitFor { showsApprovalNote(for: .claudeApp, in: editor.view) }, "Claude shows its own approval settings")
        shot(editor.view, width: 540, height: 700, name: "editor-claude")
        external.reuseLoop = true
        external.agent = .claudeTmuxApp
        vm.draft = external
        check(external.validation() == nil && ProbeSupport.waitFor { showsApprovalNote(for: .claudeTmuxApp, in: editor.view) },
              "a valid Claude loop shows its own approval settings")
        vm.draft = edit
        check(ProbeSupport.waitFor { !showsApprovalNote(for: .claudeTmuxApp, in: editor.view) }, "switching away updates the approval note")
        vm.draft = nil
        wait { await vm.remove(first.id) }
        check(vm.rows.isEmpty, "delete removes only the plan")
        let failed = ScheduledTasksViewModel(model: ScheduledTasksModel(client: ScheduleClient(binary: URL(fileURLWithPath: "/usr/bin/false"), root: scratch.path)))
        wait { await failed.refresh() }
        check(!failed.loaded && failed.errors["load"] != nil && failed.errors["timer:status"] != nil, "independent failures stay in their own status sources")
        check(vm.errors.isEmpty, "failure in another model leaves this page healthy")
        return ok
    }
    /// Mutates only the private probe ledger; never launches an executable task.
    private static func seedHistoricalRun(root:URL,id:String) throws {
        enum FixtureError:Error {case database,record}
        var pointer:OpaquePointer?
        guard sqlite3_open_v2(root.appendingPathComponent("schedules.sqlite3").path,&pointer,SQLITE_OPEN_READWRITE,nil)==SQLITE_OK,let db=pointer else {
            if let pointer {sqlite3_close_v2(pointer)};throw FixtureError.database
        }
        defer {sqlite3_close_v2(db)}
        sqlite3_busy_timeout(db,5_000)
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        func statement<T>(_ sql:String,_ body:(OpaquePointer)throws->T) throws ->T {
            var value:OpaquePointer?
            guard sqlite3_prepare_v2(db,sql,-1,&value,nil)==SQLITE_OK,let value else {throw FixtureError.database}
            defer {sqlite3_finalize(value)}
            return try body(value)
        }
        guard sqlite3_exec(db,"BEGIN IMMEDIATE",nil,nil,nil)==SQLITE_OK else {throw FixtureError.database}
        do {
            let bytes:Data=try statement("SELECT body FROM records WHERE collection='tasks' AND key=?1") {statement in
                guard id.withCString({sqlite3_bind_text(statement,1,$0,-1,transient)})==SQLITE_OK,
                      sqlite3_step(statement)==SQLITE_ROW,let body=sqlite3_column_blob(statement,0) else {throw FixtureError.record}
                return Data(bytes:body,count:Int(sqlite3_column_bytes(statement,0)))
            }
            guard var task=try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else {throw FixtureError.record}
            task["last"]=["at_ms":1_800_000_000_000,"session":"probe-session","status":"started","late_ms":0]
            let changed=try JSONSerialization.data(withJSONObject:task,options:.sortedKeys)
            try statement("UPDATE records SET body=?1 WHERE collection='tasks' AND key=?2") {statement in
                guard changed.withUnsafeBytes({sqlite3_bind_blob(statement,1,$0.baseAddress,Int32($0.count),transient)})==SQLITE_OK,
                      id.withCString({sqlite3_bind_text(statement,2,$0,-1,transient)})==SQLITE_OK,
                      sqlite3_step(statement)==SQLITE_DONE,sqlite3_changes(db)==1 else {throw FixtureError.record}
            }
            guard sqlite3_exec(db,"COMMIT",nil,nil,nil)==SQLITE_OK else {throw FixtureError.database}
        } catch {sqlite3_exec(db,"ROLLBACK",nil,nil,nil);throw error}
    }

}
