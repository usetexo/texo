import Foundation

/// Finite settings projection and permanent dispatch identities. A business
/// setting observation is never proof that an input UUID was consumed.
@MainActor public final class NativeAgentSelection {
    public struct State:Codable,Equatable,Sendable {
        public let epoch:String
        public let model,effort,permission:String?
        public let models,efforts,permissions,enabled,turnPending,runtimePending:[String]
        public let busy,ongoing,configuring,catalogLoading:Bool
        public let modelSequence,permissionSequence,errorSequence,catalogSequence:String
        public let errorControl:String?
        public init(epoch:String,model:String?,effort:String?,permission:String?,models:[String],efforts:[String],permissions:[String],enabled:[String],turnPending:[String],runtimePending:[String],busy:Bool,ongoing:Bool,configuring:Bool,catalogLoading:Bool,modelSequence:UInt64,permissionSequence:UInt64,errorSequence:UInt64,catalogSequence:UInt64,errorControl:String?) {
            self.epoch=epoch;self.model=model;self.effort=effort;self.permission=permission;self.models=models;self.efforts=efforts;self.permissions=permissions;self.enabled=enabled;self.turnPending=turnPending;self.runtimePending=runtimePending;self.busy=busy;self.ongoing=ongoing;self.configuring=configuring;self.catalogLoading=catalogLoading;self.modelSequence=String(modelSequence);self.permissionSequence=String(permissionSequence);self.errorSequence=String(errorSequence);self.catalogSequence=String(catalogSequence);self.errorControl=errorControl
        }
        private enum CodingKeys:String,CodingKey {case epoch,model,effort,permission,models,efforts,permissions,enabled,turnPending,runtimePending,busy,ongoing,configuring,catalogLoading,modelSequence,permissionSequence,errorSequence,catalogSequence,errorControl}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(epoch,forKey:.epoch);try v.encode(model,forKey:.model);try v.encode(effort,forKey:.effort);try v.encode(permission,forKey:.permission);try v.encode(models,forKey:.models);try v.encode(efforts,forKey:.efforts);try v.encode(permissions,forKey:.permissions);try v.encode(enabled,forKey:.enabled);try v.encode(turnPending,forKey:.turnPending);try v.encode(runtimePending,forKey:.runtimePending);try v.encode(busy,forKey:.busy);try v.encode(ongoing,forKey:.ongoing);try v.encode(configuring,forKey:.configuring);try v.encode(catalogLoading,forKey:.catalogLoading);try v.encode(modelSequence,forKey:.modelSequence);try v.encode(permissionSequence,forKey:.permissionSequence);try v.encode(errorSequence,forKey:.errorSequence);try v.encode(catalogSequence,forKey:.catalogSequence);try v.encode(errorControl,forKey:.errorControl)}
        public var valid:Bool {token(epoch) && [model,effort,permission].allSatisfy {$0.map(token) ?? true} && [models,efforts,permissions].allSatisfy {$0.count<=512 && Set($0).count==$0.count && $0.allSatisfy(token)} && enabled.allSatisfy {operations.contains($0)} && Set(enabled).count==enabled.count && [turnPending,runtimePending].allSatisfy {$0.allSatisfy {controls.contains($0)} && Set($0).count==$0.count} && [modelSequence,permissionSequence,errorSequence,catalogSequence].allSatisfy(decimal) && (errorControl==nil || ["model","permission"].contains(errorControl!)) && (try? JSONEncoder().encode(self).count).map {$0<=65536} == true}
        public func values(_ operation:String)->[String] {switch operation {case "model":models;case "effort":efforts;case "permission":permissions;default:[]}}
        public func sequence(_ operation:String)->String {operation=="models" ? catalogSequence:operation=="permission" ? permissionSequence:modelSequence}
        public func selected(_ operation:String)->String? {operation=="model" ? model:operation=="effort" ? effort:operation=="permission" ? permission:nil}
    }
    public struct Request:Codable,Equatable,Sendable {
        public let requestID,operation:String
        public let value:String?
        public let basis:State
        public init(requestID:String,operation:String,value:String?,basis:State) {self.requestID=requestID;self.operation=operation;self.value=value;self.basis=basis}
        private enum CodingKeys:String,CodingKey {case requestID,operation,value,basis}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(requestID,forKey:.requestID);try v.encode(operation,forKey:.operation);try v.encode(value,forKey:.value);try v.encode(basis,forKey:.basis)}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && operations.contains(operation) && basis.valid && basis.enabled.contains(operation) && (operation=="models" ? value==nil:value.map {basis.values(operation).contains($0)} == true) && (try? JSONEncoder().encode(self).count).map {$0<=98304} == true}
    }
    public struct Business:Codable,Equatable,Sendable {
        public let epoch,operation,sequence,outcome:String
        public let value:String?
        public let source="original-native-model-v1"
        public init(epoch:String,operation:String,sequence:String,outcome:String,value:String?) {self.epoch=epoch;self.operation=operation;self.sequence=sequence;self.outcome=outcome;self.value=value}
        private enum CodingKeys:String,CodingKey {case epoch,operation,sequence,outcome,value,source}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(epoch,forKey:.epoch);try v.encode(operation,forKey:.operation);try v.encode(sequence,forKey:.sequence);try v.encode(outcome,forKey:.outcome);try v.encode(value,forKey:.value);try v.encode(source,forKey:.source)}
    }
    public struct Reply:Encodable,Sendable {
        public let state:String,view:State?,targetHash:String?,access:NativeAgentConnection.Access?,request:Request?,business:Business?
        public let kind="native-agent-selection-control-v1",lifetime="native-process"
        public init(_ state:String,view:State?=nil,targetHash:String?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,business:Business?=nil) {self.state=state;self.view=view;self.targetHash=targetHash;self.access=access;self.request=request;self.business=business}
        private enum CodingKeys:String,CodingKey {case state,view,targetHash,access,request,business,kind,lifetime}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(view,forKey:.view);try v.encode(targetHash,forKey:.targetHash);try v.encode(access,forKey:.access);try v.encode(request,forKey:.request);try v.encode(business,forKey:.business);try v.encode(kind,forKey:.kind);try v.encode(lifetime,forKey:.lifetime)}
    }
    nonisolated private static let operations=["model","effort","permission","models"],controls=["model","effort","permission"]
    nonisolated private static func token(_ value:String)->Bool {!value.isEmpty && value.utf8.count<=512 && !value.contains("\0")}
    nonisolated private static func decimal(_ value:String)->Bool {UInt64(value).map {String($0)==value && $0<=9_007_199_254_740_991} ?? false}
    private struct Record {let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target}
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    public func known(_ id:String)->Bool {records[id] != nil}
    public func claim(scope:NativeAgentConnection.Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target)->Bool {
        guard scope==access.scope,scope.valid,request.valid,access.expires>Date().timeIntervalSince1970,!known(request.requestID),records.count<capacity else {return false}
        records[request.requestID]=Record(access:access,request:request,target:target);return true
    }
    public func original(scope:NativeAgentConnection.Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target)->Bool {
        let a=scope,b=access.scope
        guard a.valid,a.nativeEpoch==b.nativeEpoch,a.resource==b.resource,a.client==b.client,a.window==b.window,a.source==b.source,a.workspace==b.workspace,request.valid,let r=records[request.requestID] else {return false}
        return r.access==access && r.request==request && r.target==target
    }
    public func observation(_ request:Request,view:State)->Business? {
        guard request.valid,view.valid,view.epoch==request.basis.epoch else {return nil}
        let op=request.operation
        if UInt64(view.sequence(op))!>UInt64(request.basis.sequence(op))!,op=="models" ? !view.catalogLoading:view.selected(op)==request.value {return .init(epoch:view.epoch,operation:op,sequence:view.sequence(op),outcome:op=="models" ? "catalog":"selected",value:op=="models" ? nil:view.selected(op))}
        if op != "models",UInt64(view.errorSequence)!>UInt64(request.basis.errorSequence)!,view.errorControl==(op=="permission" ? "permission":"model") {return .init(epoch:view.epoch,operation:op,sequence:view.errorSequence,outcome:"error",value:nil)}
        return nil
    }
}
