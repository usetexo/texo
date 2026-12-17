import Foundation
import Testing

@testable import TexoCore

@Suite("恢复密钥")
struct RecoveryKeyTests {
    @Test("抄下来再输回去，还是同一把")
    func roundTrips() {
        let key = RecoveryKey.generate()
        #expect(RecoveryKey(formatted: key.formatted) == key)
    }

    @Test("字母表里没有容易抄混的字符")
    func avoidsAmbiguousLetters() {
        let text = RecoveryKey.generate().formatted
        for bad in ["I", "L", "O", "U"] {
            #expect(!text.contains(bad), "字母表里不该有 \(bad)")
        }
    }

    @Test("认小写、认各种分隔符")
    func acceptsHowPeopleActuallyWriteItDown() {
        let key = RecoveryKey.generate()
        let canonical = key.formatted
        #expect(RecoveryKey(formatted: canonical.lowercased()) == key)
        #expect(RecoveryKey(formatted: canonical.replacingOccurrences(of: " ", with: "-")) == key)
        #expect(RecoveryKey(formatted: canonical.replacingOccurrences(of: " ", with: "")) == key)
    }

    @Test("把 I L O 当成 1 1 0")
    func forgivesTheClassicTranscriptionErrors() {
        let key = RecoveryKey.generate()
        let mistyped = key.formatted
            .replacingOccurrences(of: "1", with: "I")
            .replacingOccurrences(of: "0", with: "O")
        #expect(RecoveryKey(formatted: mistyped) == key)
    }

    @Test("抄错一个字符就认不出来，不猜")
    func doesNotGuess() {
        let key = RecoveryKey.generate()
        #expect(RecoveryKey(formatted: String(key.formatted.dropLast())) == nil)
        #expect(RecoveryKey(formatted: key.formatted + "Z") == nil)
        #expect(RecoveryKey(formatted: "这不是恢复密钥") == nil)
        #expect(RecoveryKey(formatted: "") == nil)
    }

    @Test("每次生成的都不一样")
    func isRandom() {
        let keys = Set((0 ..< 20).map { _ in RecoveryKey.generate().formatted })
        #expect(keys.count == 20)
    }

    @Test("从它派生出的两把互相推不出来")
    func derivesTwoIndependentKeys() {
        let key = RecoveryKey.generate()
        let derived = SyncAccount.derive(recovery: key)
        let kekBytes = derived.kek.withUnsafeBytes { Data($0) }
        #expect(derived.authHash != kekBytes)
    }
}
