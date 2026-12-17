import Foundation
import CryptoKit
import Darwin

public struct SettingsAuthority: Codable, Equatable, Sendable {
    public var resource: String
    public var generation: UInt64
}
public struct SettingsIntent: Codable, Sendable {
    public var requestID: String
    public var resource: String
    public var generation: UInt64
    public var commandJSON: String
    public var commandHash: String
}
public struct SettingsSnapshot: Sendable {
    public let settings: AppSettings
    public let authority: SettingsAuthority
    public let stamp: WorkspacesStore.Stamp?
    public var receiptGeneration:UInt64? = nil
    public var receiptOutcome:String? = nil
}
/// Same document/lock contract as settings_transactions.rs. No second preference store.
public enum SettingsTransactions {
    private static let key = "_ctxSettingsTransactions"
    private static let processLock = NSLock()
    public struct Failure: Error, LocalizedError { public let message:String; public var errorDescription:String? {message} }
    private static func locked<T>(_ url:URL,_ body:() throws -> T) throws -> T {
        processLock.lock();defer{processLock.unlock()}
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let fd=open(url.deletingPathExtension().appendingPathExtension("lock").path,O_CREAT|O_RDWR,0o600)
        guard fd>=0 else {throw Failure(message:"设置锁无法打开")};defer{close(fd)}
        guard flock(fd,LOCK_EX)==0 else{throw Failure(message:"设置锁无法取得")};defer{flock(fd,LOCK_UN)}
        return try body()
    }
    private static func object(_ url:URL) throws -> [String:Any] {
        guard FileManager.default.fileExists(atPath:url.path) else{return [:]}
        let data=try Data(contentsOf:url)
        guard data.count<=16*1024*1024,let root=try JSONSerialization.jsonObject(with:data) as? [String:Any] else{throw Failure(message:"设置文件损坏；原文件已保留")}
        return root
    }
    private static func meta(_ root:[String:Any]) throws -> [String:Any]? {
        guard let value=root[key] else{return nil}
        guard let m=value as? [String:Any],let version=m["version"] as? NSNumber,CFGetTypeID(version) != CFBooleanGetTypeID(),version.doubleValue==1,
              let resource=m["resource"] as? String,resource.count==32,resource.allSatisfy({$0.isHexDigit}),
              let n=m["generation"] as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue>=0,n.doubleValue<=9_007_199_254_740_991,n.doubleValue.rounded()==n.doubleValue,
              m["receipts"] is [String:Any] else{throw Failure(message:"设置收据损坏；不能当作首次启动")}
        for(id,value) in m["receipts"] as! [String:Any] {
            guard let r=value as? [String:Any],r["requestID"] as? String==id,r["resource"] as? String==resource,
                  let hash=r["commandHash"] as? String,hash.count==64,hash.allSatisfy({$0.isHexDigit}),
                  let base=r["base"] as? NSNumber,let generation=r["generation"] as? NSNumber,
                  CFGetTypeID(base) != CFBooleanGetTypeID(),CFGetTypeID(generation) != CFBooleanGetTypeID(),
                  base.doubleValue>=0,base.doubleValue<=9_007_199_254_740_991,base.doubleValue.rounded()==base.doubleValue,generation.doubleValue.rounded()==generation.doubleValue,
                  generation.doubleValue>0,generation.uint64Value<=n.uint64Value,
                  (r["outcome"] as? String=="fenced" || (r["outcome"] as? String=="applied" ? base.uint64Value+1==generation.uint64Value:base.uint64Value+1 != generation.uint64Value)),
                  ["applied","conflict","fenced"].contains(r["outcome"] as? String ?? "") else {throw Failure(message:"设置终态收据损坏")}
        }
        return m
    }
    private static func initialized(_ root:[String:Any]) throws -> [String:Any] {
        var root=root
        if try meta(root)==nil {root[key]=["version":1,"resource":UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased(),"generation":0,"receipts":[String:Any]() ]}
        return root
    }
    private static func write(_ root:[String:Any],_ url:URL) throws {
        let data=try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
        guard data.count<=16*1024*1024 else{throw Failure(message:"设置收据容量已满；未删除历史收据")}
        let temp=url.appendingPathExtension(UUID().uuidString+".tmp")
        defer{try? FileManager.default.removeItem(at:temp)}
        let fd=open(temp.path,O_CREAT|O_EXCL|O_WRONLY,0o600);guard fd>=0 else{throw Failure(message:"设置临时文件无法创建")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        try handle.write(contentsOf:data);try handle.synchronize();try handle.close()
        guard rename(temp.path,url.path)==0 else{throw Failure(message:"设置未能原子替换")}
        let directory=open(url.deletingLastPathComponent().path,O_RDONLY);guard directory>=0 else{throw Failure(message:"设置目录无法确认")};defer{close(directory)}
        guard fsync(directory)==0 else{throw Failure(message:"设置持久化结果尚未确认")}
    }
    private static func confirmDurability(_ url:URL) throws {
        let file=try FileHandle(forWritingTo:url);defer{try? file.close()};try file.synchronize()
        let directory=open(url.deletingLastPathComponent().path,O_RDONLY);guard directory>=0 else{throw Failure(message:"设置目录无法确认")};defer{close(directory)}
        guard fsync(directory)==0 else{throw Failure(message:"设置持久化结果尚未确认")}
    }
    private static func snapshot(_ root:[String:Any],_ url:URL) throws -> SettingsSnapshot {
        let m=try meta(root)!,authority=SettingsAuthority(resource:m["resource"] as! String,generation:(m["generation"] as! NSNumber).uint64Value)
        var settings=try JSONDecoder().decode(AppSettings.self,from:JSONSerialization.data(withJSONObject:root))
        settings.storageVersion=authority;return SettingsSnapshot(settings:settings,authority:authority,stamp:AppSettingsStore.stamp(for:url))
    }
    public static func read(_ url:URL) throws -> SettingsSnapshot {
        try locked(url) {let original=try object(url),root=try initialized(original);if original[key]==nil{try write(root,url)};return try snapshot(root,url)}
    }
    public static func intent(patch:[String:Any],base:SettingsAuthority,id:String=UUID().uuidString) throws -> SettingsIntent {
        let data=try JSONSerialization.data(withJSONObject:patch,options:[.sortedKeys,.withoutEscapingSlashes]),text=String(decoding:data,as:UTF8.self)
        let digest=SHA256.hash(data:Data("\(base.resource)\n\(base.generation)\n\(text)".utf8)).map{String(format:"%02x",$0)}.joined()
        return SettingsIntent(requestID:id,resource:base.resource,generation:base.generation,commandJSON:text,commandHash:digest)
    }
    public static func fields(_ value:AppSettings) throws -> [String:Any] {
        try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as! [String:Any]
    }
    public static func changes(from:AppSettings,to:AppSettings) throws -> [String:Any] {
        let a=try fields(from),b=try fields(to);var result=[String:Any]()
        for k in Set(a.keys).union(b.keys) where !NSDictionary(dictionary:["v":a[k] ?? NSNull()]).isEqual(to:["v":b[k] ?? NSNull()]) {result[k]=b[k] ?? NSNull()}
        return result
    }
    /// A terminal receipt and preference mutation are one rename, under the shared lock.
    public static func execute(_ intent:SettingsIntent,url:URL) throws -> SettingsSnapshot {
        let result=try transact(intent,url:url,fencing:false)
        guard result.receiptOutcome=="applied" else{throw Failure(message:result.receiptOutcome=="fenced" ? "原请求已封存；草稿保留，请检查后重新应用":"设置已被外部修改；本机草稿保留，请重新应用")}
        return result
    }
    /// Explicit, idempotent recovery. A prior terminal receipt always wins; an
    /// absent ID is fenced atomically without applying any preference fields.
    public static func fence(_ intent:SettingsIntent,url:URL) throws -> SettingsSnapshot {
        try transact(intent,url:url,fencing:true)
    }
    private static func transact(_ intent:SettingsIntent,url:URL,fencing:Bool) throws -> SettingsSnapshot {
        try locked(url) {
            let original=try object(url)
            if fencing, try meta(original)==nil {throw Failure(message:"原设置来源无法确认；没有封存或重建设置文件")}
            var root=try initialized(original),m=try meta(root)!,receipts=m["receipts"] as! [String:Any]
            guard m["resource"] as? String==intent.resource else{throw Failure(message:"设置来源已经改变；草稿保留")}
            guard intent.generation<=9_007_199_254_740_991,!intent.requestID.isEmpty,intent.requestID.count<=80,
                  intent.requestID.utf8.allSatisfy({(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45}),
                  intent.commandJSON.utf8.count<=32768,
                  let patch=try JSONSerialization.jsonObject(with:Data(intent.commandJSON.utf8)) as? [String:Any],!patch.isEmpty,
                  SHA256.hash(data:Data("\(intent.resource)\n\(intent.generation)\n\(intent.commandJSON)".utf8)).map({String(format:"%02x",$0)}).joined()==intent.commandHash
            else{throw Failure(message:"设置请求摘要或字段不符")}
            if let receipt=receipts[intent.requestID] as? [String:Any] {
                guard receipt["commandHash"] as? String==intent.commandHash,(receipt["base"] as? NSNumber)?.uint64Value==intent.generation else{throw Failure(message:"设置请求ID已绑定其它改动")}
                try confirmDurability(url)
                var result=try snapshot(root,url);result.receiptGeneration=(receipt["generation"] as? NSNumber)?.uint64Value;result.receiptOutcome=receipt["outcome"] as? String;return result
            }
            guard receipts.count<16384,let generation=m["generation"] as? NSNumber,generation.uint64Value<9_007_199_254_740_991 else{throw Failure(message:"设置收据容量已满")}
            let applied = !fencing && generation.uint64Value==intent.generation,next=generation.uint64Value+1
            let outcome=fencing ? "fenced":applied ? "applied":"conflict"
            if applied {for(k,v) in patch {guard k != key else{throw Failure(message:"保留字段")};root[k]=v}}
            receipts[intent.requestID]=["requestID":intent.requestID,"commandHash":intent.commandHash,"resource":intent.resource,"base":intent.generation,"outcome":outcome,"generation":next]
            m["generation"]=next;m["receipts"]=receipts;root[key]=m;try write(root,url)
            var result=try snapshot(root,url);result.receiptGeneration=next;result.receiptOutcome=outcome;return result
        }
    }
    /// Query only: neither a matching value nor a missing receipt proves completion.
    public static func receipt(_ intent:SettingsIntent,url:URL) throws -> String? {
        try locked(url) {
            let root=try object(url)
            guard let m=try meta(root),m["resource"] as? String==intent.resource,
                  let receipts=m["receipts"] as? [String:Any],let r=receipts[intent.requestID] as? [String:Any] else{return nil}
            guard r["commandHash"] as? String==intent.commandHash,(r["base"] as? NSNumber)?.uint64Value==intent.generation else{throw Failure(message:"原设置请求收据身份不符")}
            try confirmDurability(url)
            return r["outcome"] as? String
        }
    }
}

/// Native preferences keep ordered edits off the UI thread; a failed head never gets overtaken.
public final class SettingsPersistence: @unchecked Sendable {
    public struct SaveFailure: Sendable {
        public let message:String
        public let canFence:Bool
    }
    public typealias Completion = @Sendable (SettingsSnapshot?,SaveFailure?) -> Void
    private struct Job {let before:AppSettings;let after:AppSettings;let completed:Completion;var intent:SettingsIntent?}
    private let queue=DispatchQueue(label:"ctx.settings.persistence",qos:.utility,autoreleaseFrequency:.workItem)
    private let url:URL
    private var jobs=[Job]()
    private var blocked=false
    private static let activity=DispatchGroup()
    public static func waitForPendingIO(timeout:TimeInterval)->Bool{activity.wait(timeout:.now()+timeout) == .success}
    private var lastAfter:AppSettings?
    private var lastOrigin:SettingsAuthority?
    private var lastAuthority:SettingsAuthority?
    public init(url:URL=AppSettingsStore.defaultURL()){self.url=url}
    public func enqueue(before:AppSettings,after:AppSettings,completed:@escaping Completion) {
        Self.activity.enter()
        queue.async {defer{Self.activity.leave()};self.jobs.append(Job(before:before,after:after,completed:completed));if !self.blocked {self.drain()}}
    }
    private func drain() {
        while !jobs.isEmpty {
            let stop: Bool = autoreleasepool {
                do {
                    if jobs[0].intent==nil {
                        let j=jobs[0],base=(j.before==lastAfter && j.before.storageVersion==lastOrigin) ? lastAuthority:j.before.storageVersion
                        guard let base else{throw SettingsTransactions.Failure(message:"设置来源尚未确认；草稿保留")}
                        jobs[0].intent=try SettingsTransactions.intent(patch:SettingsTransactions.changes(from:j.before,to:j.after),base:base)
                    }
                    let result=try SettingsTransactions.execute(jobs[0].intent!,url:url),j=jobs.removeFirst()
                    lastAfter=j.after;lastOrigin=j.before.storageVersion;lastAuthority=SettingsAuthority(resource:result.authority.resource,generation:result.receiptGeneration ?? result.authority.generation);j.completed(result,nil)
                    return false
                } catch {blocked=true;jobs[0].completed(nil,failure(error,jobs[0]));return true}
            }
            if stop { return }
        }
    }
    private func failure(_ error:Error,_ job:Job) -> SaveFailure {
        var terminal=false
        if let original=job.intent {terminal=(try? SettingsTransactions.receipt(original,url:url)) != nil}
        let canFence=job.intent != nil && !terminal
        return SaveFailure(message:canFence ? "原保存结果尚未确认；可封存未执行的原请求，再检查草稿。已完成的结果保持不变。\n"+error.localizedDescription:error.localizedDescription,canFence:canFence)
    }
    /// Deliberate action from the fixed feedback slot; never an automatic retry.
    public func fence() {
        Self.activity.enter()
        queue.async {
            defer{Self.activity.leave()}
            guard self.blocked,let first=self.jobs.first,let original=first.intent else{return}
            do {
                let result=try SettingsTransactions.fence(original,url:self.url)
                if result.receiptOutcome=="applied" {self.blocked=false;self.drain()}
                else {first.completed(nil,SaveFailure(message:result.receiptOutcome=="fenced" ? "原请求已封存，迟到执行不会更改设置；草稿保留，请检查后重新应用。":"原请求已被外部改动拒绝；草稿保留，请检查后重新应用。",canFence:false))}
            } catch{first.completed(nil,self.failure(error,first))}
        }
    }
    /// Explicit user action: rebase the union of retained edits, never automatic recovery.
    public func reapply() {
        Self.activity.enter()
        queue.async {
            defer{Self.activity.leave()}
            guard let first=self.jobs.first,let last=self.jobs.last else{return}
            do {
                if let original=first.intent {
                    guard let outcome=try SettingsTransactions.receipt(original,url:self.url) else{throw SettingsTransactions.Failure(message:"原保存终态尚未确认；草稿保留，不能重新提交")}
                    if outcome=="applied" {self.blocked=false;self.drain();return}
                }
                let current=try SettingsTransactions.read(self.url);var patch=[String:Any]()
                for j in self.jobs {for(k,v) in try SettingsTransactions.changes(from:j.before,to:j.after){patch[k]=v}}
                var fields=try SettingsTransactions.fields(current.settings);for(k,v)in patch{fields[k]=v}
                var after=try JSONDecoder().decode(AppSettings.self,from:JSONSerialization.data(withJSONObject:fields));after.storageVersion=current.authority
                self.jobs=[Job(before:current.settings,after:after,completed:last.completed,intent:try SettingsTransactions.intent(patch:patch,base:current.authority))]
                self.blocked=false;self.drain()
            } catch{first.completed(nil,self.failure(error,first))}
        }
    }
}
