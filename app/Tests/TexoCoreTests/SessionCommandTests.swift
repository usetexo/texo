import Darwin
import Foundation
import Testing

@testable import TexoCore

@Suite("Agent command write acceptance")
struct SessionCommandTests {
    @Test("checked writes reach the socket and report a rejected peer")
    func checkedWrite() throws {
        let path = "/tmp/texo-command-\(UUID().uuidString.prefix(12)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listener >= 0)
        defer { Darwin.close(listener); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: Array(path.utf8))
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(listener, 1) == 0)
        let connection = try SessionConnection(socketPath: path, onOutput: { _, _ in }, onExit: { _ in })
        defer { connection.detach() }
        let peer = accept(listener, nil, nil)
        #expect(peer >= 0)
        defer { Darwin.close(peer) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let payload = Data("command\n".utf8)
        try connection.sendChecked(input: payload)
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(peer, &buffer, buffer.count)
        #expect(count > 0)
        if count > 0 { #expect(Data(buffer.prefix(count)) == ClientFrame.input(payload).encoded()) }
        // Close this connection without another descriptor allocation before the checked write.
        connection.detach()
        #expect(throws: (any Error).self) { try connection.sendChecked(input: payload) }
        // Existing terminal callers intentionally retain best-effort writes.
        connection.send(input: payload)
    }

    @Test("guarded paste waits for the host and never falls back to raw input")
    func guardedPasteAcknowledgement() throws {
        let path = "/tmp/texo-paste-\(UUID().uuidString.prefix(12)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listener >= 0)
        defer { Darwin.close(listener); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: Array(path.utf8))
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(listener, 1) == 0)
        let connection = try SessionConnection(socketPath: path, onOutput: { _, _ in }, onExit: { _ in })
        defer { connection.detach() }
        let peer = accept(listener, nil, nil)
        #expect(peer >= 0)
        defer { Darwin.close(peer) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let payload = Data("echo a\nprintf b".utf8)
        let accepted = PasteReplyBox()
        try connection.pasteShellCommand(input: payload, completion: { accepted.store($0) })
        #expect(throws: (any Error).self) {
            try connection.pasteShellCommand(input: payload, completion: { _ in })
        }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(peer, &buffer, buffer.count)
        #expect(count > 0)
        if count > 0 { #expect(Data(buffer.prefix(count)) == ClientFrame.pasteShellCommand(payload).encoded()) }
        #expect(accepted.signal.wait(timeout: .now() + 0.05) == .timedOut)
        let acknowledgement = Data([0x86, 0, 0, 0, 1, 1])
        acknowledgement.withUnsafeBytes { bytes in
            #expect(Darwin.write(peer, bytes.baseAddress, bytes.count) == bytes.count)
        }
        #expect(accepted.signal.wait(timeout: .now() + 1) == .success)
        #expect(accepted.value == .accepted)

        let refused = PasteReplyBox()
        try connection.pasteShellCommand(input: payload, completion: { refused.store($0) })
        #expect(Darwin.read(peer, &buffer, buffer.count) > 0)
        Data([0x86, 0, 0, 0, 1, 0]).withUnsafeBytes { bytes in
            #expect(Darwin.write(peer, bytes.baseAddress, bytes.count) == bytes.count)
        }
        #expect(refused.signal.wait(timeout: .now() + 1) == .success)
        #expect(refused.value == .refused)

        let unknown = PasteReplyBox()
        try connection.pasteShellCommand(input: payload, completion: { unknown.store($0) })
        let finalCount = Darwin.read(peer, &buffer, buffer.count)
        #expect(finalCount > 0)
        if finalCount > 0 { #expect(Data(buffer.prefix(finalCount)) == ClientFrame.pasteShellCommand(payload).encoded()) }
        // An old host rejects the new client tag by closing; no raw Input is sent.
        #expect(shutdown(peer, SHUT_RDWR) == 0)
        #expect(unknown.signal.wait(timeout: .now() + 1) == .success)
        #expect(unknown.value == .unconfirmed)
    }


    @Test("MainActor paste stays responsive behind a stalled earlier write and preserves FIFO")
    @MainActor func guardedPasteDoesNotBlockMainActor() throws {
        let path = "/tmp/texo-stall-\(UUID().uuidString.prefix(12)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listener >= 0)
        defer { Darwin.close(listener); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: Array(path.utf8))
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(listener, 1) == 0)
        let connection = try SessionConnection(socketPath: path, onOutput: { _, _ in }, onExit: { _ in })
        defer { connection.detach() }
        let peer = accept(listener, nil, nil)
        #expect(peer >= 0)
        defer { Darwin.close(peer) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let raw = Data(repeating: 0x41, count: 2 * 1024 * 1024)
        let earlierWriteFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? connection.sendChecked(input: raw)
            earlierWriteFinished.signal()
        }
        var byte: UInt8 = 0
        var observed = false
        for _ in 0..<100 {
            if recv(peer, &byte, 1, MSG_PEEK | MSG_DONTWAIT) > 0 { observed = true; break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(observed, "earlier raw frame must have entered the socket")
        #expect(earlierWriteFinished.wait(timeout: .now()) == .timedOut, "peer is deliberately stalled")
        let payload = Data("echo later".utf8)
        let expected = ClientFrame.input(raw).encoded() + ClientFrame.pasteShellCommand(payload).encoded()
        let readback = PasteWriteReadback()
        // The old synchronous method cannot return until this delayed reader starts.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while data.count < expected.count {
                let count = Darwin.read(peer, &buffer, min(buffer.count, expected.count - data.count))
                guard count > 0 else { readback.finish(matches: false); return }
                data.append(contentsOf: buffer.prefix(count))
            }
            Data([0x86, 0, 0, 0, 1, 1]).withUnsafeBytes { bytes in
                _ = Darwin.write(peer, bytes.baseAddress, bytes.count)
            }
            readback.finish(matches: data == expected)
        }
        let reply = PasteReplyBox()
        let start = ContinuousClock.now
        try connection.pasteShellCommand(input: payload, completion: { reply.store($0) })
        #expect(start.duration(to: .now) < .milliseconds(150), "paste must enqueue without waiting for peer")
        #expect(readback.signal.wait(timeout: .now() + 2) == .success)
        #expect(readback.matches, "guarded command follows entire earlier keyboard frame")
        #expect(reply.signal.wait(timeout: .now() + 1) == .success)
        #expect(reply.value == .accepted)
        #expect(earlierWriteFinished.wait(timeout: .now() + 1) == .success)
    }

}


private final class PasteReplyBox: @unchecked Sendable {
    let signal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: ShellCommandPasteResult?
    var value: ShellCommandPasteResult? { lock.synchronized { result } }
    func store(_ result: ShellCommandPasteResult) {
        lock.synchronized { self.result = result }
        signal.signal()
    }
}


private final class PasteWriteReadback: @unchecked Sendable {
    let signal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var matched = false
    var matches: Bool { lock.synchronized { matched } }
    func finish(matches: Bool) {
        lock.synchronized { matched = matches }
        signal.signal()
    }
}
