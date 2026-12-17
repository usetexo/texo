import Foundation

/// Durable cross-storage identity. This is metadata, never an executable retry.
public struct SessionCreationIntent: Codable, Equatable, Sendable {
    public var resource:String? = nil
    public var requestID: String
    public var workspace: String?
    public var folder: String?
    public init(requestID:String = UUID().uuidString.lowercased(), workspace:String?, folder:String? = nil) {
        self.requestID=requestID;self.workspace=workspace;self.folder=folder
    }
    private enum CodingKeys: String, CodingKey { case resource, requestID, workspace, folder }
    private enum BrokerCodingKeys: String, CodingKey { case requestID = "requestId" }
    public init(from decoder: any Decoder) throws {
        let stored = try decoder.container(keyedBy: CodingKeys.self)
        let broker = try decoder.container(keyedBy: BrokerCodingKeys.self)
        let storedID = try stored.decodeIfPresent(String.self, forKey: .requestID)
        let brokerID = try broker.decodeIfPresent(String.self, forKey: .requestID)
        if let storedID, let brokerID, storedID != brokerID {
            throw DecodingError.dataCorruptedError(forKey: .requestID, in: broker,
                debugDescription: "Conflicting creation request identities")
        }
        requestID = try brokerID ?? storedID ?? broker.decode(String.self, forKey: .requestID)
        resource = try stored.decodeIfPresent(String.self, forKey: .resource)
        workspace = try stored.decodeIfPresent(String.self, forKey: .workspace)
        folder = try stored.decodeIfPresent(String.self, forKey: .folder)
    }
    /// The broker uses serde camelCase; the existing local ledger uses requestID.
    var brokerJSON: [String: Any] {
        var value: [String: Any] = ["requestId": requestID]
        if let resource { value["resource"] = resource }
        if let workspace { value["workspace"] = workspace }
        if let folder { value["folder"] = folder }
        return value
    }
    public var placement:SessionCreationPlacement? {workspace.map {.init(workspace:$0,folder:folder)}}
}
public struct SessionCreationReceipt:Decodable,Equatable,Sendable {
    public var intent:SessionCreationIntent
    public var session:String
    public var status:String
    public var error:String?
}

/// Platform durability adapter. Records contain no executable specification; recovery
/// can only query a resource host. Account scope prevents a later login adopting an old job.
public final class SessionCreationIntentStore: @unchecked Sendable {
    public struct Pending:Codable,Equatable,Sendable {
        public var intent:SessionCreationIntent
        public var account:String
        public var target:String?
        public var tags:Set<String>
        public init(intent:SessionCreationIntent,account:String,target:String?,tags:Set<String>) {
            self.intent=intent;self.account=account;self.target=target;self.tags=tags
        }
    }
    private let root:String
    public init(root:String = Paths.root()) {self.root=root}
    public func pending(account:String) throws -> [Pending] {try apply(["op":"pending","account":account])}
    public func prepare(_ pending:Pending) throws {_ = try apply(["op":"prepare","entry":LayoutKernel.object(pending)])}
    public func complete(_ requestID:String) throws {_ = try apply(["op":"complete","requestID":requestID])}
    private func apply(_ action:[String:Any]) throws -> [Pending] {
        try LayoutKernel.call("intents",["root":root,"action":action],as:[Pending].self)
    }
}
