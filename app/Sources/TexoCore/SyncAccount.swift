import CryptoKit
import Foundation

public enum SyncAccount {
    public static let iterations: UInt32 = 3
    public static let memoryKiB: UInt32 = 65536
    public static let parallelism: UInt32 = 4

    static let hkdfSalt = "coai-sync/v1"
    static let wrapAAD = "coai-vault-key/v1"

    public struct Derived {
        public let authHash: Data
        public let kek: SymmetricKey
    }

    public enum Failure: Error, Equatable {
        case emptyPassword
        case badEmail
        case cannotUnwrap
    }

    private struct DerivedPayload: Decodable {
        let authHash: String
        let kek: String
    }

    private struct UnwrapPayload: Decodable {
        let ok: Bool
        let vaultKey: String?
    }

    public static func normalizeEmail(_ raw: String) -> String {
        LayoutKernel.reduce("crypto_normalize_email", ["email": raw])
    }

    public static func derive(password: String, email: String) throws -> Derived {
        guard !password.isEmpty else { throw Failure.emptyPassword }
        let normalized = normalizeEmail(email)
        guard !normalized.isEmpty, normalized.contains("@") else { throw Failure.badEmail }
        let payload: DerivedPayload = try LayoutKernel.call("crypto_derive", [
            "password": password,
            "email": email,
        ])
        guard let authHash = Data(base64Encoded: payload.authHash),
              let kekData = Data(base64Encoded: payload.kek)
        else { throw Failure.cannotUnwrap }
        return Derived(authHash: authHash, kek: SymmetricKey(data: kekData))
    }

    public struct DerivedRecovery {
        public let authHash: Data
        public let kek: SymmetricKey
    }

    public static func derive(recovery: RecoveryKey) -> DerivedRecovery {
        let payload: DerivedPayload = LayoutKernel.reduce("crypto_derive_recovery", [
            "recovery": recovery.bytes.base64EncodedString(),
        ])
        let authHash = Data(base64Encoded: payload.authHash)!
        let kekData = Data(base64Encoded: payload.kek)!
        return DerivedRecovery(authHash: authHash, kek: SymmetricKey(data: kekData))
    }

    public static func wrap(vaultKey: SymmetricKey, with kek: SymmetricKey) throws -> Data {
        let raw = vaultKey.withUnsafeBytes { Data($0) }
        let kekData = kek.withUnsafeBytes { Data($0) }
        let encoded: String = try LayoutKernel.call("crypto_wrap_vault_key", [
            "vaultKey": raw.base64EncodedString(),
            "kek": kekData.base64EncodedString(),
        ])
        guard let combined = Data(base64Encoded: encoded) else { throw Failure.cannotUnwrap }
        return combined
    }

    public static func unwrap(_ wrapped: Data, with kek: SymmetricKey) throws -> SymmetricKey {
        let kekData = kek.withUnsafeBytes { Data($0) }
        let payload: UnwrapPayload = try LayoutKernel.call("crypto_unwrap_vault_key", [
            "wrapped": wrapped.base64EncodedString(),
            "kek": kekData.base64EncodedString(),
        ])
        guard payload.ok, let encoded = payload.vaultKey,
              let raw = Data(base64Encoded: encoded), raw.count == 32
        else { throw Failure.cannotUnwrap }
        return SymmetricKey(data: raw)
    }
}
