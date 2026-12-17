import Foundation
import os

/// Additional bounded staging of actual Native connection NDJSON. No cache,
/// local echo, transport, history reader or input capability is owned here.
@MainActor public final class NativeAgentLiveRelay {
    public struct Cursor:Codable,Equatable,Sendable {
        public let epoch,sequence:String
        public init(epoch:String,sequence:String) {self.epoch=epoch;self.sequence=sequence}
    }
    public struct Frame:Encodable,Equatable,Sendable {
        public let sequence,data:String
    }
    public struct Batch:Sendable {
        public let state:String
        public let cursor:Cursor?
        public let frames:[Frame]
        public let more:Bool
        public let reason:String?
        public static func unavailable(_ reason:String)->Self {Self(state:"unavailable",cursor:nil,frames:[],more:false,reason:reason)}
    }
    private struct Entry {let sequence:UInt64;let data:Data}
    private let maxLine,maxLogical,maxQueue,maxFrames,maxBatch,maxBatchFrames:Int
    private var epoch=UUID().uuidString.lowercased()
    private var generation:UInt64=0,sequence:UInt64=0,floor:UInt64=0
    private var connected=false,droppingLine=false,droppingEnvelope=false
    private var line=Data(),fragment:Data?,entries:[Entry]=[]
    private var bytes=0
    private var observers=Set<String>()
    private let observerPresence=OSAllocatedUnfairLock(initialState:false)
    public nonisolated var hasObservers:Bool { observerPresence.withLock { $0 } }
    private var lastGap="overflow"
    public init(maxLine:Int=256*1024,maxLogical:Int=512*1024,maxQueue:Int=2*1024*1024,maxFrames:Int=256,maxBatch:Int=512*1024,maxBatchFrames:Int=64) {
        precondition([maxLine,maxLogical,maxQueue,maxFrames,maxBatch,maxBatchFrames].allSatisfy {$0>0})
        self.maxLine=maxLine;self.maxLogical=maxLogical;self.maxQueue=maxQueue;self.maxFrames=maxFrames;self.maxBatch=maxBatch;self.maxBatchFrames=maxBatchFrames
    }
    public func begin(generation:UInt64) {
        self.generation=generation;connected=generation>0;epoch=UUID().uuidString.lowercased();sequence=0;floor=0
        entries.removeAll();bytes=0;line.removeAll();fragment=nil;droppingLine=false;droppingEnvelope=false;lastGap="connection";observers.removeAll()
        observerPresence.withLock { $0 = false }
    }
    public func end(generation:UInt64) {
        guard self.generation==generation else {return};connected=false;entries.removeAll();bytes=0;line.removeAll();fragment=nil;droppingLine=false;droppingEnvelope=false;observers.removeAll()
        observerPresence.withLock { $0 = false }
    }
    private func advance() {
        if sequence==UInt64.max {epoch=UUID().uuidString.lowercased();sequence=0;floor=0;entries.removeAll();bytes=0}
        sequence+=1
    }
    private func gap(_ reason:String) {
        advance();floor=sequence;entries.removeAll();bytes=0;lastGap=reason
    }
    public func append(_ data:Data,generation:UInt64) {
        guard connected,self.generation==generation,!observers.isEmpty else {return}
        var at=data.startIndex
        while at<data.endIndex {
            let end=data[at...].firstIndex(of:10) ?? data.endIndex,part=data[at..<end]
            if !droppingLine {
                if part.count>maxLine-line.count {gap("frame-too-large");line.removeAll();fragment=nil;droppingLine=true;droppingEnvelope=true}
                else {line.append(part)}
            }
            if end<data.endIndex {
                if !droppingLine {acceptLine(line)}
                line.removeAll(keepingCapacity:true);droppingLine=false;at=data.index(after:end)
            }else{at=end}
        }
    }
    private func acceptLine(_ data:Data) {
        guard !data.isEmpty else {return}
        guard let raw=try? JSONSerialization.jsonObject(with:data) as? [String:Any],let type=raw["type"] as? String else {fragment=nil;droppingEnvelope=false;gap("invalid-frame");return}
        switch type {
        case "panel_sync_begin":
            if fragment != nil || droppingEnvelope {gap("fragment")}
            fragment=Data();droppingEnvelope=false
        case "panel_sync_part":
            if droppingEnvelope {return}
            guard var pending=fragment,let part=raw["data"] as? String else {fragment=nil;droppingEnvelope=true;gap("fragment");return}
            guard part.utf8.count<=maxLogical-pending.count else {fragment=nil;droppingEnvelope=true;gap("logical-too-large");return}
            pending.append(contentsOf:part.utf8);fragment=pending
        case "panel_sync_end":
            if droppingEnvelope {droppingEnvelope=false;fragment=nil;return}
            guard let complete=fragment else {gap("fragment");return};fragment=nil;acceptEnvelope(complete)
        default:
            if fragment != nil || droppingEnvelope {fragment=nil;droppingEnvelope=false;gap("fragment")}
            acceptEnvelope(data)
        }
    }
    private func acceptEnvelope(_ data:Data) {
        guard data.count<=maxLogical,data.count<=maxQueue,data.count<=maxBatch else {gap("logical-too-large");return}
        guard let raw=try? JSONSerialization.jsonObject(with:data) as? [String:Any],raw["type"] is String,String(data:data,encoding:.utf8) != nil else {gap("invalid-frame");return}
        // Do not retain the larger reusable line/fragment allocation for every
        // small record. Queue accounting owns a compact copy of these bytes.
        let compact=data.withUnsafeBytes {Data(bytes:$0.baseAddress!,count:$0.count)}
        advance();entries.append(Entry(sequence:sequence,data:compact));bytes+=data.count
        while bytes>maxQueue || entries.count>maxFrames {let old=entries.removeFirst();bytes-=old.data.count;floor=old.sequence;lastGap="overflow"}
    }
    public func removeObserver(_ id:String) {
        observers.remove(id);guard observers.isEmpty else {return}
        observerPresence.withLock { $0 = false }
        entries.removeAll();bytes=0;line.removeAll();fragment=nil;droppingLine=false;droppingEnvelope=false;epoch=UUID().uuidString.lowercased();sequence=0;floor=0
    }
    public func observe(cursor:Cursor?,generation:UInt64,observer:String)->Batch {
        guard connected,self.generation==generation else {return Batch(state:"unavailable",cursor:nil,frames:[],more:false,reason:"connection")}
        guard !observer.isEmpty,observer.utf8.count<=256,observers.contains(observer)||observers.count<128 else {return Batch(state:"unavailable",cursor:nil,frames:[],more:false,reason:"capacity")}
        observers.insert(observer)
        observerPresence.withLock { $0 = true }
        let tail=Cursor(epoch:epoch,sequence:String(sequence))
        guard let cursor else {return Batch(state:"resync",cursor:tail,frames:[],more:false,reason:"initial")}
        guard RuntimeDraftRead.equal(cursor.epoch,epoch),let after=UInt64(cursor.sequence),String(after)==cursor.sequence,after<=sequence else {return Batch(state:"resync",cursor:tail,frames:[],more:false,reason:"cursor")}
        guard after>=floor else {return Batch(state:"resync",cursor:tail,frames:[],more:false,reason:lastGap)}
        var result:[Frame]=[],size=0,last=after
        for entry in entries where entry.sequence>after {
            guard result.count<maxBatchFrames,size+entry.data.count<=maxBatch else {break}
            result.append(Frame(sequence:String(entry.sequence),data:String(decoding:entry.data,as:UTF8.self)));size+=entry.data.count;last=entry.sequence
        }
        return Batch(state:"live",cursor:Cursor(epoch:epoch,sequence:String(last)),frames:result,more:last<sequence,reason:nil)
    }
}
