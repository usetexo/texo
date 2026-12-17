import Foundation
import CryptoKit
import Darwin

public struct AgentTaskControlOrigin: Codable, Equatable, Sendable {
    public let window: String
    public let source: String
    public let created: String
    public init(window: String, source: String, created: String) { self.window=window; self.source=source; self.created=created }
}
public struct AgentTaskControlPending: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let seq: UInt64
    public init(id:String,kind:String,seq:UInt64){self.id=id;self.kind=kind;self.seq=seq}
}
public struct AgentTaskControlRequest: Codable, Equatable, Sendable {
    public let request_id: String
    public let runtime_epoch: String
    public let origin: AgentTaskControlOrigin
    public let task_id: String
    public let task_instance: String
    public let task_generation: UInt64
    public let action: String
    public var pending: AgentTaskControlPending?
    public var text: String?
    public var decision: String?
    public var answers: [String:String]?
    public func wire() throws -> [String:Any] { ["type":"task_control","request":try JSONSerialization.jsonObject(with:JSONEncoder().encode(self))] }
    public var query: [String:Any] { ["type":"task_control_query","request_id":request_id,"runtime_epoch":runtime_epoch,"origin":["window":origin.window,"source":origin.source,"created":origin.created]] }
}
public struct AgentTaskControlRecord: Codable, Equatable, Sendable, Identifiable {
    public var id:String { request.request_id }
    public let request:AgentTaskControlRequest
    public let draftKey:String
    public let originalDraft:String?
    public var phase:String
    public var detail:String
    public var admitted:Bool
    public var receiptVersion:Int?
    public var draftRevision:UInt64?
    public var errors:[String]
    public var unresolved:Bool { !["confirmed","rejected"].contains(phase) }
}
public struct AgentTaskControlTarget: Equatable, Sendable {
    public let task:AgentBackgroundTask
    public let epoch:String
    public let origin:AgentTaskControlOrigin
    public let bindingGeneration:UInt64
    public var draftKey:String { [epoch,task.id,task.controlInstance ?? "",task.requestID ?? "",task.requestKind ?? "",String(task.requestSequence ?? 0)].joined(separator:"\u{1f}") }
}
public protocol AgentTaskControlPersisting {
    var current:Bool {get}
    func load() throws -> Data?
    func save(_ data:Data) throws
}
public extension AgentTaskControlPersisting {var current:Bool {true}}
/// Receipts/drafts only. The original TaskManager remains the task authority.
public final class AgentTaskControlFile:AgentTaskControlPersisting {
    private struct Stamp:Equatable {let device:dev_t;let inode:ino_t}
    public let url:URL
    private let root:String
    private let stamp:Stamp?
    private static func identity(_ root:String)->Stamp? {var s=stat();guard lstat(root,&s)==0,(s.st_mode&S_IFMT)==S_IFDIR,s.st_uid==getuid() else{return nil};return .init(device:s.st_dev,inode:s.st_ino)}
    public var current:Bool {stamp != nil && Self.identity(root)==stamp}
    public init(root:String,scope:String) {
        self.root=root;stamp=Self.identity(root)
        let key=SHA256.hash(data:Data(scope.utf8)).map{String(format:"%02x",$0)}.joined()
        url=URL(fileURLWithPath:root).appendingPathComponent("task-control-inputs/\(key).json")
    }
    private func directory(create:Bool)throws->Int32 {
        guard current else{throw CocoaError(.fileReadNoPermission)}
        let rootFD=open(root,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);guard rootFD>=0 else{throw CocoaError(.fileReadUnknown)};defer{close(rootFD)}
        var s=stat();guard fstat(rootFD,&s)==0,Stamp(device:s.st_dev,inode:s.st_ino)==stamp else{throw CocoaError(.fileReadNoPermission)}
        if create && mkdirat(rootFD,"task-control-inputs",0o700) != 0 && errno != EEXIST {throw CocoaError(.fileWriteUnknown)}
        let fd=openat(rootFD,"task-control-inputs",O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        if fd<0 && !create && errno==ENOENT{return -1}
        guard fd>=0 else{throw CocoaError(.fileReadNoPermission)}
        guard current else{close(fd);throw CocoaError(.fileReadNoPermission)}
        if create && fsync(rootFD) != 0 {close(fd);throw CocoaError(.fileWriteUnknown)}
        return fd
    }
    public func load() throws -> Data? {
        let directory=try directory(create:false);guard directory>=0 else{return nil};defer{close(directory)}
        let fd=openat(directory,url.lastPathComponent,O_RDONLY|O_NOFOLLOW)
        if fd<0 && errno==ENOENT{return nil};guard fd>=0 else{throw CocoaError(.fileReadNoPermission)}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? file.close()}
        var s=stat();guard fstat(fd,&s)==0,(s.st_mode&S_IFMT)==S_IFREG else{throw CocoaError(.fileReadCorruptFile)}
        let data=try file.readToEnd();guard current else{throw CocoaError(.fileReadNoPermission)};return data
    }
    public func save(_ data:Data) throws {
        let directory=try directory(create:true);defer{close(directory)}
        let temporary=".input-"+UUID().uuidString
        let fd=openat(directory,temporary,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)}
        defer{close(fd);unlinkat(directory,temporary,0)}
        try data.withUnsafeBytes { bytes in var at=0;while at<bytes.count {let n=Darwin.write(fd,bytes.baseAddress!.advanced(by:at),bytes.count-at);guard n>0 else{throw CocoaError(.fileWriteUnknown)};at+=n} }
        guard fsync(fd)==0,current,renameat(directory,temporary,directory,url.lastPathComponent)==0,fsync(directory)==0,current else{throw CocoaError(.fileWriteUnknown)}
    }
}

/// Single Native input authority. UI projection never edits records or task data.
public final class AgentTaskControlModel {
    private struct Saved:Codable {var version=1;var records:[AgentTaskControlRecord];var drafts:[String:String];var draftVersions:[String:UInt64]?}
    public private(set) var records:[AgentTaskControlRecord]=[]
    public private(set) var drafts:[String:String]=[:]
    public private(set) var problems:[String:String]=[:]
    public private(set) var origin:AgentTaskControlOrigin?
    public private(set) var epoch:String?
    public private(set) var generation:UInt64=0
    private var store:(any AgentTaskControlPersisting)?
    private var draftVersions:[String:UInt64]=[:]
    private var loaded=false
    private var source:String?
    private var created:String?
    public init() {}
    public func configure(source:String,created:String,store:any AgentTaskControlPersisting) {
        guard self.source==nil else{return}
        self.source=source;self.created=created;self.store=store
        do {
            guard let data=try store.load() else{loaded=true;return}
            let saved=try JSONDecoder().decode(Saved.self,from:data)
            guard saved.version==1,saved.records.allSatisfy({$0.request.origin.source==source && $0.request.origin.created==created}) else{throw CocoaError(.fileReadCorruptFile)}
            loaded=true
            drafts=saved.drafts;draftVersions=saved.draftVersions ?? [:]
            records=saved.records.map {record in
                var r=record
                if r.unresolved || (r.request.action=="task_reply" && (r.receiptVersion ?? 0)<2 || r.request.action=="task_stop" && (r.receiptVersion ?? 0)<3) && r.phase=="confirmed" {
                    r.phase="unknown"
                    if let text=r.originalDraft,drafts[r.draftKey]==nil {drafts[r.draftKey]=text}
                }
                if ["unknown","rejected"].contains(r.phase) {
                    let details=r.errors.isEmpty ? [r.detail]:r.errors
                    problems[r.id]=(r.phase=="rejected" ? "后台控制未生效，原草稿已保留。":"后台控制结果尚未确认；请只核对原请求。")+"\n"+details.prefix(20).map{String($0.prefix(2000))}.joined(separator:"\n")
                }
                return r
            }
        } catch {problems["journal"]="原后台请求日志未读取完整，控制未开放：\(error)"}
    }
    public func bind(window:String?,epoch:String?) {
        let next=window.flatMap {w in source.flatMap{s in created.map{AgentTaskControlOrigin(window:w,source:s,created:$0)}}}
        guard next != origin || epoch != self.epoch else{return}
        generation &+= 1;origin=next;self.epoch=epoch
    }
    public func target(_ task:AgentBackgroundTask)->AgentTaskControlTarget? {
        guard store?.current==true,let origin,let epoch,!epoch.isEmpty,task.supportsControl else{return nil}
        return .init(task:task,epoch:epoch,origin:origin,bindingGeneration:generation)
    }
    private func current(_ target:AgentTaskControlTarget,task:AgentBackgroundTask)->Bool {
        guard store?.current==true,target.bindingGeneration==generation,target.origin==origin,target.epoch==epoch else{return false}
        let a=target.task,b=task
        return a.id==b.id && a.controlInstance==b.controlInstance && a.generation==b.generation && a.requestID==b.requestID && a.requestKind==b.requestKind && a.requestSequence==b.requestSequence && b.isLive && b.supportsControl
    }
    public func setDraft(_ text:String,target:AgentTaskControlTarget) {
        guard target.origin.source==source,target.origin.created==created else{return}
        guard drafts[target.draftKey] != text else{return}
        drafts[target.draftKey]=text;draftVersions[target.draftKey,default:0] &+= 1
        do{try persist(records:records,drafts:drafts)}catch{problem("journal","草稿未持久保存，控制未发送",error)}
    }
    public func reserve(target:AgentTaskControlTarget,current task:AgentBackgroundTask,action:String,text:String?=nil)->AgentTaskControlRequest? {
        guard current(target,task:task),journalReady,!records.contains(where:{$0.unresolved && $0.request.runtime_epoch==target.epoch && $0.request.task_instance==task.controlInstance && $0.request.task_id==task.id}),let instance=task.controlInstance,let generation=task.generation else{return nil}
        var request=AgentTaskControlRequest(request_id:UUID().uuidString.lowercased(),runtime_epoch:target.epoch,origin:target.origin,task_id:task.id,task_instance:instance,task_generation:generation,action:action)
        if action=="task_reply" || action=="task_send" && task.requestID != nil {
            guard let id=task.requestID,let kind=task.requestKind,let seq=task.requestSequence,seq>0 else{return nil}
            request.pending = .init(id:id,kind:kind,seq:seq)
        }
        if action=="task_send" {guard task.requestID==nil || task.requestKind=="approval_required",let text,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,text.utf8.count<=32768 else{return nil};request.text=text}
        else if action=="task_reply" {
            if task.requestKind=="approval_required" {guard text=="allow_once" || text=="deny" else{return nil};request.decision=text}
            else {guard task.requestKind=="user_input_required",let text,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,text.utf8.count<=32768 else{return nil};request.answers=["answer":text]}
        } else if action != "task_stop" {return nil}
        let sendingText=request.text ?? request.answers?["answer"]
        let record=AgentTaskControlRecord(request:request,draftKey:target.draftKey,originalDraft:sendingText,phase:"reserved",detail:"Waiting for the runtime to accept",admitted:false,draftRevision:draftVersions[target.draftKey] ?? 0,errors:[])
        do{try persist(records:records+[record],drafts:drafts);records.append(record);return request}
        catch{problem("journal","后台控制未保存，原草稿已保留",error);return nil}
    }
    public func markUnknown(_ id:String?=nil,detail:String) {
        guard records.contains(where:{$0.unresolved && (id==nil || $0.id==id)}) else{return}
        var next=records
        for i in next.indices where next[i].unresolved && (id==nil || next[i].id==id) {
            next[i].phase="unknown";next[i].detail=detail
            if next[i].errors.count<20 && !next[i].errors.contains(detail) {next[i].errors.append(String(detail.prefix(2000)))}
            problems[next[i].id]="后台控制结果尚未确认；请只核对原请求。\n"+next[i].errors.prefix(20).joined(separator:"\n")
        }
        do{try persist(records:next,drafts:drafts);records=next}catch{problem("journal","后台回执未保存，原请求仍待核对",error)}
    }
    public func ingest(_ object:[String:Any]) {
        guard let type=object["type"] as? String,["task_control_receipt","task_control_error"].contains(type) else{return}
        let raw=object["request"] as? [String:Any]
        let id=raw?["request_id"] as? String ?? object["request_id"] as? String
        guard let i=records.firstIndex(where:{$0.id==id}),records[i].unresolved else{return}
        let old=records[i]
        if let raw {
            guard let data=try? JSONSerialization.data(withJSONObject:raw),let request=try? JSONDecoder().decode(AgentTaskControlRequest.self,from:data),request==old.request else{return}
        } else {
            guard object["runtime_epoch"] as? String==old.request.runtime_epoch,let raw=object["origin"] as? [String:Any],let data=try? JSONSerialization.data(withJSONObject:raw),let origin=try? JSONDecoder().decode(AgentTaskControlOrigin.self,from:data),origin==old.request.origin else{return}
        }
        var phase=object["phase"] as? String ?? "unknown"
        let version=object["receipt_version"] as? Int ?? 0
        if type=="task_control_error" || phase=="not_received" || phase=="confirmed" && (old.request.action=="task_reply" && version<2 || old.request.action=="task_stop" && version<3) {phase="unknown"}
        guard ["reserved","admitted","confirmed","rejected","unknown"].contains(phase),!(old.phase=="admitted" && phase=="reserved") else{return}
        var next=records,proposedDrafts=drafts
        next[i].phase=phase;next[i].receiptVersion=version;next[i].admitted = old.admitted || phase=="admitted" || phase=="confirmed"
        next[i].detail=String((object["detail"] as? String ?? object["message"] as? String ?? "原控制尚未确认，请只核对原请求").prefix(2000))
        if ["rejected","unknown"].contains(phase),next[i].errors.count<20,!next[i].errors.contains(next[i].detail) {next[i].errors.append(next[i].detail)}
        if phase=="confirmed",let original=old.originalDraft,proposedDrafts[old.draftKey]==original,(draftVersions[old.draftKey] ?? 0)==(old.draftRevision ?? 0) {proposedDrafts.removeValue(forKey:old.draftKey)}
        do {try persist(records:next,drafts:proposedDrafts);records=next;drafts=proposedDrafts
            if phase=="confirmed" {problems.removeValue(forKey:old.id)}
            else if ["rejected","unknown"].contains(phase){problems[old.id]=(phase=="rejected" ? "后台控制未生效，原草稿已保留。":"后台控制结果尚未确认，请只核对原请求。")+"\n"+next[i].errors.prefix(20).joined(separator:"\n")}
        }catch{problem("journal","后台回执未保存，原请求仍待核对",error)}
    }
    public var journalReady:Bool {store?.current==true && loaded && problems["journal"]==nil && problems["runtime-storage"]==nil}
    public func storageError(_ text:String?) {problems["runtime-storage"]=text;if let text {markUnknown(detail:text)}}
    public func retryJournal() {
        if loaded {do{try persist(records:records,drafts:drafts)}catch{problem("journal","原日志仍未保存，控制未发送",error)}}
        else if let source,let created,let store {self.source=nil;configure(source:source,created:created,store:store)}
    }
    private func persist(records:[AgentTaskControlRecord],drafts:[String:String]) throws {
        guard loaded,let store else{throw CocoaError(.fileWriteNoPermission)}
        try store.save(JSONEncoder().encode(Saved(records:records,drafts:drafts,draftVersions:draftVersions)))
        problems.removeValue(forKey:"journal")
    }
    private func problem(_ source:String,_ message:String,_ error:Error) {let next="\(message)：\(error)";let old=problems[source] ?? "";problems[source]=String((old.isEmpty ? next:old.contains(next) ? old:old+"\n"+next).prefix(4000))}
}
