import Darwin
import Foundation
import XCTest
@testable import TexoCore

private final class SocketCapture:@unchecked Sendable {
    private let lock=NSLock()
    private var value=Data(),failures:[String]=[]
    func append(_ data:Data){lock.lock();defer{lock.unlock()};value.append(data)}
    func fail(_ error:any Error){lock.lock();defer{lock.unlock()};failures.append(String(describing:error))}
    var data:Data {lock.lock();defer{lock.unlock()};return value}
    var errors:[String] {lock.lock();defer{lock.unlock()};return failures}
}

/// Two private same-process peers, never a broker/Agent or a real root.
private final class SocketPeers {
    let root:String
    private let a:Int32,b:Int32
    private var peers:[Int32]=[]
    init()throws {
        root="/tmp/.texo-socket-life-"+String(UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(atPath:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        a=try Self.listener(root+"/a");b=try Self.listener(root+"/b")
    }
    private static func listener(_ path:String)throws->Int32 {
        let fd=socket(AF_UNIX,SOCK_STREAM,0);guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
        var address=sockaddr_un();address.sun_family=sa_family_t(AF_UNIX);address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path){$0.initializeMemory(as:UInt8.self,repeating:0);$0.copyBytes(from:Array(path.utf8))}
        let result=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
        guard result==0,listen(fd,1)==0 else {Darwin.close(fd);throw CocoaError(.fileWriteUnknown)}
        return fd
    }
    func connect(_ name:String)throws->(UnixSocket,Int32) {
        let client=try UnixSocket(path:root+"/"+name,label:"private."+name)
        let peer=accept(name=="a" ? a:b,nil,nil);guard peer>=0 else {client.close();throw CocoaError(.fileReadUnknown)}
        var noPipe:Int32=1;setsockopt(peer,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
        var timeout=timeval(tv_sec:1,tv_usec:0);setsockopt(peer,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        peers.append(peer);return (client,peer)
    }
    static func descriptor(_ client:UnixSocket)->Int32 {Mirror(reflecting:client).children.first {$0.label=="fd"}!.value as! Int32}
    static func send(_ peer:Int32,_ bytes:Data){bytes.withUnsafeBytes {_ = Darwin.write(peer,$0.baseAddress,$0.count)}}
    static func receive(_ peer:Int32,count:Int)->Data {
        var value=Data(),buffer=[UInt8](repeating:0,count:65536)
        while value.count<count {let n=Darwin.read(peer,&buffer,min(buffer.count,count-value.count));if n<=0 {break};value.append(contentsOf:buffer.prefix(n))}
        return value
    }
    static func available(_ peer:Int32)->Int32 {var byte:UInt8=0;return max(0,Int32(recv(peer,&byte,1,MSG_PEEK|MSG_DONTWAIT)))}
    deinit {
        for peer in peers {shutdown(peer,SHUT_RDWR);Darwin.close(peer)};Darwin.close(a);Darwin.close(b)
        do {try FileManager.default.removeItem(atPath:root)}catch{XCTFail("private socket fixture cleanup failed: \(error)")}
        XCTAssertFalse(FileManager.default.fileExists(atPath:root))
    }
}

final class UnixSocketLifetimeTests:XCTestCase {
    func testClosedWriterCannotReachNewlyReusedDescriptor()throws {
        let peers=try SocketPeers(),(old,_)=try peers.connect("a"),number=SocketPeers.descriptor(old)
        old.close()
        let (fresh,peer)=try peers.connect("b");defer{fresh.close()}
        XCTAssertEqual(SocketPeers.descriptor(fresh),number,"exercise natural OS descriptor reuse")
        XCTAssertNil(old.peerPID())
        XCTAssertThrowsError(try old.write(Data("stale".utf8))) {error in XCTAssertEqual(error as? UnixSocket.SocketError,.closed)}
        XCTAssertEqual(SocketPeers.available(peer),0)
        let marker=Data("fresh".utf8);try fresh.write(marker)
        XCTAssertEqual(SocketPeers.receive(peer,count:marker.count),marker)
    }

    func testRetiredReadLoopCannotConsumeNewPeerAfterCallbackReturns()throws {
        let peers=try SocketPeers(),(old,oldPeer)=try peers.connect("a"),number=SocketPeers.descriptor(old)
        let capture=SocketCapture(),entered=DispatchSemaphore(value:0),release=DispatchSemaphore(value:0),ended=DispatchSemaphore(value:0)
        old.startReading(onData:{bytes in capture.append(bytes);entered.signal();_ = release.wait(timeout:.now()+3)},onClose:{ended.signal()})
        SocketPeers.send(oldPeer,Data([65]));XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        old.close()
        let (fresh,freshPeer)=try peers.connect("b");defer{fresh.close()}
        XCTAssertEqual(SocketPeers.descriptor(fresh),number)
        let marker=Data("new-peer-only".utf8);SocketPeers.send(freshPeer,marker);release.signal()
        let retired=ended.wait(timeout:.now()+1) == .success
        if !retired {fresh.close();release.signal();_ = ended.wait(timeout:.now()+1)}
        XCTAssertTrue(retired,"shutdown must retire the original read lease")
        XCTAssertEqual(capture.data,Data([65]),"a held old callback cannot return into a new peer's fd")
        if retired {
            let current=SocketCapture(),received=DispatchSemaphore(value:0),freshEnded=DispatchSemaphore(value:0)
            fresh.startReading(onData:{current.append($0);received.signal()},onClose:{freshEnded.signal()})
            XCTAssertEqual(received.wait(timeout:.now()+1),.success);XCTAssertEqual(current.data,marker)
            fresh.close();XCTAssertEqual(freshEnded.wait(timeout:.now()+1),.success)
        }
    }

    func testStartingReadAfterCloseOnlyEndsAndDoesNotUseRecycledFD()throws {
        let peers=try SocketPeers(),(old,_)=try peers.connect("a");old.close()
        let (fresh,peer)=try peers.connect("b");defer{fresh.close()}
        let capture=SocketCapture(),ended=DispatchSemaphore(value:0)
        old.startReading(onData:{capture.append($0)},onClose:{ended.signal()})
        XCTAssertEqual(ended.wait(timeout:.now()+1),.success);XCTAssertTrue(capture.data.isEmpty)
        let marker=Data("current".utf8);try fresh.write(marker);XCTAssertEqual(SocketPeers.receive(peer,count:marker.count),marker)
    }

    func testCloseInterruptsBlockedReadAndWriteWithoutWaitingForWriterLock()throws {
        let peers=try SocketPeers(),(client,peer)=try peers.connect("a")
        let readEnded=DispatchSemaphore(value:0),writeEnded=DispatchSemaphore(value:0),closeEnded=DispatchSemaphore(value:0),result=SocketCapture()
        client.startReading(onData:{_ in},onClose:{readEnded.signal()})
        DispatchQueue.global().async {do{try client.write(Data(repeating:90,count:8*1024*1024))}catch{result.fail(error)};writeEnded.signal()}
        let deadline=Date().addingTimeInterval(2)
        while SocketPeers.available(peer)==0 && Date()<deadline {usleep(1000)}
        XCTAssertGreaterThan(SocketPeers.available(peer),0,"writer entered actual kernel I/O")
        XCTAssertEqual(writeEnded.wait(timeout:.now()+0.05),.timedOut,"private peer is intentionally not reading")
        DispatchQueue.global().async {client.close();closeEnded.signal()}
        let prompt=closeEnded.wait(timeout:.now()+1) == .success
        if !prompt {shutdown(peer,SHUT_RDWR);_ = closeEnded.wait(timeout:.now()+1)}
        XCTAssertTrue(prompt,"close cannot hold or wait for the blocking I/O lock")
        XCTAssertEqual(writeEnded.wait(timeout:.now()+2),.success);XCTAssertEqual(readEnded.wait(timeout:.now()+2),.success)
        XCTAssertFalse(result.errors.isEmpty)
    }

    func testConcurrentWritesKeepWholeBuffersSerialized()throws {
        let peers=try SocketPeers(),(client,peer)=try peers.connect("a");defer{client.close()}
        let a=Data(repeating:65,count:1024*1024),b=Data(repeating:66,count:1024*1024),done=DispatchSemaphore(value:0),result=SocketCapture()
        for bytes in [a,b] {DispatchQueue.global().async {do{try client.write(bytes)}catch{result.fail(error)};done.signal()}}
        let received=SocketPeers.receive(peer,count:a.count+b.count)
        XCTAssertEqual(done.wait(timeout:.now()+2),.success);XCTAssertEqual(done.wait(timeout:.now()+2),.success)
        XCTAssertTrue(result.errors.isEmpty);XCTAssertTrue(received==a+b || received==b+a)
    }
}
