import Darwin
import Foundation
import Testing

@testable import TexoCore

@Suite("Broker 版本守卫", .serialized)
struct BrokerClientVersionGuardTests {
    @Test("onDiskCoreSHA 每次直接读取磁盘 Info.plist，可感知运行中 bundle 被升级")
    func onDiskCoreSHAReflectsLiveInfoPlistChanges() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-bundle-guard-\(UUID().uuidString)")
        let contents = root.appendingPathComponent("Contents")
        let plistURL = contents.appendingPathComponent("Info.plist")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)

        let writePlist: ([String: Any]) throws -> Void = { dict in
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        }

        try writePlist(["CFBundleVersion": "2f037a81"])
        #expect(Build.onDiskCoreSHA(bundleURL: root) == "2f037a81")

        try writePlist(["CFBundleVersion": "3e051ccb", "TexoCoreBuildSHA": "210c040c"])
        #expect(Build.onDiskCoreSHA(bundleURL: root) == "210c040c")

        try writePlist(["CFBundleName": "texo"])
        #expect(Build.onDiskCoreSHA(bundleURL: root) == nil)
    }

    @Test("磁盘 bundle 已更新时拒绝 connect，不接触也不 retire 正在运行的新版 broker")
    func outdatedAppDoesNotRetireRunningNewerBroker() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-guard-\(UUID().uuidString.prefix(8))")
        let runDir = root.appendingPathComponent("run")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)

        let previousHome = getenv("TEXO_HOME").map { String(cString: $0) }
        setenv("TEXO_HOME", root.path, 1)
        defer {
            if let previousHome {
                setenv("TEXO_HOME", previousHome, 1)
            } else {
                unsetenv("TEXO_HOME")
            }
        }

        let socketPath = Paths.brokerSocket()
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        #expect(bytes.count < MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() {
                raw[i] = b
            }
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindResult == 0)
        #expect(listen(listenFD, 4) == 0)

        var caughtMismatch = false
        do {
            _ = try await BrokerClient.connect(
                toolDirectory: nil,
                currentBuild: "2f037a81",
                onDiskCoreBuild: "210c040c"
            )
            Issue.record("磁盘已更新为新版时，旧进程 connect 必须抛出 brokerVersionMismatch")
        } catch let BrokerClient.ClientError.brokerVersionMismatch(message) {
            caughtMismatch = true
            #expect(message.contains("210c040c"))
            #expect(message.contains("2f037a81"))
        } catch {
            Issue.record("预期 brokerVersionMismatch，实际得到：\(error)")
        }
        #expect(caughtMismatch)

        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, 50)
        #expect(ready == 0, "旧版进程不应连接或 retire 正在运行的新版 broker")
    }
}
