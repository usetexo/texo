import Foundation
import Testing

@testable import TexoCore

@Suite("远端 core 安装：跑命令、收输出")
struct RemoteCoreInstallTests {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var outcome: RemoteCoreInstall.Outcome?
        func add(_ line: String) { lock.synchronized { lines.append(line) } }
        func finish(_ result: RemoteCoreInstall.Outcome) { lock.synchronized { outcome = result } }
        var snapshot: ([String], RemoteCoreInstall.Outcome?) { lock.synchronized { (lines, outcome) } }
    }

    private func fakeCtx(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-remote-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("texo")
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func install(_ ctx: URL, _ name: String = "build-host-alt", timeout: TimeInterval = 5) throws -> ([String], RemoteCoreInstall.Outcome?) {
        let got = Collected()
        try RemoteCoreInstall.run(ctx: ctx, remote: name, onLine: got.add, onExit: got.finish)
        let deadline = Date().addingTimeInterval(timeout)
        while got.snapshot.1 == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return got.snapshot
    }

    @Test("参数就是 remote install <名字>，装好了判成功")
    func succeeds() throws {
        let ctx = try fakeCtx(#"echo "→ 推预编译的 core"; echo "args: $*"; echo "✓ $3 上装的是 0caf9b1""#)
        let (lines, outcome) = try install(ctx)
        #expect(outcome == .succeeded)
        #expect(lines == ["→ 推预编译的 core", "args: remote install build-host-alt", "✓ build-host-alt 上装的是 0caf9b1"])
    }

    @Test("stdout 和 stderr 并成一条时间线，没换行的最后一句不丢，非零退出判失败")
    func failsWithInterleavedOutput() throws {
        let ctx = try fakeCtx(#"""
        echo "→ build-host：推预编译的 core"
        sleep 0.05
        echo "ssh: connect to host build-host port 22: Connection refused" >&2
        sleep 0.05
        printf "Error: 远端 build-host 上的命令失败"
        exit 1
        """#)
        let (lines, outcome) = try install(ctx)
        #expect(outcome == .failed(status: 1))
        #expect(lines == [
            "→ build-host：推预编译的 core",
            "ssh: connect to host build-host port 22: Connection refused",
            "Error: 远端 build-host 上的命令失败",
        ])
    }

    @Test("Mac 远端更新完整桌面包，使用同一命令输出通道")
    func macDesktopUpdate() throws {
        let ctx = try fakeCtx(#"echo "args: $*""#)
        let got = Collected()
        try RemoteCoreInstall.run(ctx: ctx, remote: "mac-peer", published: true, onLine: got.add, onExit: got.finish)
        let deadline = Date().addingTimeInterval(5)
        while got.snapshot.1 == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(got.snapshot.1 == .succeeded)
        #expect(got.snapshot.0 == ["args: remote update mac-peer"])
    }

    @Test("进程退了就算完，不等被后台进程占着的管道")
    func doesNotWaitForInheritedPipe() throws {
        let ctx = try fakeCtx(#"""
        echo "✓ 装好了"
        sleep 30 &
        exit 0
        """#)
        let started = Date()
        let (lines, outcome) = try install(ctx, timeout: 10)
        #expect(outcome == .succeeded)
        #expect(lines == ["✓ 装好了"])
        #expect(Date().timeIntervalSince(started) < 5, "等到了后台那个 sleep 退出")
    }

    @Test("\\r 也算换行，空行不交")
    func splitsCarriageReturns() {
        let got = Collected()
        let splitter = LineSplitter(emit: got.add)
        splitter.feed(Data("  Compiling a\r".utf8))
        splitter.feed(Data("  Compiling b\n\n   \nFinished".utf8))
        splitter.finish()
        splitter.feed(Data("迟到的\n".utf8))
        #expect(got.snapshot.0 == ["Compiling a", "Compiling b", "Finished"])
    }
}
