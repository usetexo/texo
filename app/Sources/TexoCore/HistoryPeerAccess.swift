import Foundation

protocol HistoryPeerAccess: AnyObject, Sendable {
    func synchronize() async throws
    func object(_ id: String) async throws -> Data?
}

/// No cloud write implementation exists on this production adapter. The weak
/// bridge breaks the replica/coordinator ownership cycle and stops on sign-out.
actor HistoryPeerRemote: AgentHistoryRemote {
    private weak var access: (any HistoryPeerAccess)?
    nonisolated var deviceOnly: Bool { true }
    func bind(_ access: any HistoryPeerAccess) { self.access = access }
    func synchronize() async throws {
        guard let access else { throw HistoryPeerError.unavailable }
        try await access.synchronize()
    }
    func object(_ id: String) async throws -> Data? {
        guard let access else { throw HistoryPeerError.unavailable }
        return try await access.object(id)
    }
    func head(_ id: String) throws -> (Int, Data?) { throw HistoryPeerError.invalid }
    func putHead(_ id: String, version: Int, blob: Data, objects: [String]) throws -> Int { throw HistoryPeerError.invalid }
    func putObject(_ id: String, blob: Data) throws { throw HistoryPeerError.invalid }
}
