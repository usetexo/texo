import Foundation

/// Composition adapter for the existing native browser. The session ViewModel never owns a WebPane.
@MainActor
final class AgentBrowserHost: AgentBrowserHosting {
    private let browser: AgentBrowser
    var isAvailable: Bool { WebEngine.agentChromiumBundled }
    var hostID: String {
        get { browser.hostID }
        set { browser.hostID = newValue }
    }
    var reply: (([String: Any]) -> Void)? {
        get { browser.reply }
        set { browser.reply = newValue }
    }

    init(session: String, present: @escaping (AgentBrowser) -> Bool) {
        browser = AgentBrowser(session: session)
        browser.present = present
    }
    var tabIDs: [String] { browser.tabs.map(\.id) }
    func closeTabs(_ ids: [String]) {
        // Close the active tab last so we do not present each remaining page in turn.
        let active = browser.selectedTabID
        for id in ids where id != active { browser.closeTab(id) }
        if let active, ids.contains(active) { browser.closeTab(active) }
    }
    func show() { browser.show() }
    func receive(_ event: [String: Any]) { browser.receive(event) }
    func cancel() { browser.cancel() }
    func connectionLost() {
        if browser.pane != nil { browser.interrupt("连接已断开") }
        else { browser.cancel() }
    }
    func dispose() { browser.dispose() }
}
