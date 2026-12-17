import CoreFoundation
import Darwin
import Foundation

/// Filter only replies to the finite runtime-read requests before the legacy
/// BrokerDecoder/JSON materialization. Normal broker traffic is byte-preserved.
/// The fixed Core writes Envelope.seq first (texo-proto/broker.rs); an unknown
/// envelope cannot become a trusted runtime reply and times out without input.
public struct RuntimeDraftFrames {
    public enum Failure:Error,Equatable,Sendable {case tooLarge}
    public struct Reply:Sendable {public let sequence:UInt64;public let result:Result<Data,Failure>}
    public struct Batch:Sendable {public var legacy=Data();public var replies:[Reply]=[]}
    private enum Mode {case header,normal,limited(UInt64),discard}
    private var mode=Mode.header
    private var prefix=Data(),limited=Data()
    private let maxBytes:Int
    public private(set) var peakBufferedBytes=0
    public init(maxBytes:Int=8*1024*1024) {self.maxBytes=max(0,maxBytes)}
    private func sequence()->UInt64? {
        // At most128 bytes are parsed. Payload bodies are never decoded here.
        guard prefix.last==44 || prefix.last==125 else {return nil}
        let bytes=Data(prefix.dropLast())+Data([125])
        guard let value=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],Set(value.keys)==["seq"],
              let number=value["seq"] as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f","d"].contains(String(cString:number.objCType)) else {return nil}
        return UInt64(number.stringValue)
    }
    private mutating func body(_ pointer:UnsafePointer<UInt8>,count:Int,batch:inout Batch) {
        guard count>0 else {return}
        switch mode {
        case .normal:batch.legacy.append(pointer,count:count)
        case .limited(let sequence):
            if count>maxBytes-limited.count {limited.removeAll(keepingCapacity:false);mode = .discard;batch.replies.append(.init(sequence:sequence,result:.failure(.tooLarge)))}
            else {limited.append(pointer,count:count);peakBufferedBytes=max(peakBufferedBytes,limited.count)}
        default:break
        }
    }
    private mutating func segment(_ pointer:UnsafePointer<UInt8>,count:Int,bounded:(UInt64)->Bool,batch:inout Batch) {
        var at=0
        if case .header=mode {
            while at<count {
                let byte=pointer[at];prefix.append(byte);at+=1
                if byte==44 || byte==125 || prefix.count>=128 {
                    let header=prefix
                    if let number=sequence(),bounded(number) {
                        mode = .limited(number)
                        header.withUnsafeBytes {raw in if let base=raw.bindMemory(to:UInt8.self).baseAddress {body(base,count:raw.count,batch:&batch)}}
                    } else {mode = .normal;batch.legacy.append(prefix)}
                    prefix.removeAll(keepingCapacity:true);break
                }
            }
        }
        if at<count {body(pointer+at,count:count-at,batch:&batch)}
    }
    public mutating func ingest(_ data:Data,bounded:Set<UInt64>)->Batch {
        ingest(data,isBounded:{bounded.contains($0)})
    }
    /// A monotonically increasing typed watermark needs no lifetime ID set.
    /// Every old reply is bounded except a still-waiting original legacy read.
    /// Completed legacy duplicates have no remaining consumer and may safely
    /// take this bounded path too. Typed timeouts never erase their boundary.
    public mutating func ingest(_ data:Data,boundedThrough:UInt64,legacyPending:Set<UInt64>)->Batch {
        ingest(data,isBounded:{$0<=boundedThrough && !legacyPending.contains($0)})
    }
    private mutating func ingest(_ data:Data,isBounded:@escaping (UInt64)->Bool)->Batch {
        var batch=Batch()
        data.withUnsafeBytes {raw in
            guard let base=raw.bindMemory(to:UInt8.self).baseAddress else {return}
            var at=0
            while at<raw.count {
                let hit=memchr(base+at,10,raw.count-at).map {UnsafeRawPointer($0)-UnsafeRawPointer(base)}
                let end=hit ?? raw.count
                segment(base+at,count:end-at,bounded:isBounded,batch:&batch)
                guard let hit else {break}
                switch mode {
                case .header:batch.legacy.append(prefix);batch.legacy.append(10)
                case .normal:batch.legacy.append(10)
                case .limited(let number):batch.replies.append(.init(sequence:number,result:.success(limited)))
                case .discard:break
                }
                prefix.removeAll(keepingCapacity:true);limited.removeAll(keepingCapacity:false);mode = .header;at=hit+1
            }
        }
        return batch
    }
}
