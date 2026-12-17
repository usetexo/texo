import Foundation

/// A read projection of the original ProfileRecord, including its tombstone.
/// The opaque revision is process-local invalidation, never jar-clear authority.
public struct VaultProfileObservation: Sendable, Equatable {
    public enum State: String, Sendable { case active, deleted, missing, unavailable }
    public let state: State
    public let revision: String?
}

public extension VaultReadSnapshot {
    func profileObservation(_ token: String) -> VaultProfileObservation {
        guard let id = UUID(uuidString: token), id.uuidString != "00000000-0000-0000-0000-000000000000",
              browserProfilesReady, let revision = browserProfilesRevision else {
            return .init(state: .unavailable, revision: nil)
        }
        let state: VaultProfileObservation.State
        if let deleted = browserProfiles[id.uuidString.lowercased()] { state = deleted ? .deleted : .active }
        else { state = .missing }
        return .init(state: state, revision: revision)
    }
}
