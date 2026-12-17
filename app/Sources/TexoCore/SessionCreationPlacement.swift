import Foundation

/// Initial placement travels with the durable session record, before its first broadcast.
/// Shared workspace operations remain authoritative after adoption or a later move.
public struct SessionCreationPlacement: Codable, Equatable, Sendable {
    static let environmentKey = "TEXO_CREATION_PLACEMENT"
    public var workspace: String
    public var folder: String?

    public init(workspace: String, folder: String? = nil) {
        self.workspace = workspace
        self.folder = folder
    }

    static func read(from environment: [[String]]) -> Self? {
        guard let text = environment.last(where: { $0.count == 2 && $0[0] == environmentKey })?[1],
              let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              !value.workspace.isEmpty else { return nil }
        return value
    }

    func adding(to environment: [[String]]) -> [[String]] {
        // Encoding this string-only value cannot fail. Preserve unrelated launch variables.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try! encoder.encode(self), as: UTF8.self)
        return environment.filter { $0.first != Self.environmentKey } + [[Self.environmentKey, text]]
    }
}

public enum SessionAdoptionDecision: Equatable, Sendable {
    case deferToRemote
    case adoptPlacement(SessionCreationPlacement)
    case adoptWorkspace(String)
    case adoptDefaultInbox
}

extension SessionCreationPlacement {
    /// Explicit creation placement takes precedence over shared-desktop deferral,
    /// while existing shared-vault ownership always wins so moves are never reverted.
    public static func adoptionDecision(
        ownedBySync: Bool,
        isSharedDesktopOrigin: Bool,
        placement: SessionCreationPlacement?,
        hintedWorkspace: String?
    ) -> SessionAdoptionDecision {
        if ownedBySync { return .deferToRemote }
        if let placement { return .adoptPlacement(placement) }
        if isSharedDesktopOrigin { return .deferToRemote }
        if let hintedWorkspace, !hintedWorkspace.isEmpty { return .adoptWorkspace(hintedWorkspace) }
        return .adoptDefaultInbox
    }
}

extension BrokerRequest {
    /// Terminal and agent kinds already persist and broadcast env in all supported brokers.
    /// This additive hint therefore needs no new broker request or capability negotiation.
    public func withCreationPlacement(_ placement: SessionCreationPlacement) -> Self {
        guard case let .createSession(command, cwd, title, login, stream, tmux, env, parent) = self else { return self }
        return .createSession(command: command, cwd: cwd, title: title, login: login,
                              stream: stream, tmux: tmux, env: placement.adding(to: env), parent: parent)
    }
}

extension Workspaces {
    /// A missing target may simply not have synchronized yet. Keep the session unclaimed
    /// rather than publishing whichever workspace happens to be selected on this device.
    @discardableResult
    public mutating func adopt(_ session: String, at placement: SessionCreationPlacement) -> Bool {
        guard owner(of:session)==nil else {return false}
        do {
            self=try LayoutKernel.mutate(self,command:["op":"adopt_placement","session":session,
                "workspace":placement.workspace,"folder":placement.folder as Any? ?? NSNull()])
            return true
        } catch {return false}
    }
}
