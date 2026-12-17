import Foundation

///
///
public final class UnixSocket: @unchecked Sendable {
    public enum SocketError: Error, Equatable {
        case pathTooLong(String)
        case connectFailed(path: String, errno: Int32)
        case writeFailed(errno: Int32)
        case closed
    }

    private let fd: Int32
    private let queue: DispatchQueue
    private var reader: Thread?
    private let closed = NSLock()
    private let writes = NSLock()
    private var isClosed = false

    public init(path: String, label: String) throws {
        if let problem = Paths.check(socketPath: path) {
            throw SocketError.pathTooLong(problem)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.connectFailed(path: path, errno: errno) }

        //
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.baseAddress!.initializeMemory(as: UInt8.self, repeating: 0, count: raw.count)
            raw.copyBytes(from: pathBytes)
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let err = errno
            Darwin.close(fd)
            throw SocketError.connectFailed(path: path, errno: err)
        }

        self.fd = fd
        queue = DispatchQueue(label: label, autoreleaseFrequency: .workItem)
    }

    ///
    public func peerPID() -> pid_t? {
        guard let fd = try? descriptorLease() else { return nil }
        defer { Darwin.close(fd) }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else {
            return nil
        }
        return pid
    }

    ///
    public func startReading(
        onData: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) {
        guard let fd = try? descriptorLease() else {
            queue.async(execute: onClose)
            return
        }
        let thread = Thread { [fd] in
            defer { Darwin.close(fd) }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    let chunk = Data(buffer[0 ..< n])
                    autoreleasepool { onData(chunk) }
                } else if n == 0 {
                    break // The peer closed the connection.
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            onClose()
        }
        thread.name = "texo-socket-read"
        thread.start()
        reader = thread
    }

    public func write(_ data: Data) throws {
        // Serialize whole frames, but never hold the lifetime lock across
        // blocking I/O. close() must be able to shutdown an in-flight writer.
        writes.lock()
        defer { writes.unlock() }
        let fd = try descriptorLease()
        defer { Darwin.close(fd) }
        var remaining = data
        while !remaining.isEmpty {
            let written = remaining.withUnsafeBytes { raw -> Int in
                Darwin.write(fd, raw.baseAddress, raw.count)
            }
            if written > 0 {
                remaining = remaining.subdata(in: remaining.startIndex + written ..< remaining.endIndex)
            } else if errno == EINTR {
                continue
            } else {
                throw SocketError.writeFailed(errno: errno)
            }
        }
    }

    /// A duplicate pins this exact open socket even after close releases the
    /// original descriptor number for another connection. Only the I/O owner
    /// closes this lease. shutdown(original) still wakes all of its leases.
    private func descriptorLease() throws -> Int32 {
        closed.lock()
        defer { closed.unlock() }
        guard !isClosed else { throw SocketError.closed }
        let lease = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard lease >= 0 else { throw SocketError.writeFailed(errno: errno) }
        return lease
    }

    public func close() {
        closed.lock()
        defer { closed.unlock() }
        guard !isClosed else { return }
        isClosed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    deinit { close() }
}
