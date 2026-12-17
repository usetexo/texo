import AppKit
import Foundation

/// Notifications belong only to a local execution host. Remote sessions observe
/// their own kernel clocks; a sleeping viewer must not suspend a remote agent.
final class AgentHostPowerObserver {
    private var tokens: [NSObjectProtocol] = []
    init(_ callback: @escaping @Sendable (Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        tokens = [center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in callback(true) },
                  center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in callback(false) }]
    }
    deinit { for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) } }
}

