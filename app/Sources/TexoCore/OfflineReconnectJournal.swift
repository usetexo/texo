import Darwin
import Foundation

/// Receipts only. Never an inventory, remote configuration, or replay queue.
public final class OfflineReconnectJournal {
    public struct Intent: Codable, Equatable, Sendable {
        public let version: Int
        public let requestID, nativeEpoch, resource, source, window, document, workspace: String
        public let nativeID: String
        public let created: UInt64
        public let kind, cacheRevision, targetRevision, operation: String
        public let expires: Double
        public init(requestID: String, nativeEpoch: String, resource: String, source: String, window: String,
                    document: String, workspace: String, nativeID: String, created: UInt64, kind: String,
                    cacheRevision: String, targetRevision: String, expires: Double) {
            version=1;self.requestID=requestID;self.nativeEpoch=nativeEpoch;self.resource=resource;self.source=source
            self.window=window;self.document=document;self.workspace=workspace;self.nativeID=nativeID;self.created=created
            self.kind=kind;self.cacheRevision=cacheRevision;self.targetRevision=targetRevision
            operation="connect-existing-remote";self.expires=expires
        }
    }
    public struct Receipt: Codable, Equatable, Sendable {
        public let intent: Intent
        public let outcome: String
        public init(intent: Intent, outcome: String) { self.intent=intent;self.outcome=outcome }
    }
    private struct Book: Codable { var version=1; var receipts: [String:Receipt]=[:] }
    private let root: String
    private let binding: LayoutRootBinding
    private let beforeSave: (() throws -> Void)?
    private let beforeRootSync: (() throws -> Void)?
    private var uncertain=Set<String>()
    private func sameTarget(_ a: String, _ b: String) -> Bool {
        a.split(separator:"/").first == b.split(separator:"/").first
    }
    private var directory: URL { URL(fileURLWithPath:root).appendingPathComponent("offline-operations") }
    private var file: URL { directory.appendingPathComponent("reconnect.json") }
    public init(root: String = Paths.root(), beforeSave: (() throws -> Void)? = nil, beforeRootSync: (() throws -> Void)? = nil) throws {
        self.root=root;binding=try LayoutRootBinding(root:root);self.beforeSave=beforeSave;self.beforeRootSync=beforeRootSync
    }
    private func check() throws {
        try binding.check()
        try BrowserVaultOwnership.checkPaths(root:root,children:["offline-operations","offline-operations/reconnect.json"])
    }
    private func load() throws -> Book {
        try check()
        guard let bytes=try LocalHistoryFile.read(file,limit:1_048_576) else { return Book() }
        let book=try JSONDecoder().decode(Book.self,from:bytes)
        guard book.version==1,book.receipts.count<=512,book.receipts.allSatisfy({ key,value in
            key==value.intent.requestID && UUID(uuidString:key) != nil && value.intent.version==1 &&
            value.intent.operation=="connect-existing-remote" && ["unknown","acknowledged"].contains(value.outcome) &&
            value.intent.targetRevision.split(separator:"/").count==2 && value.intent.targetRevision.split(separator:"/").allSatisfy({$0.count==64 && $0.allSatisfy(\.isHexDigit)})
        }) else {throw CocoaError(.fileReadCorruptFile)}
        return book
    }
    public func read(_ requestID: String) throws -> Receipt? {
        guard UUID(uuidString:requestID) != nil else {throw CocoaError(.coderInvalidValue)}
        guard let receipt=try load().receipts[requestID] else {return nil}
        return uncertain.contains(requestID) ? Receipt(intent:receipt.intent,outcome:"unknown"):receipt
    }
    public func hasUnknown(targetRevision: String, source: String) throws -> Bool {
        try load().receipts.values.contains { ($0.outcome=="unknown" || uncertain.contains($0.intent.requestID)) && sameTarget($0.intent.targetRevision,targetRevision) && $0.intent.source==source }
    }
    /// Caller checks for a prior receipt first; a prior unknown never executes.
    public func begin(_ intent: Intent) throws -> Receipt {
        var book=try load()
        if let old=book.receipts[intent.requestID] {
            guard old.intent==intent else {throw CocoaError(.fileReadCorruptFile)}
            return old
        }
        guard UUID(uuidString:intent.requestID) != nil,book.receipts.count<512,
              !book.receipts.values.contains(where:{($0.outcome=="unknown" || uncertain.contains($0.intent.requestID)) && sameTarget($0.intent.targetRevision,intent.targetRevision) && $0.intent.source==intent.source})
        else {throw CocoaError(.fileLocking)}
        let receipt=Receipt(intent:intent,outcome:"unknown")
        book.receipts[intent.requestID]=receipt;try save(book);return receipt
    }
    public func acknowledge(_ intent: Intent) throws -> Receipt {
        var book=try load()
        guard book.receipts[intent.requestID]?.intent==intent else {throw CocoaError(.fileReadCorruptFile)}
        let receipt=Receipt(intent:intent,outcome:"acknowledged")
        book.receipts[intent.requestID]=receipt
        do {try save(book)} catch {uncertain.insert(intent.requestID);throw error}
        return receipt
    }
    private func save(_ book: Book) throws {
        try check();try beforeSave?()
        let bytes=try JSONEncoder().encode(book)
        guard bytes.count<=1_048_576 else {throw CocoaError(.fileWriteOutOfSpace)}
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try check()
        let temporary=directory.appendingPathComponent(".write-"+UUID().uuidString)
        let fd=Darwin.open(temporary.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer {Darwin.close(fd);unlink(temporary.path)}
        try bytes.withUnsafeBytes { raw in
            var at=0
            while at<raw.count {
                let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at)
                guard n>0 else {throw CocoaError(.fileWriteUnknown)}
                at+=n
            }
        }
        guard fsync(fd)==0 else {throw CocoaError(.fileWriteUnknown)}
        try check()
        guard rename(temporary.path,file.path)==0 else {throw CocoaError(.fileWriteUnknown)}
        try binding.synchronizeDirectories(["offline-operations"],beforeRootSync:beforeRootSync)
    }
}
