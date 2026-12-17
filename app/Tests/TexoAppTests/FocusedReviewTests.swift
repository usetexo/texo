import AppKit
import TexoCore
import Testing
@testable import TexoApp

// Exercise focus changes without activating a window on the user's desktop.
private final class ReviewWindow: NSWindow {
    var focused = true
    override var isKeyWindow: Bool { focused }
}

@MainActor
@Suite(.serialized, AppKitTestScope())
struct FocusedReviewTests {
    @Test func returningToTranscriptAcknowledgesOnlyVisibleReviewReminders() async throws {
        _ = NSApplication.shared
        let nsWindow = ReviewWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        let owner = UUID()
        let model = WorkspaceModel()
        let window = model.activeWindow
        let host = model.windowCoordinator.host(for: window)
        host.bindWindow(nsWindow, owner: owner)
        defer { host.unbindWindow(owner: owner); model.stop() }

        let review = try #require(ProbeSupport.fakeSession(id: "review", socket: "/tmp/no-host-review",
            pid: 1, kind: .file, state: "waiting", why: SessionState.stoppedReason))
        let approval = try #require(ProbeSupport.fakeSession(id: "action", socket: "/tmp/no-host-action",
            pid: 1, kind: .file, state: "waiting", why: "需要批准"))
        var layout = SidebarLayout()
        layout.rightPane = approval.id
        model.workspaces = Workspaces(list: [
            Workspace(id: "review-ws", name: "Review", layout: layout, members: [review.id, approval.id]),
            Workspace(id: "other-ws", name: "Other"),
        ])
        window.workspaceID = "review-ws"
        model.ingestForProbe([review, approval])
        model.select(DragPayload.session(review.id).text, in: window)
        var receipts: [String] = []
        model.sendSessionAcknowledgement = { receipts.append($0) }

        model.focusColumn(.right, in: window)
        #expect(receipts.isEmpty)
        model.focusColumn(.left, in: window)
        #expect(receipts == [review.id])
        receipts.removeAll()

        let task = try #require(AgentBackgroundTask(["id": "child", "state": "idle"]))
        model.openSubagent(task, of: review.id, in: window)
        #expect(receipts.isEmpty)
        model.closeSubagent()
        #expect(receipts == [review.id])
        receipts.removeAll()

        model.openChange(FileChange(path: "fixture.txt", status: .modified), of: review.id)
        #expect(model.openedChange?.session == review.id && receipts.isEmpty)
        model.closeChange()
        #expect(receipts == [review.id])
        receipts.removeAll()

        model.switchTo(workspace: "other-ws", in: window)
        #expect(receipts.isEmpty)
        model.switchTo(workspace: "review-ws", in: window)
        #expect(receipts == [review.id])
        receipts.removeAll()

        // A detail open on the other column does not cover this transcript.
        model.openSubagent(task, of: approval.id, in: window)
        model.focusColumn(.left, in: window)
        #expect(receipts == [review.id])
        receipts.removeAll()
        model.closeSubagent()
        #expect(receipts.isEmpty)

        nsWindow.focused = false
        model.focusColumn(.right, in: window)
        model.focusColumn(.left, in: window)
        #expect(receipts.isEmpty)

        // Finish the writes from switching workspaces before the next test claims the store.
        #expect(await model.flushWorkspaceWrites())
    }
}
