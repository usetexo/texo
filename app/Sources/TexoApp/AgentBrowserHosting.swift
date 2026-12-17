import Foundation

/// Browser capability consumed by the chat ViewModel; native panes stay behind the coordinator.
@MainActor
protocol AgentBrowserHosting: AnyObject {
    var isAvailable: Bool { get }
    var hostID: String { get set }
    var reply: (([String: Any]) -> Void)? { get set }
    var tabIDs: [String] { get }
    func closeTabs(_ ids: [String])
    func show()
    func receive(_ event: [String: Any])
    func cancel()
    func connectionLost()
    func dispose()
}
