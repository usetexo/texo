import Foundation

/// The real Model supplies this value dynamically. It describes the existing
/// Native loaded/routable cleanup only. Desktop jar admission is still absent.
public struct BrowserProfileCleanupBinding: Codable, Sendable, Equatable {
    public let ownerEpoch: String
    public let ownerResource: String
    public let mode: String
    public init(ownerEpoch: String, ownerResource: String, mode: String) {
        self.ownerEpoch = ownerEpoch; self.ownerResource = ownerResource; self.mode = mode
    }
    var valid: Bool {
        UUID(uuidString: ownerEpoch) != nil && !ownerResource.isEmpty && ["gui", "headless"].contains(mode)
    }
}
