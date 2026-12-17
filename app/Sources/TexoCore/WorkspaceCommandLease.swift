import Foundation
import Darwin

/// Reserve every business channel before constructing a mutable replica. A
/// replaced root, run directory or lock file never transfers this reservation.
public final class WorkspaceCommandLease: @unchecked Sendable {
    public let root:String
    public let name:String
    public let resource:String
    private let directory:String
    private let lockPath:String
    private let rootBinding:LayoutRootBinding
    private let directoryBinding:LayoutRootBinding
    private var fd:Int32
    public init(root:String=Paths.root(),name:String="layout") throws {
        guard ["layout","browser-account","business-host"].contains(name) else {throw CocoaError(.featureUnsupported)}
        self.root=root;self.name=name
        try BrowserVaultOwnership.checkPaths(root:root,children:["run","run/\(name).sock","run/\(name)-host.lock"])
        try FileManager.default.createDirectory(atPath:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        rootBinding=try LayoutRootBinding(root:root)
        let info=try FileManager.default.attributesOfItem(atPath:root)
        resource="\((info[.systemNumber] as! NSNumber).uint64Value):\((info[.systemFileNumber] as! NSNumber).uint64Value)"
        directory=root+"/run"
        try FileManager.default.createDirectory(atPath:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        directoryBinding=try LayoutRootBinding(root:directory)
        lockPath=directory+"/\(name)-host.lock"
        fd=open(lockPath,O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else {throw CocoaError(.fileWriteNoPermission)}
        guard flock(fd,LOCK_EX|LOCK_NB)==0 else {close(fd);fd = -1;throw CocoaError(.fileLocking)}
        do {try check()} catch {close(fd);fd = -1;throw error}
    }
    public func check() throws {
        try rootBinding.check();try directoryBinding.check()
        try BrowserVaultOwnership.checkPaths(root:root,children:["run", "run/\(name)-host.lock", "run/\(name).sock"])
        var current=stat(),held=stat()
        guard fd>=0,lstat(lockPath,&current)==0,fstat(fd,&held)==0,
              current.st_dev==held.st_dev,current.st_ino==held.st_ino,
              (current.st_mode & S_IFMT)==S_IFREG,current.st_uid==getuid() else {throw CocoaError(.fileReadUnknown)}
    }
    deinit {if fd>=0 {flock(fd,LOCK_UN);close(fd)}}
}
