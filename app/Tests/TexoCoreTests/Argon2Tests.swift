import Foundation
import Testing

@testable import TexoCore

///
///
@Suite("Argon2id")
struct Argon2Tests {
    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func run(
        password: String, salt: String, t: UInt32, mKiB: UInt32, p: UInt32, length: Int = 32
    ) throws -> String {
        try hex(Argon2.id(
            password: Data(password.utf8),
            salt: Data(salt.utf8),
            iterations: t,
            memoryKiB: mKiB,
            parallelism: p,
            outputLength: length
        ))
    }

    @Test("官方测试向量对得上")
    func matchesTheOfficialVector() throws {
        #expect(
            try run(password: "password", salt: "somesalt", t: 2, mKiB: 65536, p: 1)
                == "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7"
        )
    }

    ///
    @Test("我们自己那组参数，和 Rust 那份实现算的一样")
    func agreesWithTheRustImplementation() throws {
        #expect(
            try run(
                password: "correct horse battery staple",
                salt: "tester@example.com",
                t: SyncAccount.iterations,
                mKiB: SyncAccount.memoryKiB,
                p: SyncAccount.parallelism
            ) == "46a85fbb4b9621476cae2d500aa71599a77c9cec2c1b00f0fe9c6b5b83aed1cd"
        )
    }

    @Test("参数不合法时报错，不是悄悄算出点什么")
    func rejectsNonsense() {
        #expect(throws: Argon2.Failure.self) {
            try Argon2.id(
                password: Data("x".utf8), salt: Data("saltsalt".utf8),
                iterations: 1, memoryKiB: 1, parallelism: 4, outputLength: 32
            )
        }
    }
}
