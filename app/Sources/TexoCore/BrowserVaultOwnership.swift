import Foundation
import CryptoKit
import Darwin

/// One live plaintext account-vault cache across native UI and its headless
/// companion. Native startup asks a companion to flush/exit *before* loading the
/// shared vault. A second native owner cannot silently create a stale writer.
public final class BrowserVaultOwnership: @unchecked Sendable {
    private var fd: Int32
    private init(_ fd:Int32) { self.fd = fd }
    deinit { if fd >= 0 { flock(fd,LOCK_UN); close(fd) } }
    public static func checkPaths(root:String,children:[String]) throws {
        let base = URL(fileURLWithPath:root)
        // Ancestors may be platform aliases (/tmp -> /private/tmp); the account
        // root itself and each owned descendant must never be a symlink.
        for component in [""] + children {
            let path = component.isEmpty ? base.path : base.appendingPathComponent(component).path
            var info = stat()
            if lstat(path,&info) == 0 {
                guard (info.st_mode & S_IFMT) != S_IFLNK, info.st_uid == getuid() else { throw CocoaError(.fileReadNoPermission) }
            } else if errno != ENOENT { throw CocoaError(.fileReadNoPermission) }
        }
    }
    public static func acquire(root:String, handoff:Bool) throws -> BrowserVaultOwnership {
        try checkPaths(root:root,children:["run","run/browser-vault.lock","web-vault.key","web-credentials.json","web-credentials.sqlite3","web-credentials.sqlite3-wal","web-credentials.sqlite3-shm"])
        let directory = URL(fileURLWithPath:root).appendingPathComponent("run")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let path = directory.appendingPathComponent("browser-vault.lock").path
        let fd = open(path,O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        if flock(fd,LOCK_EX|LOCK_NB) == 0 { return .init(fd) }
        guard handoff else { close(fd); throw CocoaError(.fileLocking) }
        // Only the headless executable implements this action. The native service
        // rejects it. No signals, process-name matching or stopping other sessions.
        requestHandoff(directory.appendingPathComponent("browser-account.sock").path)
        let until = Date().addingTimeInterval(8)
        repeat {
            if flock(fd,LOCK_EX|LOCK_NB) == 0 { return .init(fd) }
            Thread.sleep(forTimeInterval:0.02)
        } while Date() < until
        close(fd); throw CocoaError(.fileLocking)
    }
    private static func requestHandoff(_ path:String) {
        guard path.utf8.count < 104 else { return }
        let fd = socket(AF_UNIX,SOCK_STREAM,0); guard fd >= 0 else { return }
        defer { close(fd) }
        var timeout = timeval(tv_sec:2,tv_usec:0), noPipe:Int32 = 1
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path) { $0.initializeMemory(as:UInt8.self,repeating:0); $0.copyBytes(from:Array(path.utf8)) }
        let ok = withUnsafePointer(to:&address) { $0.withMemoryRebound(to:sockaddr.self,capacity:1) { connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { return }
        let request = Data("{\"action\":\"handoff\"}\n".utf8)
        request.withUnsafeBytes { _ = Darwin.write(fd,$0.baseAddress,request.count) }
        var reply = [UInt8](repeating:0,count:512); _ = Darwin.read(fd,&reply,reply.count)
    }
}

struct UnavailableBrowserVaultKey: WebVaultKeySource {
    func vaultKey() -> CryptoKit.SymmetricKey? { nil }
}
