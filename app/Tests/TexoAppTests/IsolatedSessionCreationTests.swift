import AppKit
import Combine
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope(), WorkspaceStoreTestScope())
struct IsolatedSessionCreationTests {
    @Test func pendingDraftSurvivesIsolationFailure() async throws {
        let model = WorkspaceModel()
        defer { model.stop() }
        // No Core: the compatibility path will fail when Git checks this missing directory.
        let missing = Paths.root() + "/missing"
        var visible: [String] = []
        let observation = model.$pendingSessionTabs.dropFirst().sink { tabs in
            guard let tab = tabs.values.first else { return }
            visible.append(tab.id)
            #expect(tab.acceptsDraft && !tab.hasFailed)
            tab.composer.draft = "draft during preparation"
        }
        defer { observation.cancel() }
        await model.newSession(in: nil, program: .ctxAgent, cwd: missing, isolate: true)
        let tab = try #require(model.pendingSessionTabs.values.first)
        #expect(visible == [tab.id])
        #expect(tab.hasFailed)
        #expect(tab.composer.draft == "draft during preparation")
        #expect(model.activeWindow.selection == tab.id)
        #expect(model.sessions.isEmpty)
        model.closePendingTab(tab.id)
        #expect(model.pendingSessionTabs.isEmpty)
        #expect(model.activeWindow.selection != tab.id)
    }
}
