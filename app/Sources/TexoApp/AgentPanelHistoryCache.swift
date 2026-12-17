import TexoCore
import Foundation

// The persisted format is shared with normal load/install; this reader never
// constructs an AgentStreamModel or binds drafts, files, transports or controls.
extension AgentStreamModel {
    struct CachedPanel: Codable, Sendable {
        var version = 1
        var messages: [AgentStreamMessage]
        var busy: Bool
        var panelCapabilities: AgentPanelCapabilities?
        var panelActivity: AgentPanelActivity?
        var configurationReady: Bool
        var ctxAgentConfiguration: CtxAgentConfigurationInfo?
        var pendingApproval: AgentStreamApproval?
        var pendingUserInput: AgentStreamUserInput?
        var asyncUserInputs: [AgentStreamUserInput]?
        var asyncInputSeqs: [String: UInt64]?
        var error: String?
        var workspaceTrustErrorID: String? = nil
        var modelName: String?
        var cwd: String?
        var models: [PanelModelOption]
        var supportsModelRefresh: Bool?
        var modelCatalogLoading: Bool?
        var modelCatalogMessage: String?
        var selectedModel: String?
        var selectedEffort: String?
        var effortCosts: [String: Double]
        var effortNotes: [String: String]
        var supportsFiles: Bool?
        var supportsImages: Bool
        var supportsModelSelect: Bool
        var supportsUserInput: Bool
        var supportsPermissionMode: Bool
        var supportsSteer: Bool
        var supportsSessionApproval: Bool
        var agentName: String?
        var backgroundTasks: [AgentBackgroundTask]?
        var supportsBackgroundTasks: Bool?
        var taskRuntimeEpoch:String?
        var taskControlProvider:String?
        var availableCommands: [AgentSlashCommand]? = nil
        var permissionModes: [PanelPermissionMode]
        var selectedPermissionMode: String?
        var usage: AgentUsage
        var stateSeqs: [StateTrack: UInt64]
        var toolSeqs: [String: UInt64]
        var assistantID: UInt64?
        var assistantItems: [String: UInt64]
        var toolIndex: [String: UInt64]
        var syncEpoch: String?
        var syncSequence: UInt64
        var historyBefore: UInt64?
        var cancelledTurns: Set<UInt64>?
        var promptInstance: String?
        var sessionRecoverySequence: UInt64? = nil
        var turnRecoverySequence: UInt64? = nil
        var turnStartSequence: UInt64? = nil
        var configurationRecoverySequence: UInt64? = nil
    }

    static func historyMessages(_ value: CachedPanel) -> ([AgentStreamMessage], Set<UInt64>) {
        var cancelled = value.cancelledTurns ?? []
        let messages = value.messages.map { claudeNotification($0, agent: value.agentName) }
            .map { value.agentName == "codex" ? AgentTranscriptModel.legacyBrowserActivity($0) : $0 }
            .filter { message in
            if value.agentName == "claude", message.role == .error, message.text == ClaudeTerminalActivity.pageChangedMessage { return false }
            if message.role == .notice, legacySessionDiscoveryNotices.contains(message.text) { return false }
            guard message.role == .notice, legacyCancelNotices.contains(message.text) else { return true }
            cancelled.insert(message.id)
            return false
        }
        return (messages, cancelled)
    }

    struct LocalPanelHistory: Sendable {
        let state: String
        let messages: [AgentStreamMessage]
        let epoch: String?
        let sequence: UInt64?
        let before: UInt64?
    }
    static func localPanelHistory(identity: String) async -> LocalPanelHistory {
        await Task.detached(priority: .utility) {
            do {
                let store = AgentPanelCacheStore(),file = store.url(identity: identity)
                guard (try? BrowserVaultOwnership.checkPaths(root:store.directory.deletingLastPathComponent().path,
                    children:["panel-cache","panel-cache/"+file.lastPathComponent])) != nil else {
                    return LocalPanelHistory(state:"unavailable",messages:[],epoch:nil,sequence:nil,before:nil)
                }
                guard let data = try LocalHistoryFile.read(file, limit: 4 * 1024 * 1024) else {
                    return LocalPanelHistory(state: "missing", messages: [], epoch: nil, sequence: nil, before: nil)
                }
                let value = try JSONDecoder().decode(CachedPanel.self, from: data)
                guard value.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
                let messages = await historyMessages(value).0
                return LocalPanelHistory(state: value.historyBefore == nil ? "cached" : "partial", messages: messages,
                    epoch: value.syncEpoch, sequence: value.syncSequence, before: value.historyBefore)
            } catch LocalHistoryFile.Failure.tooLarge {
                return LocalPanelHistory(state: "too-large", messages: [], epoch: nil, sequence: nil, before: nil)
            } catch LocalHistoryFile.Failure.unavailable {
                return LocalPanelHistory(state: "unavailable", messages: [], epoch: nil, sequence: nil, before: nil)
            } catch LocalHistoryFile.Failure.changed {
                return LocalPanelHistory(state: "changed", messages: [], epoch: nil, sequence: nil, before: nil)
            } catch {
                return LocalPanelHistory(state: "corrupt", messages: [], epoch: nil, sequence: nil, before: nil)
            }
        }.value
    }
}
