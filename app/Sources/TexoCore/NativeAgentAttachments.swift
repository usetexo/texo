import Foundation

/// Attachment bytes and file reading remain solely in the original Model.
/// This ledger holds finite authorization and operation results, never files.
@MainActor public final class NativeAgentAttachments {
    public typealias Scope=NativeAgentConnection.Scope
    public struct Item:Codable,Equatable,Sendable {
        public let id,name,mime,channel:String
        public let bytes:Int
        public init(id:String,name:String,mime:String,channel:String,bytes:Int) {self.id=id;self.name=name;self.mime=mime;self.channel=channel;self.bytes=bytes}
        public var valid:Bool {UUID(uuidString:id)?.uuidString.lowercased()==id && !name.isEmpty && name.utf8.count<=4096 && !name.contains("\0") && !mime.isEmpty && !mime.contains("\0") && mime.utf8.count<=256 && ["images","files"].contains(channel) && (0...20*1024*1024).contains(bytes)}
    }
    public struct Queue:Codable,Equatable,Sendable {
        public let epoch,revision:String
        public let items:[Item]
        public let images,files,loading:Bool
        public let perFileBytes:Int,totalBytes:Int?
        public init(epoch:String,revision:UInt64,items:[Item],images:Bool,files:Bool,loading:Bool,perFileBytes:Int,totalBytes:Int?) {self.epoch=epoch;self.revision=String(revision);self.items=items;self.images=images;self.files=files;self.loading=loading;self.perFileBytes=perFileBytes;self.totalBytes=totalBytes}
        public var canPick:Bool {images || files}
        public var valid:Bool {UUID(uuidString:epoch) != nil && UInt64(revision).map {String($0)==revision} == true && items.count<=8 && Set(items.map(\.id)).count==items.count && items.allSatisfy(\.valid) && perFileBytes>0 && (totalBytes.map {$0>0} ?? true)}
        private enum CodingKeys:String,CodingKey {case epoch,revision,items,images,files,loading,perFileBytes,totalBytes}
        public func encode(to encoder:any Encoder)throws {var c=encoder.container(keyedBy:CodingKeys.self);try c.encode(epoch,forKey:.epoch);try c.encode(revision,forKey:.revision);try c.encode(items,forKey:.items);try c.encode(images,forKey:.images);try c.encode(files,forKey:.files);try c.encode(loading,forKey:.loading);try c.encode(perFileBytes,forKey:.perFileBytes);try c.encode(totalBytes,forKey:.totalBytes)}
    }
    public struct Request:Codable,Equatable,Sendable {
        public let requestID,operation:String
        public let attachmentID:String?
        public init(requestID:String,operation:String,attachmentID:String?=nil) {self.requestID=requestID;self.operation=operation;self.attachmentID=attachmentID}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && (operation=="pick" ? attachmentID==nil:operation=="remove" && attachmentID.map {UUID(uuidString:$0)?.uuidString.lowercased()==$0} == true)}
        private enum CodingKeys:String,CodingKey {case requestID,operation,attachmentID}
        public func encode(to encoder:any Encoder)throws {var c=encoder.container(keyedBy:CodingKeys.self);try c.encode(requestID,forKey:.requestID);try c.encode(operation,forKey:.operation);try c.encode(attachmentID,forKey:.attachmentID)}
    }
    public struct ImportResult:Sendable {
        public let addedIDs:[String],complete:Bool
        public init(addedIDs:[String],complete:Bool) {self.addedIDs=addedIDs;self.complete=complete}
    }
    public struct Reply:Encodable,Sendable {
        public let state:String,queue:Queue?,access:NativeAgentConnection.Access?,request:Request?,targetHash:String?
        public let addedIDs:[String],removedID:String?
        public let kind="native-agent-attachments-v1",lifetime="native-process"
        public init(_ state:String,queue:Queue?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,targetHash:String?=nil,addedIDs:[String]=[],removedID:String?=nil) {self.state=state;self.queue=queue;self.access=access;self.request=request;self.targetHash=targetHash;self.addedIDs=addedIDs;self.removedID=removedID}
        private enum CodingKeys:String,CodingKey {case kind,lifetime,state,queue,access,request,targetHash,addedIDs,removedID}
        public func encode(to encoder:any Encoder)throws {var c=encoder.container(keyedBy:CodingKeys.self);try c.encode(kind,forKey:.kind);try c.encode(lifetime,forKey:.lifetime);try c.encode(state,forKey:.state);try c.encode(queue,forKey:.queue);try c.encode(access,forKey:.access);try c.encode(request,forKey:.request);try c.encode(targetHash,forKey:.targetHash);try c.encode(addedIDs,forKey:.addedIDs);try c.encode(removedID,forKey:.removedID)}
    }
    private struct Record {let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target;var state="reserved",payloadHash:String?,addedIDs:[String]=[],removedID:String?}
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    public func client(_ id:String)->String? {records[id]?.access.scope.client}
    public func known(_ id:String)->Bool {records[id] != nil}
    private func original(_ scope:Scope,_ access:NativeAgentConnection.Access,_ request:Request)->Record? {
        let a=scope,b=access.scope
        guard scope.valid,a.nativeEpoch==b.nativeEpoch,a.resource==b.resource,a.client==b.client,a.window==b.window,a.source==b.source,a.workspace==b.workspace,request.valid,let r=records[request.requestID],r.access==access,r.request==request else {return nil};return r
    }
    public func query(scope:Scope,access:NativeAgentConnection.Access,request:Request)->Reply {
        guard let r=original(scope,access,request) else {return .init("unknown")}
        return .init(r.state,access:access,request:request,targetHash:r.target.digest,addedIDs:r.addedIDs,removedID:r.removedID)
    }
    public func target(scope:Scope,access:NativeAgentConnection.Access,request:Request)->NativeAgentConnection.Target? {original(scope,access,request)?.target}
    public func reserve(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target)->Bool {
        guard request.valid,scope==access.scope,!known(request.requestID),records.count<capacity else {return false}
        records[request.requestID]=Record(access:access,request:request,target:target);return true
    }
    /// Only the private trusted Main picker route supplies this one-shot payload.
    /// A repeated UUID cannot replace its selected file grant or apply twice.
    public func begin(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,payloadHash:String)->Bool {
        guard var r=original(scope,access,request),scope==access.scope,r.target==target,r.state=="reserved",r.payloadHash==nil,request.operation=="pick",payloadHash.count==64 else {return false}
        r.payloadHash=payloadHash;r.state="reading";records[request.requestID]=r;return true
    }
    public func finish(scope:Scope,access:NativeAgentConnection.Access,request:Request,result:ImportResult) {
        guard var r=original(scope,access,request),r.state=="reading" else {return}
        r.state=result.complete ? "finished":"partial";r.addedIDs=result.addedIDs;records[request.requestID]=r
    }
    public func cancelled(scope:Scope,access:NativeAgentConnection.Access,request:Request) {
        guard var r=original(scope,access,request),r.state=="reserved",request.operation=="pick" else {return};r.state="cancelled";records[request.requestID]=r
    }
    public func removed(scope:Scope,access:NativeAgentConnection.Access,request:Request,removed:Bool) {
        guard var r=original(scope,access,request),r.state=="reserved",request.operation=="remove" else {return};r.state=removed ? "finished":"unknown";r.removedID=removed ? request.attachmentID:nil;records[request.requestID]=r
    }
}
