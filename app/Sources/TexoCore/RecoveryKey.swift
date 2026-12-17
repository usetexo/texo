import Foundation

public struct RecoveryKey: Equatable, Sendable, Identifiable {
    public var id: String { formatted }
    public let bytes: Data

    private struct ParsePayload: Decodable {
        let ok: Bool
        let bytes: String?
    }

    public init?(bytes: Data) {
        guard bytes.count == 32 else { return nil }
        self.bytes = bytes
    }

    public static func generate() -> RecoveryKey {
        let encoded: String = LayoutKernel.reduce("crypto_random_key", [:])
        return RecoveryKey(bytes: Data(base64Encoded: encoded)!)!
    }

    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public var formatted: String {
        LayoutKernel.reduce("recovery_format", ["bytes": bytes.base64EncodedString()])
    }

    public init?(formatted text: String) {
        let payload: ParsePayload = LayoutKernel.reduce("recovery_parse", ["text": text])
        guard payload.ok, let encoded = payload.bytes,
              let decoded = Data(base64Encoded: encoded), decoded.count == 32
        else { return nil }
        self.bytes = decoded
    }
}
