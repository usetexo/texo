import CryptoKit
import Darwin
import Foundation

/// Captured before any request, including a host's first request. Path equality
/// alone cannot identify a replica after that directory has been replaced.
public struct LayoutRootBinding: Sendable {
    private let root:String
    private let device:UInt64
    private let inode:UInt64
    public init(root:String,create:Bool = false) throws {
        self.root=root
        if create {try FileManager.default.createDirectory(atPath:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        device=(attrs[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        inode=(attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        guard device != 0,inode != 0 else {throw CocoaError(.fileReadUnknown)}
    }
    public func check() throws {
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        guard (attrs[.systemNumber] as? NSNumber)?.uint64Value == device,
              (attrs[.systemFileNumber] as? NSNumber)?.uint64Value == inode else {throw CocoaError(.fileReadUnknown)}
    }
    /// Persist every directory entry from the receipt's leaf back to the
    /// originally bound root. Syncing a newly created child alone does not
    /// prove its entry in the parent survived. No directory is created here.
    public func synchronizeDirectories(_ components: [String], beforeRootSync: (() throws -> Void)? = nil) throws {
        try check()
        guard components.allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") && $0.utf8.count<=255}) else {throw CocoaError(.fileReadUnknown)}
        var descriptors: [Int32]=[]
        defer {for fd in descriptors.reversed() {Darwin.close(fd)}}
        let rootFD=Darwin.open(root,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        guard rootFD>=0 else {throw CocoaError(.fileWriteUnknown)}
        descriptors.append(rootFD)
        func checkRootFD() throws {
            var value=stat()
            guard fstat(rootFD,&value)==0,value.st_mode & S_IFMT == S_IFDIR,
                  NSNumber(value:value.st_dev).uint64Value==device,value.st_ino==inode,value.st_uid==getuid()
            else {throw CocoaError(.fileReadUnknown)}
            try check()
        }
        try checkRootFD()
        for component in components {
            let fd=Darwin.openat(descriptors.last!,component,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
            guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
            descriptors.append(fd)
            var value=stat()
            guard fstat(fd,&value)==0,value.st_mode & S_IFMT == S_IFDIR,value.st_uid==getuid() else {throw CocoaError(.fileReadUnknown)}
        }
        for fd in descriptors.reversed() {
            if fd==rootFD {try beforeRootSync?();try checkRootFD()}
            guard fsync(fd)==0 else {throw CocoaError(.fileWriteUnknown)}
        }
        try checkRootFD()
    }
}

/// Device-local receipts contain identities/digests, never layout or note contents.
/// The owning WorkspaceModel is the only executor. A crash after admission leaves
/// unknown until an explicit owner fence permits future edits; it is never replayed.
public final class LayoutTransactionJournal {
    public struct Identity: Codable, Equatable, Sendable {
        public let account: String
        public let resource: String
        public let target: String
    }
    public struct Version: Codable, Equatable, Sendable {
        public let epoch: String
        public let generation: String
    }
    public struct Intent: Codable, Equatable, Sendable {
        public let requestID: String
        public let identity: Identity
        public let base: Version
        public let commandJSON: String
        public var commandHash: String { Self.hash(commandJSON) }
        static func hash(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format:"%02x",$0) }.joined() }
    }
    public struct Receipt: Codable, Equatable, Sendable {
        public let requestID: String
        public let identity: Identity
        public let base: Version
        public let commandHash: String
        public var outcome: String
        func matches(_ intent: Intent) -> Bool {
            requestID == intent.requestID && identity == intent.identity && base == intent.base && commandHash == intent.commandHash
        }
    }
    public struct Fence: Codable, Equatable, Sendable {
        public let protocolVersion:Int
        public let requestID:String
        public let identity:Identity
        public let base:Version
        public let commandHash:String
        public let sealID:String
        public let sealedBy:Version
        public let decision:String
        func matches(_ intent:Intent) -> Bool {
            protocolVersion == 1 && requestID == intent.requestID && identity == intent.identity && base == intent.base && commandHash == intent.commandHash && decision == "admission_revoked"
        }
    }
    private struct Book: Codable {
        var version = 1
        var resource: String
        var receipts: [String: Receipt] = [:]
        var fences: [String:Fence]?
    }
    private let root: String
    private let file: URL
    private let rootDevice: UInt64
    private let rootInode: UInt64
    private let beforeSave: (() throws -> Void)?
    private let beforeRootSync: (() throws -> Void)?
    private let directoryBinding: LayoutRootBinding
    private var resource: String?
    public init(root: String = Paths.root(), beforeSave: (() throws -> Void)? = nil, beforeRootSync: (() throws -> Void)? = nil) throws {
        self.root=root;self.beforeSave=beforeSave;self.beforeRootSync=beforeRootSync;directoryBinding=try LayoutRootBinding(root:root)
        file=URL(fileURLWithPath:root).appendingPathComponent("layout-operations/native/receipts.json")
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        rootDevice=(attrs[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        rootInode=(attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        guard rootDevice != 0, rootInode != 0 else {throw CocoaError(.fileReadUnknown)}
    }
    public func checkRoot() throws {
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        guard (attrs[.systemNumber] as? NSNumber)?.uint64Value == rootDevice,
              (attrs[.systemFileNumber] as? NSNumber)?.uint64Value == rootInode else {throw CocoaError(.fileReadUnknown)}
    }
    private func load(create: Bool = true) throws -> Book {
        try checkRoot()
        let book: Book
        if FileManager.default.fileExists(atPath:file.path) {
            book=try JSONDecoder().decode(Book.self,from:Data(contentsOf:file))
            guard book.version == 1, UUID(uuidString:book.resource) != nil,
                  book.receipts.allSatisfy({ key, r in key == r.requestID && UUID(uuidString:key) != nil &&
                    ["unknown","saved","rejected"].contains(r.outcome) && r.commandHash.count == 64 &&
                    r.identity.resource == book.resource && !r.identity.account.isEmpty && r.identity.target == "local" }) else {throw CocoaError(.fileReadCorruptFile)}
        } else {
            guard create else { throw CocoaError(.fileReadNoSuchFile) }
            guard resource == nil else {throw CocoaError(.fileReadNoSuchFile)}
            book=Book(resource:UUID().uuidString.lowercased())
            try save(book)
        }
        guard (book.fences ?? [:]).allSatisfy({ id,f in
            guard let receipt=book.receipts[id] else {return false}
            return id == f.requestID && f.protocolVersion == 1 && UUID(uuidString:f.sealID) != nil &&
                f.decision == "admission_revoked" && !f.sealedBy.epoch.isEmpty && UInt64(f.sealedBy.generation) != nil &&
                receipt.outcome == "unknown" && receipt.identity == f.identity && receipt.base == f.base && receipt.commandHash == f.commandHash
        }) else {throw CocoaError(.fileReadCorruptFile)}
        guard resource == nil || resource == book.resource else {throw CocoaError(.fileReadCorruptFile)}
        resource=book.resource
        return book
    }
    /// fsync both the content and rename. Admission must be durable before mutation.
    private func save(_ book: Book) throws {
        try checkRoot()
        try beforeSave?()
        let directory=file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let temporary=directory.appendingPathComponent(".write-"+UUID().uuidString)
        let fd=Darwin.open(temporary.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd >= 0 else {throw CocoaError(.fileWriteUnknown)}
        defer {Darwin.close(fd);unlink(temporary.path)}
        let bytes=try JSONEncoder().encode(book)
        try bytes.withUnsafeBytes { raw in
            var at=0
            while at < raw.count {
                let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at)
                guard n > 0 else {throw CocoaError(.fileWriteUnknown)}
                at += n
            }
        }
        guard fsync(fd) == 0, rename(temporary.path,file.path) == 0 else {throw CocoaError(.fileWriteUnknown)}
        try directoryBinding.synchronizeDirectories(["layout-operations","native"],beforeRootSync:beforeRootSync)
    }
    public func identity(account: String) throws -> Identity {
        Identity(account:Intent.hash(account),resource:try load().resource,target:"local")
    }
    public func existingIdentity(account: String) throws -> Identity {
        Identity(account:Intent.hash(account),resource:try load(create:false).resource,target:"local")
    }
    public func read(_ intent: Intent) throws -> Receipt? {
        let book=try load()
        if let old=book.receipts[intent.requestID] {
            guard old.matches(intent) else {throw CocoaError(.fileReadCorruptFile)}
            return old
        }
        return nil
    }
    public func begin(_ intent: Intent) throws -> Receipt {
        guard UUID(uuidString:intent.requestID) != nil, intent.commandJSON.utf8.count <= 262144 else {throw CocoaError(.fileReadCorruptFile)}
        var book=try load()
        if let old=book.receipts[intent.requestID] {
            guard old.matches(intent) else {throw CocoaError(.fileReadCorruptFile)}
            return old
        }
        guard !book.receipts.values.contains(where:{$0.identity == intent.identity && $0.outcome == "unknown" && book.fences?[$0.requestID] == nil}) else {throw CocoaError(.userCancelled)}
        let receipt=Receipt(requestID:intent.requestID,identity:intent.identity,base:intent.base,commandHash:intent.commandHash,outcome:"unknown")
        book.receipts[intent.requestID]=receipt
        try save(book)
        return receipt
    }
    public func settle(_ intent: Intent, outcome: String) throws -> Receipt {
        guard ["saved","rejected"].contains(outcome) else {throw CocoaError(.fileWriteUnknown)}
        var book=try load()
        guard book.fences?[intent.requestID] == nil, var receipt=book.receipts[intent.requestID], receipt.matches(intent) else {throw CocoaError(.fileReadCorruptFile)}
        guard receipt.outcome == "unknown" || receipt.outcome == outcome else {throw CocoaError(.fileWriteUnknown)}
        receipt.outcome=outcome
        book.receipts[intent.requestID]=receipt
        try save(book)
        return receipt
    }
    public func fence(_ intent:Intent) throws -> Fence? {
        let book=try load()
        if let old=book.receipts[intent.requestID], !old.matches(intent) {throw CocoaError(.fileReadCorruptFile)}
        let proof=book.fences?[intent.requestID]
        if proof != nil {
            // A previous save may have renamed successfully but lost its final
            // directory-fsync acknowledgement. Re-establish durability before a
            // read can release a client fence; file presence alone is insufficient.
            let fd=Darwin.open(file.path,O_RDONLY|O_NOFOLLOW)
            guard fd>=0 else {throw CocoaError(.fileReadUnknown)}
            defer {Darwin.close(fd)}
            guard fsync(fd)==0 else {throw CocoaError(.fileWriteUnknown)}
            try directoryBinding.synchronizeDirectories(["layout-operations","native"],beforeRootSync:beforeRootSync)
        }
        return proof
    }
    /// Atomically keep/create the original unknown and revoke all future admission
    /// of its ID. A fence is neither a saved nor a rejected business result.
    public func seal(_ intent:Intent, version:Version) throws -> Fence {
        var book=try load()
        if let old=book.receipts[intent.requestID] {
            guard old.matches(intent),old.outcome == "unknown" else {throw CocoaError(.fileReadCorruptFile)}
        }
        if let old=book.fences?[intent.requestID] {return old}
        let fence=Fence(protocolVersion:1,requestID:intent.requestID,identity:intent.identity,base:intent.base,commandHash:intent.commandHash,
            sealID:UUID().uuidString.lowercased(),sealedBy:version,decision:"admission_revoked")
        book.receipts[intent.requestID]=book.receipts[intent.requestID] ?? Receipt(requestID:intent.requestID,identity:intent.identity,base:intent.base,commandHash:intent.commandHash,outcome:"unknown")
        if book.fences == nil {book.fences=[:]}
        book.fences![intent.requestID]=fence
        try save(book)
        return fence
    }

}

/// Admission/receipt service. Does not own a second Workspaces value. All native,
/// sync and legacy edits increment the owning Model generation, including A-B-A.
@MainActor public final class LayoutTransactionService {
    private var journal: LayoutTransactionJournal?
    private let root: String
    private let makeJournal: () throws -> LayoutTransactionJournal
    private let rootBinding: LayoutRootBinding?
    private var completed: [String:(LayoutTransactionJournal.Intent,String)] = [:]
    private var applied: [String:LayoutTransactionJournal.Intent] = [:]
    private var active=0
    private var sealing=false
    private let epoch=UUID().uuidString.lowercased()
    private var resolvedIdentity: (String, LayoutTransactionJournal.Identity)?
    public let usesCoreHostBridge: Bool
    public var rootPath: String { root }
    public init(root: String = Paths.root(), journalFactory: (() throws -> LayoutTransactionJournal)? = nil) {
        self.root=root;self.usesCoreHostBridge = journalFactory == nil;rootBinding=try? LayoutRootBinding(root:root);makeJournal=journalFactory ?? {try LayoutTransactionJournal(root:root)}
    }
    public func checkRoot() throws {
        guard Paths.root() == root,let rootBinding else {throw CocoaError(.fileReadUnknown)}
        try rootBinding.check()
    }
    /// Readers use the same pinned journal identity as transaction admission.
    /// A fresh journal instance could accept a replacement file while this
    /// service and its Model still belong to the original resource.
    public func currentIdentity(account: String) throws -> LayoutTransactionJournal.Identity {
        try checkRoot()
        if journal == nil { journal = try makeJournal() }
        let identity = try journal!.identity(account: account)
        resolvedIdentity = (account, identity)
        return identity
    }

    /// Reading a business projection must not initialize a journal/identity.
    public func existingIdentity(account: String) throws -> LayoutTransactionJournal.Identity? {
        try checkRoot()
        guard let resolvedIdentity, resolvedIdentity.0 == account, let journal else { return nil }
        let actual = try journal.existingIdentity(account: account)
        guard actual == resolvedIdentity.1 else { throw CocoaError(.fileReadUnknown) }
        return actual
    }

    public func handle(_ request: [String:Any], account: @MainActor () -> String,
                       generation: @MainActor () -> UInt64,
                       quiesce: @MainActor () async -> Bool = {false},
                       advance: @MainActor () -> UInt64 = {0},
                       execute: @MainActor (Data) async -> Data) async -> [String:Any] {
        func failure(_ outcome: String) -> [String:Any] {
            ["outcome":outcome,"message":"布局结果尚未确认；请核对原请求。"]
        }
        do {
            try checkRoot()
            if journal == nil {journal=try makeJournal()}
            let journal=journal!
            let identity=try journal.identity(account:account())
            resolvedIdentity = (account(), identity)
            let version=LayoutTransactionJournal.Version(epoch:epoch,generation:String(generation()))
            func object<T:Encodable>(_ value: T) throws -> Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
            func response(_ receipt: LayoutTransactionJournal.Receipt?, layout: Any? = nil, snapshotGeneration: String? = nil) throws -> [String:Any] {
                var result: [String:Any] = ["outcome":receipt?.outcome ?? "unknown",
                    "authority":["protocol":1,"fenceProtocol":1,"identity":try object(identity),"version":try object(LayoutTransactionJournal.Version(epoch:epoch,generation:snapshotGeneration ?? String(generation())))]]
                if let receipt {
                    result["receipt"]=try object(receipt)
                    if let raw=request["intent"],let intent=try? JSONDecoder().decode(LayoutTransactionJournal.Intent.self,from:JSONSerialization.data(withJSONObject:raw)),
                       let fence=try journal.fence(intent) {result["fence"]=try object(fence)}
                }
                if let layout {result["layout"]=layout}
                return result
            }
            guard request["op"] as? String == "layout_transaction", let action=request["action"] as? String,
                  Set(request.keys).isSubset(of:["op","action","intent"]) else {return failure("rejected")}
            if action == "capabilities" {
                guard request["intent"] == nil else {return failure("rejected")}
                let data=await execute(Data("{\"op\":\"query\"}".utf8))
                try journal.checkRoot()
                guard identity == (try journal.identity(account:account())), let raw=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                      let value=raw["value"] as? [String:Any], value["list"] is [Any] else {return failure("rejected")}
                guard let snapshotGeneration=raw["layoutGeneration"] as? String else {return failure("rejected")}
                var result=try response(nil,layout:value,snapshotGeneration:snapshotGeneration);result["outcome"]="saved";return result
            }
            guard ["query","execute","seal"].contains(action), let raw=request["intent"],
                  let intentObject=raw as? [String:Any], Set(intentObject.keys) == ["requestID","identity","base","commandJSON"] else {return failure("rejected")}
            let intent=try JSONDecoder().decode(LayoutTransactionJournal.Intent.self,from:JSONSerialization.data(withJSONObject:raw))
            guard identity == intent.identity else {return failure("unknown")}
            guard UUID(uuidString:intent.requestID) != nil, !intent.base.epoch.isEmpty, UInt64(intent.base.generation) != nil,
                  intent.commandJSON.utf8.count <= 262144,
                  let c=try JSONSerialization.jsonObject(with:Data(intent.commandJSON.utf8)) as? [String:Any],
                  Self.admits(c) else {return failure("rejected")}
            let old=try journal.read(intent)
            if try journal.fence(intent) != nil {return try response(old)}
            if action == "seal" {
                if let old,old.outcome != "unknown" {return try response(old)}
                // No admission/recovery continuation may survive this barrier.
                // The owner lease outlives its Model and failed persistence jobs.
                guard active == 0,!sealing else {return failure("unknown")}
                sealing=true
                defer {sealing=false}
                let before=generation()
                guard await quiesce() else {return failure("unknown")}
                try checkRoot()
                guard identity == (try journal.identity(account:account())),generation() == before,active == 0 else {return failure("unknown")}
                let fencedVersion=LayoutTransactionJournal.Version(epoch:epoch,generation:String(advance()))
                _ = try journal.seal(intent,version:fencedVersion)
                completed.removeValue(forKey:intent.requestID);applied.removeValue(forKey:intent.requestID)
                return try response(journal.read(intent))
            }
            guard !sealing else {return failure("unknown")}
            active += 1
            defer {active -= 1}
            if let old {
                if old.outcome == "unknown", action == "query" {
                    // Only a live executor that remembers applying this exact
                    // operation may finish its receipt after the original ordered
                    // persistence barrier. Restart intentionally loses this proof.
                    if applied[intent.requestID] == intent {
                        let data=await execute(Data("{\"op\":\"query\"}".utf8))
                        try journal.checkRoot()
                        guard identity == (try journal.identity(account:account())) else {return failure("unknown")}
                        if let raw=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                           let value=raw["value"] as? [String:Any],value["list"] is [Any] {
                            completed[intent.requestID]=(intent,"saved")
                        }
                    }
                    if let (original,outcome)=completed[intent.requestID],original == intent {
                        return try response(journal.settle(intent,outcome:outcome))
                    }
                }
                return try response(old)
            }
            // No receipt is NEVER terminal, even if the desired value already exists.
            if action == "query" {return try response(nil)}
            let command=Data(intent.commandJSON.utf8)
            guard let c=try JSONSerialization.jsonObject(with:command) as? [String:Any],
                  Self.admits(c) else {return failure("rejected")}
            _ = try journal.begin(intent)
            if intent.base != version {
                completed[intent.requestID]=(intent,"rejected")
                return try response(journal.settle(intent,outcome:"rejected"))
            }
            // No suspension occurs between the generation check and the owning
            // Model's synchronous validation/mutation before its persistence await.
            let data=await execute(command)
            try journal.checkRoot()
            guard Paths.root() == root, identity == (try journal.identity(account:account())) else {return failure("unknown")}
            let result=try JSONSerialization.jsonObject(with:data) as? [String:Any]
            if let value=result?["value"] as? [String:Any], value["list"] is [Any] {
                completed[intent.requestID]=(intent,"saved")
                guard let snapshotGeneration=result?["layoutGeneration"] as? String else {return failure("unknown")}
                return try response(journal.settle(intent,outcome:"saved"),layout:value,snapshotGeneration:snapshotGeneration)
            }
            if result?["outcome"] as? String == "rejected" {
                completed[intent.requestID]=(intent,"rejected")
                return try response(journal.settle(intent,outcome:"rejected"))
            }
            if result?["outcome"] as? String == "unknown" {applied[intent.requestID]=intent}
            return try response(journal.read(intent))
        } catch { return failure("unknown") }
    }
    private static let operations: Set<String> = ["create_workspace","rename_workspace","delete_workspace","set_workspace_cwd",
        "create_folder","rename_folder","set_folder_cwd","set_folder_remote_cwd","move_folder","delete_folder_tree",
        "move_folder_to_workspace","manage_folder","set_collapsed","set_tag_color","place_node","manage_session",
        "set_workspace_web_profile","set_folder_web_profile","set_right_pane","set_right_pane_fraction"]

    /// These original Kernel operations apply only to external App projection
    /// IDs. They do not grant the legacy single-field path to broker sessions.
    private static func admits(_ c:[String:Any])->Bool {
        guard let op=c["op"] as? String else{return false}
        if operations.contains(op){return true}
        func text(_ v:Any?,max:Int=256)->Bool {
            guard let s=v as? String else{return false}
            return !s.isEmpty && s.utf8.count<=max && !s.contains("\0")
        }
        guard text(c["workspace"]),let id=c["session"] as? String else{return false}
        let parts=id.split(separator:":",omittingEmptySubsequences:false)
        guard parts.count==3,parts[0]=="external",["claude","codex"].contains(String(parts[1])),
              UUID(uuidString:String(parts[2])) != nil else{return false}
        let fields:Set<String>
        switch op {
        case "set_priority":
            fields=["op","workspace","session","value"]
            guard c["value"] is NSNull || (c["value"] as? NSNumber).map({
                String(cString:$0.objCType) != "c" && (0...3).contains($0.intValue) && $0.doubleValue == Double($0.intValue)
            })==true else{return false}
        case "set_status":
            fields=["op","workspace","session","status"]
            guard c["status"] is NSNull || (c["status"] as? String).map({["todo","doing","waiting","done"].contains($0)})==true else{return false}
        case "set_tags":
            fields=["op","workspace","session","tags"]
            guard let tags=c["tags"] as? [String],tags.count<=1024,tags.allSatisfy({text($0,max:512)}) else{return false}
        case "move_to_folder":
            fields=["op","workspace","session","folder"]
            guard c["folder"] is NSNull || text(c["folder"]) else{return false}
        case "unarrange_external":fields=["op","workspace","session"]
        default:return false
        }
        return Set(c.keys)==fields
    }
}
