import Foundation
import Darwin

/// Local account-replica command transport. The encrypted vault adapter stays in
/// its owning process; execution-only brokers never acquire vault credentials.
public final class WorkspaceCommandServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async -> Data
    private var source:DispatchSourceRead?
    /// The listener may stop before its owner/persistence work does. Retain this
    /// lease with the Model, persistence queue and each accepted connection.
    public typealias OwnerLease=WorkspaceCommandLease
    public let ownerLease:OwnerLease
    private let path:String
    public init(root:String = Paths.root(), name:String = "layout", ownerLease reserved:OwnerLease? = nil, handler:@escaping Handler) throws {
        let lease=try reserved ?? OwnerLease(root:root,name:name)
        ownerLease=lease
        guard lease.root==root,lease.name==name else {throw Failure("业务通道归属不匹配")}
        try lease.check()
        let directory=URL(fileURLWithPath:root).appendingPathComponent("run")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        path=directory.appendingPathComponent("\(name).sock").path
        guard Paths.check(socketPath:path)==nil else {throw Failure("Core socket 路径过长")}
        let listener=socket(AF_UNIX,SOCK_STREAM,0)
        guard listener>=0 else {throw Failure("无法创建 Core socket")}
        unlink(path)
        var address=sockaddr_un();address.sun_family=sa_family_t(AF_UNIX)
        address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path){$0.initializeMemory(as:UInt8.self,repeating:0);$0.copyBytes(from:Array(path.utf8))}
        let bound=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(listener,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
        guard bound==0,listen(listener,16)==0 else {close(listener);throw Failure("无法监听 Core socket")}
        chmod(path,0o600);_ = fcntl(listener,F_SETFL,O_NONBLOCK)
        let source=DispatchSource.makeReadSource(fileDescriptor:listener,queue:.global(qos:.utility))
        source.setEventHandler {
            while true {
                let fd=accept(listener,nil,nil)
                guard fd>=0 else {break}
                // Darwin inherits O_NONBLOCK from the listener. Per-connection
                // workers use bounded blocking IO; EAGAIN before the first
                // request byte must not close an otherwise valid connection.
                let flags=fcntl(fd,F_GETFL)
                guard flags>=0,fcntl(fd,F_SETFL,flags & ~O_NONBLOCK)==0 else {close(fd);continue}
                var uid:uid_t=0,gid:gid_t=0
                guard getpeereid(fd,&uid,&gid)==0,uid==getuid() else {close(fd);continue}
                Thread {
                    defer {withExtendedLifetime(lease) {}}
                    var timeout=timeval(tv_sec:10,tv_usec:0),noPipe:Int32=1
                    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
                    var bytes=Data(),buffer=[UInt8](repeating:0,count:8192)
                    while bytes.count<=1_048_576 {
                        let n=Darwin.read(fd,&buffer,buffer.count)
                        guard n>0 else {close(fd);return}
                        bytes.append(contentsOf:buffer.prefix(n))
                        if let newline=bytes.firstIndex(of:10) {
                            let input=Data(bytes[..<newline])
                            Task {
                                defer {withExtendedLifetime(lease) {}}
                                let output=await handler(input)+Data([10])
                                DispatchQueue.global(qos:.utility).async {
                                    defer{close(fd)}
                                    output.withUnsafeBytes {raw in
                                        var at=0
                                        while at<raw.count {
                                            let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at)
                                            if n<=0 {break};at+=n
                                        }
                                    }
                                }
                            }
                            return
                        }
                    }
                    close(fd)
                }.start()
            }
        }
        source.setCancelHandler{close(listener)}
        source.resume();self.source=source
    }
    public func stop() {
        guard source != nil else {return}
        source?.cancel();source=nil
        // An old owner must not unlink a new root's service on late shutdown.
        if (try? ownerLease.check()) != nil {unlink(path)}
    }
    deinit {stop()}
    private struct Failure:LocalizedError {let message:String;init(_ message:String){self.message=message};var errorDescription:String?{message}}
}

extension Workspaces {
    /// A command validates atomically in the common kernel. Errors never publish a partial value.
    public func applying(command:Data) throws -> Workspaces {
        guard let request=try JSONSerialization.jsonObject(with:command) as? [String:Any] else {throw LayoutKernel.Failure(message:"布局命令无效")}
        return try LayoutKernel.mutate(self,command:request)
    }
}
