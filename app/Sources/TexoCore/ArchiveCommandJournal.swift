import Foundation

/// Device-local operation receipts, never a second session or layout inventory.
/// Preparing/cancelling a confirmation does not write. An accepted operation is
/// query-only forever: reconnecting or opening a window cannot replay it.
public final class ArchiveCommandJournal {
    public struct Intent: Codable, Equatable, Sendable {
        public let requestID: String
        public let target: String
        public let machine: String
        public let session: String
        public let created: UInt64
        public let resource: String?
        public let operation: String
        public let workspace: String?
        public let documents: [String]
        public var moveDocuments: Bool
        public var folder: String?
        public init(requestID: String, target: String, machine: String, session: String,
                    created: UInt64, resource: String?, operation: String, workspace: String?,
                    documents: [String], moveDocuments: Bool = false, folder: String? = nil) {
            self.requestID=requestID; self.target=target; self.machine=machine; self.session=session
            self.created=created; self.resource=resource; self.operation=operation; self.workspace=workspace
            self.documents=documents; self.moveDocuments=moveDocuments; self.folder=folder
        }
    }
    public struct Receipt: Codable, Equatable, Sendable {
        public let intent: Intent
        public var outcome: String
        public init(intent: Intent, outcome: String) { self.intent=intent; self.outcome=outcome }
    }
    private let directory: URL
    public init(root: String = Paths.root()) {
        directory=URL(fileURLWithPath:root).appendingPathComponent("archives/command-receipts",isDirectory:true)
    }
    private func file(_ id: String) throws -> URL {
        guard UUID(uuidString:id) != nil else { throw CocoaError(.fileReadCorruptFile) }
        return directory.appendingPathComponent(id.lowercased()+".json")
    }
    public func read(_ id: String) throws -> Receipt? {
        let path=try file(id)
        guard FileManager.default.fileExists(atPath:path.path) else { return nil }
        let receipt=try JSONDecoder().decode(Receipt.self,from:Data(contentsOf:path))
        guard receipt.intent.requestID.lowercased()==id.lowercased() else {throw CocoaError(.fileReadCorruptFile)}
        return receipt
    }
    /// The owning main-actor service serializes admission and writes before IO.
    public func begin(_ intent: Intent) throws -> Receipt {
        if let old=try read(intent.requestID) {
            guard old.intent==intent else {throw CocoaError(.fileReadCorruptFile)}
            return old
        }
        let receipt=Receipt(intent:intent,outcome:"unknown")
        try write(receipt)
        return receipt
    }
    public func write(_ receipt: Receipt) throws {
        let path=try file(receipt.intent.requestID)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try JSONEncoder().encode(receipt).write(to:path,options:.atomic)
    }
}
