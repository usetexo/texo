import Foundation

public enum Argon2 {
    public enum Failure: Error, Equatable {
        case argon2(code: Int32, message: String)
    }

    public static func id(
        password: Data,
        salt: Data,
        iterations: UInt32,
        memoryKiB: UInt32,
        parallelism: UInt32,
        outputLength: Int
    ) throws -> Data {
        do {
            let encoded: String = try LayoutKernel.call("crypto_argon2id", [
                "password": password.base64EncodedString(),
                "salt": salt.base64EncodedString(),
                "iterations": Int(iterations),
                "memoryKiB": Int(memoryKiB),
                "parallelism": Int(parallelism),
                "length": outputLength,
            ])
            guard let data = Data(base64Encoded: encoded) else {
                throw Failure.argon2(code: -1, message: "Argon2id 返回了无效的 base64")
            }
            return data
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.argon2(code: -1, message: error.localizedDescription)
        }
    }
}
