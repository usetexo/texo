import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized)
struct SidebarTabOptimisticTests {
    @Test("shell tab 的原生行状态说明保留状态、目录和远端机器")
    func shellStatusDescription() throws {
        for (state, code, expected) in [("idle", 0, "Waiting for Input"), ("busy", 0, "Running"), ("exited", 2, "Exited (2)")] {
            let shell = try #require(ProbeSupport.fakeSession(id: "shell", socket: "/tmp/absent-shell.sock", pid: 0,
                                                            kind: .terminal, state: state, code: Int32(code)))
            #expect(SidebarNativeRowView.stateDescription(shell, bits: .empty, machineLabel: "远端") == "On 远端 · \(expected) · /tmp")
            var bits = SidebarRowSnapshot.SessionBits.empty
            bits.restarting = true
            #expect(SidebarNativeRowView.stateDescription(shell, bits: bits, machineLabel: nil) == "Reopening · /tmp")
        }
    }

    @Test("SessionOperationFeedback 乐观隐藏、改名和清除改动可独立生效并按令牌回滚")
    func optimisticFeedbackTokensAndRollback() async throws {
        let model = WorkspaceModel(initialWorkspaces: {
            Workspaces(list: [Workspace(id: "ws", name: "工作区", members: ["tab-1"])])
        })
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true

        var raw = try #require(ProbeSupport.fakeSession(
            id: "tab-1",
            socket: "/tmp/nonexistent-optimistic.sock",
            pid: 0,
            kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/tmp"),
            state: "idle",
            code: 0
        ))
        raw.touched = ["/tmp/file.swift"]
        model.ingestForProbe([raw])

        let window = WindowState(workspaceID: "ws")
        model.register(window)
        defer { model.unregister(window) }
        let sidebar = SidebarListViewModel(model: model, window: window)

        func rowSession() async -> Session? {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            for entry in sidebar.snapshot.entries {
                if case let .row(snap) = entry, case let .session(s) = snap.row.node, s.id == "tab-1" {
                    return s
                }
            }
            return nil
        }

        #expect(await rowSession()?.displayName == raw.displayName)
        #expect(await rowSession()?.touched == ["/tmp/file.swift"])

        let firstToken = model.sessionOperationFeedback.beginRename(sessionID: "tab-1", override: .manual("旧乐观名"))
        #expect(await rowSession()?.displayName == "旧乐观名")
        let secondToken = model.sessionOperationFeedback.beginRename(sessionID: "tab-1", override: .manual("新乐观名"))
        model.sessionOperationFeedback.finishRename(sessionID: "tab-1", token: firstToken)
        #expect(await rowSession()?.displayName == "新乐观名")
        #expect(model.session(withID: "tab-1")?.renamed == false)
        model.sessionOperationFeedback.finishRename(sessionID: "tab-1", token: secondToken)
        #expect(await rowSession()?.displayName == raw.displayName)

        let clearToken = try #require(model.sessionOperationFeedback.beginClearTouched(sessionID: "tab-1"))
        #expect(await rowSession()?.touched.isEmpty == true)
        #expect(model.session(withID: "tab-1")?.touched == ["/tmp/file.swift"])
        model.sessionOperationFeedback.finishClearTouched(sessionID: "tab-1", token: clearToken)
        #expect(await rowSession()?.touched == ["/tmp/file.swift"])

        let hideID = try #require(model.sessionOperationFeedback.begin(in: "ws", sessionID: "tab-1", hidesSession: true))
        #expect(await rowSession() == nil)
        #expect(model.session(withID: "tab-1") != nil)
        model.sessionOperationFeedback.finish(hideID)
        #expect(await rowSession()?.id == "tab-1")
    }

    @Test("未连接来源时归档、改名、清除改动在失败后立即恢复 UI 并给出提示")
    func disconnectedFailureRestoresUIAndReportsBanner() async throws {
        let model = WorkspaceModel(initialWorkspaces: {
            Workspaces(list: [Workspace(id: "ws", name: "工作区", members: ["local-tab"])])
        })
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true

        var session = try #require(ProbeSupport.fakeSession(
            id: "local-tab",
            socket: "/tmp/nonexistent-local.sock",
            pid: 0,
            kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/tmp"),
            state: "exited",
            code: 0
        ))
        session.touched = ["/tmp/a.swift"]
        model.ingestForProbe([session])

        let window = WindowState(workspaceID: "ws")
        model.register(window)
        defer { model.unregister(window) }
        let sidebar = SidebarListViewModel(model: model, window: window)

        let archivedOK = await model.setArchived(true, session: "local-tab")
        #expect(!archivedOK)
        #expect(model.isSessionPresented("local-tab"))
        #expect(sidebar.snapshot.rows.contains { $0.id == "s:local-tab" })
        #expect(model.banner?.contains("Archive failed") == true)

        await model.rename(session: "local-tab", to: "未连接改名")
        #expect(model.presentedSession(try #require(model.session(withID: "local-tab"))).displayName == session.displayName)
        #expect(model.banner?.contains("Rename failed") == true)
    }
}
