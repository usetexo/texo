import TexoCore
import Foundation

/// The original AgentTools object remains the sole UserDefaults authority.
/// No installer/check is started by this adapter and no preference file is added.
@MainActor final class NativeAgentToolPreferences {
    private let resolve: @MainActor (String?) -> AgentTools
    private var receipts: [String: (fingerprint: String, reply: [String: Any])] = [:]
    private static let ids = AgentToolStatus.order
    init(resolve: @escaping @MainActor (String?) -> AgentTools = { AgentTools.forRemote($0) }) { self.resolve = resolve }

    func handle(client: String, window: String, document: String, command: [String: Any]) throws -> [String: Any] {
        guard UUID(uuidString: client) != nil, !window.isEmpty, window.utf8.count <= 128,
              UUID(uuidString: document) != nil, let action = command["action"] as? String,
              let machine = command["machine"] as? String, machine.utf8.count <= 80,
              machine.range(of: "^[a-z0-9][a-z0-9-]*$", options: .regularExpression) != nil else { throw CocoaError(.coderInvalidValue) }
        let tools = resolve(machine == "local" ? nil : machine)
        guard tools.preferencesAvailable else { throw CocoaError(.fileReadUnknown) }
        func snapshot() -> [String: Any] {
            ["version": 1, "machine": machine, "dismissed": tools.dismissed.filter { Self.ids.contains($0.key) }]
        }
        if action == "read", Set(command.keys) == ["action", "machine"] { return snapshot() }
        guard let request = command["requestID"] as? String, UUID(uuidString: request) != nil else { throw CocoaError(.coderInvalidValue) }
        let key = client + "/" + request
        if action == "query", Set(command.keys) == ["action", "machine", "requestID"] {
            guard let receipt = receipts[key], receipt.reply["machine"] as? String == machine else {
                var result = snapshot(); result["operation"] = ["requestID": request, "outcome": "unknown"]; return result
            }
            var result = snapshot(); result["operation"] = receipt.reply["operation"]; return result
        }
        guard action == "dismiss", Set(command.keys) == ["action", "machine", "requestID", "tool", "version"],
              let tool = command["tool"] as? String, Self.ids.contains(tool),
              let version = command["version"] as? String, !version.isEmpty, version.utf8.count <= 256,
              !version.contains("\0") else { throw CocoaError(.coderInvalidValue) }
        let fingerprint = String(data: try JSONSerialization.data(withJSONObject: [machine, tool, version], options: .sortedKeys), encoding: .utf8)!
        if let receipt = receipts[key] {
            guard receipt.fingerprint == fingerprint else { throw CocoaError(.coderInvalidValue) }
            var result = snapshot(); result["operation"] = receipt.reply["operation"]; return result
        }
        guard receipts.count < 4096 else { throw CocoaError(.fileWriteUnknown) }
        guard tools.dismissVersion(tool, version: version) else { throw CocoaError(.fileWriteUnknown) }
        var result = snapshot(); result["operation"] = ["requestID": request, "outcome": "applied"]
        receipts[key] = (fingerprint, result)
        return result
    }
}
