import TexoCore
import CryptoKit
import CoreFoundation
import Foundation

/// Finite adapter only. Inventory, Vault/tombstones, cache and processes remain
/// owned by WorkspaceModel/RemoteCoreInstaller. No remote configuration store.
@MainActor final class WebRemoteSettings {
    struct Binding {
        let nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String
        var json:[String:Any] {["nativeEpoch":nativeEpoch,"resource":resource,"client":client,"window":window,"document":document,"source":source,"workspace":workspace]}
    }
    struct Snapshot {
        let rows:[[String:Any]],ready:Bool,accountEpoch:String,coreBuild:String
        var revision:String {
            let values=rows.map {row in row.filter {$0.key != "job"}}
            let bytes=(try? JSONSerialization.data(withJSONObject:values,options:[.sortedKeys,.withoutEscapingSlashes])) ?? Data()
            return WebRemoteSettings.hash(bytes)
        }
        var json:[String:Any] {["ready":ready,"rows":rows,"coreBuild":coreBuild]}
    }
    struct Operation {
        let kind:String,name:String,host:String?,displayName:String?,connected:Bool?
    }
    enum Outcome {
        case returned,rejected(String),unknown(String)
        var state:String {switch self {case .returned:"returned";case .rejected:"rejected";case .unknown:"unknown"}}
        var message:String? {switch self {case .returned:nil;case let .rejected(v),let .unknown(v):v}}
    }
    private struct Receipt {
        let scope:[String:Any],requestID:String,digest:String,kind:String
        var outcome:String,message:String?
        var json:[String:Any] {["requestID":requestID,"originalEpoch":scope["nativeEpoch"]!,"window":scope["window"]!,"kind":kind,"digest":digest,"originalScope":scope,"outcome":outcome]}
    }
    private let snapshot:@MainActor ()throws->Snapshot
    private let mutate:@MainActor (Operation,@escaping @MainActor ()throws->Void)async->Outcome
    private let install:@MainActor (String,String,@escaping @MainActor ()throws->Void,@escaping @MainActor (Bool)->Void)->Bool
    private var receipts:[String:Receipt]=[:]
    private var busy=false
    init(snapshot:@escaping @MainActor ()throws->Snapshot,
         mutate:@escaping @MainActor (Operation,@escaping @MainActor ()throws->Void)async->Outcome,
         install:@escaping @MainActor (String,String,@escaping @MainActor ()throws->Void,@escaping @MainActor (Bool)->Void)->Bool) {
        self.snapshot=snapshot;self.mutate=mutate;self.install=install
    }
    nonisolated private static func hash(_ bytes:Data)->String {SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()}
    private func fields(_ v:[String:Any],_ keys:Set<String>)throws {guard Set(v.keys)==keys else {throw CocoaError(.coderInvalidValue)}}
    private func text(_ v:Any?,max:Int,empty:Bool=true)throws->String {
        guard let s=v as? String,s.utf8.count<=max,empty || !s.isEmpty else {throw CocoaError(.coderInvalidValue)};return s
    }
    private func uuid(_ v:Any?)throws->String {
        let s=try text(v,max:36,empty:false);guard let id=UUID(uuidString:s),id.uuidString.lowercased()==s else {throw CocoaError(.coderInvalidValue)};return s
    }
    private func parse(_ raw:Any?)throws->Operation {
        guard let o=raw as? [String:Any] else {throw CocoaError(.coderInvalidValue)}
        let kind=try text(o["kind"],max:16,empty:false),name=try text(o["name"],max:256,empty:false)
        var host:String?,displayName:String?,connected:Bool?
        switch kind {
        case "rename":
            try fields(o,["kind","name","displayName"]);let value=try text(o["displayName"],max:4096)
            guard value==value.trimmingCharacters(in:.whitespacesAndNewlines) else {throw CocoaError(.coderInvalidValue)};displayName=value
        case "connection":
            try fields(o,["kind","name","connected"])
            guard let b=o["connected"] as? NSNumber,CFGetTypeID(b)==CFBooleanGetTypeID() else {throw CocoaError(.coderInvalidValue)};connected=b.boolValue
        case "remove","install":try fields(o,["kind","name"])
        default:throw CocoaError(.coderInvalidValue)
        }
        return Operation(kind:kind,name:name,host:host,displayName:displayName,connected:connected)
    }
    private func scope(_ binding:Binding,_ value:Snapshot)->[String:Any] {
        var s=binding.json;s["accountEpoch"]=value.accountEpoch;s["revision"]=value.revision;return s
    }
    private func finishInstall(_ request:String,scope:[String:Any],ok:Bool) {
        guard var r=receipts[request],NSDictionary(dictionary:r.scope).isEqual(to:scope),r.outcome=="pending" else {return}
        r.outcome=ok ? "succeeded":"failed";r.message=ok ? nil:"原安装进程未成功，请查看该任务的输出。";receipts[request]=r
    }
    func handle(_ binding:Binding,command:[String:Any],validate:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        try validate();let before=try snapshot(),currentScope=scope(binding,before)
        let stillOriginal:@MainActor ()throws->Void = { [self] in
            try validate()
            guard try snapshot().accountEpoch==before.accountEpoch else {throw CocoaError(.fileReadUnknown)}
        }
        guard let action=command["action"] as? String else {throw CocoaError(.coderInvalidValue)}
        var receipt:Receipt?
        switch action {
        case "read":try fields(command,["action"])
        case "query":
            try fields(command,["action","requestID","originalEpoch"])
            let request=try uuid(command["requestID"]),epoch=try uuid(command["originalEpoch"])
            if let r=receipts[request] {
                guard r.scope["nativeEpoch"] as? String==epoch,
                      ["resource","client","window","source","workspace","accountEpoch"].allSatisfy({r.scope[$0] as? String==currentScope[$0] as? String}) else {throw CocoaError(.fileReadUnknown)}
                receipt=r
            }
        case "execute":
            try fields(command,["action","requestID","scope","operation"])
            let request=try uuid(command["requestID"]),operation=try parse(command["operation"])
            guard let original=command["scope"] as? [String:Any] else {throw CocoaError(.coderInvalidValue)}
            let scopeParts:[String]=["nativeEpoch","resource","client","window","document","source","workspace","accountEpoch","revision"].map {original[$0] as? String ?? ""}
            let operationParts:[String]=[operation.kind,operation.name,operation.host ?? "",operation.displayName ?? "",operation.connected.map{String($0)} ?? ""]
            let parts=scopeParts+operationParts
            let digest=Self.hash(Data(parts.map{String($0.utf8.count)+":"+$0}.joined(separator:"|").utf8))
            if let r=receipts[request] {
                guard r.digest==digest,NSDictionary(dictionary:r.scope).isEqual(to:original) else {throw CocoaError(.fileReadUnknown)}
                receipt=r
            } else {
                guard NSDictionary(dictionary:original).isEqual(to:currentScope),receipts.count<4096 else {throw CocoaError(.fileReadUnknown)}
                var r=Receipt(scope:currentScope,requestID:request,digest:digest,kind:operation.kind,outcome:"pending",message:nil)
                // Reserve before any suspension/process start. Replayed UUIDs can
                // only observe this exact receipt, including a still-running job.
                receipts[request]=r
                let row=before.rows.first {$0["name"] as? String==operation.name}
                let invalidTarget=operation.kind != "add" && (row==nil || row?["isSelf"] as? Bool==true && operation.kind != "rename")
                if busy || !before.ready || invalidTarget || operation.kind=="install" && !Self.canInstall(row!) {
                    r.outcome="rejected";r.message="原机器或连接状态已变化，请重新读取后确认。";receipts[request]=r
                } else if operation.kind=="install" {
                    try stillOriginal()
                    let started=install(operation.name,request,stillOriginal,{[weak self] ok in self?.finishInstall(request,scope:currentScope,ok:ok)})
                    if !started, var pending=receipts[request],pending.outcome=="pending" {pending.outcome="rejected";pending.message="该机器已有安装任务，请查看原任务进度。";receipts[request]=pending}
                } else {
                    busy=true
                    let outcome=await mutate(operation,stillOriginal)
                    busy=false
                    r.outcome=outcome.state;r.message=outcome.message;receipts[request]=r
                }
                receipt=receipts[request]
            }
        default:throw CocoaError(.coderInvalidValue)
        }
        // Keep the original receipt even if its document/source retires while
        // awaiting IO, but never publish a late projection into a new source.
        try stillOriginal();let after=try snapshot()
        return ["scope":scope(binding,after),"projection":after.json,"operation":receipt?.json as Any? ?? NSNull(),"message":receipt?.message.map{String($0.prefix(4096))} as Any? ?? NSNull()]
    }
    private static func canInstall(_ row:[String:Any])->Bool {
        guard row["isSelf"] as? Bool != true,(row["job"] as? [String:Any])?["phase"] as? String != "running",let state=row["state"] as? [String:Any] else {return false}
        return row["isRelay"] as? Bool==true && state["kind"] as? String=="up"
    }
    static func row(_ remote:Remote,label:String,mismatch:String?,job:RemoteCoreInstaller.Job?)->[String:Any] {
        let kind:String,build:String?,message:String?
        switch remote.state {
        case .down:kind="down";build=nil;message=nil
        case .connecting:kind="connecting";build=nil;message=nil
        case let .up(value,_,_):kind="up";build=value;message=nil
        case let .failed(value):kind="failed";build=nil;message=value
        }
        var jobValue:Any=NSNull()
        if let job {
            let phase:String
            switch job.phase {case .running:phase="running";case .succeeded:phase="succeeded";case .failed:phase="failed"}
            jobValue=["id":job.id,"phase":phase,"latest":String(job.latest.prefix(4096)),"tail":job.tail.suffix(8).map{String($0.prefix(4096))}]
        }
        return ["name":remote.name,"host":remote.host,"label":label,"isSelf":remote.isSelf,"isRelay":remote.isRelay,
                "state":["kind":kind,"build":build as Any? ?? NSNull(),"message":message.map{String($0.prefix(4096))} as Any? ?? NSNull()],"mismatch":mismatch as Any? ?? NSNull(),"job":jobValue]
    }
}
