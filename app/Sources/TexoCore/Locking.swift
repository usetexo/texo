import Foundation

public extension NSLock {
    ///
    @inlinable
    func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
