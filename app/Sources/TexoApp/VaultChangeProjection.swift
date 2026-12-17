import TexoCore
import Foundation

///
///
///
final class VaultChangeProjection: @unchecked Sendable {
    private let lock = NSLock()
    private var stamp = VaultChangeStamp()

    func receive(_ stamp: VaultChangeStamp) {
        lock.lock()
        self.stamp = stamp
        lock.unlock()
    }

    var current: VaultChangeStamp {
        lock.lock(); defer { lock.unlock() }
        return stamp
    }
}
