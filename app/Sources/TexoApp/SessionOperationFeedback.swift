import Combine
import Foundation

/// Transient interaction state only. Broker sessions and workspace placement remain authoritative.
/// Only optimistic presentation changes are published. Pending operations have no progress UI.
@MainActor
final class SessionOperationFeedback: ObservableObject {
    enum TitleOverride: Equatable {
        case manual(String)
        case automatic
    }

    struct SessionOverrides: Equatable {
        var titles: [String: TitleOverride] = [:]
        var clearedTouched: Set<String> = []
        var isEmpty: Bool { titles.isEmpty && clearedTouched.isEmpty }
    }

    struct Item: Identifiable, Equatable {
        let id: UUID
        let sessionID: String?
    }

    private(set) var workspaces: [String: [Item]] = [:]
    /// UI-only removal while the broker request is pending. Never persisted or synced.
    @Published private(set) var hiddenSessionIDs: Set<String> = []
    /// UI-only field overrides while rename / clear-touched requests are pending.
    @Published private(set) var sessionOverrides = SessionOverrides()
    let presentationChanges = PassthroughSubject<Void, Never>()
    private var titleTokens: [String: UUID] = [:]
    private var clearedTouchedTokens: [String: UUID] = [:]

    func isPending(_ sessionID: String) -> Bool {
        workspaces.values.contains { $0.contains { $0.sessionID == sessionID } }
    }

    @discardableResult
    func begin(in workspace: String, sessionID: String? = nil, hidesSession: Bool = false) -> UUID? {
        if let sessionID, isPending(sessionID) {
            return nil
        }
        let id = UUID()
        workspaces[workspace, default: []].append(Item(id: id, sessionID: sessionID))
        if hidesSession, let sessionID, hiddenSessionIDs.insert(sessionID).inserted {
            presentationChanges.send()
        }
        return id
    }

    func finish(_ id: UUID) {
        guard let workspace = workspaces.first(where: { $0.value.contains { $0.id == id } })?.key else { return }
        let sessionID = workspaces[workspace]?.first { $0.id == id }?.sessionID
        workspaces[workspace]?.removeAll { $0.id == id }
        if workspaces[workspace]?.isEmpty == true { workspaces.removeValue(forKey: workspace) }
        if let sessionID, hiddenSessionIDs.remove(sessionID) != nil {
            presentationChanges.send()
        }
    }

    func beginRename(sessionID: String, override: TitleOverride) -> UUID {
        let token = UUID()
        titleTokens[sessionID] = token
        if sessionOverrides.titles[sessionID] != override {
            sessionOverrides.titles[sessionID] = override
            presentationChanges.send()
        }
        return token
    }

    func isCurrentRename(sessionID: String, token: UUID) -> Bool {
        titleTokens[sessionID] == token
    }

    func finishRename(sessionID: String, token: UUID) {
        guard titleTokens[sessionID] == token else { return }
        titleTokens.removeValue(forKey: sessionID)
        if sessionOverrides.titles.removeValue(forKey: sessionID) != nil {
            presentationChanges.send()
        }
    }

    func beginClearTouched(sessionID: String) -> UUID? {
        guard clearedTouchedTokens[sessionID] == nil else { return nil }
        let token = UUID()
        clearedTouchedTokens[sessionID] = token
        if sessionOverrides.clearedTouched.insert(sessionID).inserted {
            presentationChanges.send()
        }
        return token
    }

    func finishClearTouched(sessionID: String, token: UUID) {
        guard clearedTouchedTokens[sessionID] == token else { return }
        clearedTouchedTokens.removeValue(forKey: sessionID)
        if sessionOverrides.clearedTouched.remove(sessionID) != nil {
            presentationChanges.send()
        }
    }
}
