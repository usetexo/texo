import Foundation
import XCTest
@testable import TexoCore

final class RuntimeDraftProofReadTests:XCTestCase {
    private typealias Read=RuntimeDraftRead
    private var origin:Read.Origin {.init(machine:"local",source:.init(resource:"Core-root",root:"inode",incarnation:"Core-A"),session:"abc123",created:7,kind:"agent_stream")}
    private let baseline=Read.Baseline(epoch:"history-A",sequence:10)
    private var query:Read.ProofQuery {.consumed(baseline:baseline,requestID:"request-A",textHash:Read.hash(" exact e\u{301}\n "))}
    private func object<T:Encodable>(_ value:T)throws->Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
    private func data(_ value:Any)throws->Data {try JSONSerialization.data(withJSONObject:value)}
    private func reply()throws->[String:Any] {
        ["seq":3,"res":"runtime_draft_proof","origin":try object(origin),"baseline":["epoch":"history-A","sequence":"12"],"proof":["epoch":"history-A","sequence":"11","request_id":"request-A","text_hash":Read.hash(" exact e\u{301}\n ")]]
    }
    func testFiniteRequestsContainOnlyOriginalOriginAndNoTextOrInputAuthority()throws {
        let feature=try JSONSerialization.jsonObject(with:Read.Request.proofFeatures.encoded(sequence:1)) as! [String:Any]
        XCTAssertEqual(Set(feature.keys),["seq","req"]);XCTAssertEqual(feature["req"] as? String,"hello")
        let request=try JSONSerialization.jsonObject(with:Read.Request.proof(origin:origin,query:query).encoded(sequence:2)) as! [String:Any]
        XCTAssertEqual(Set(request.keys),["seq","req","origin","query"])
        XCTAssertEqual(request["req"] as? String,"read_runtime_draft_proof")
        XCTAssertEqual(Set((request["query"] as! [String:Any]).keys),["kind","baseline","request_id","text_hash"])
        XCTAssertNil(request["text"]);XCTAssertNil((request["origin"] as! [String:Any])["host"])
        XCTAssertThrowsError(try Read.Request.proof(origin:origin,query:.consumed(baseline:baseline,requestID:"../bad",textHash:Read.hash("x"))).encoded(sequence:1))
    }
    func testFeatureRequiresOriginalBoundedHelloAndMissingFeatureIsUnsupported()throws {
        let hello:[String:Any]=["res":"hello","pid":123,"build":"fixed-Core","features":["runtime_draft_proof"]]
        XCTAssertTrue(try Read.decodeProofFeature(data(hello)))
        XCTAssertFalse(try Read.decodeProofFeature(data(["res":"hello","pid":123,"build":"old-Core"])))
        XCTAssertFalse(try Read.decodeProofFeature(data(["res":"hello","pid":123,"build":"old-Core","features":["runtime_read"]])))
        for change:[String:Any] in [["pid":true],["features":[true]],["extra":"not-a-capability"],["res":"runtime_read"]] {
            XCTAssertThrowsError(try Read.decodeProofFeature(data(hello.merging(change){_,new in new})))
        }
        XCTAssertThrowsError(try Read.decodeProofFeature(Data(repeating:255,count:16385)))
    }
    func testOriginalScalarProofRetainsExactHashAndSequences()throws {
        let result=try Read.decodeProof(data(reply()),expected:origin,query:query)
        XCTAssertEqual(result.origin,origin);XCTAssertEqual(result.baseline?.sequence,"12")
        XCTAssertEqual(result.proof?.sequence,"11");XCTAssertEqual(result.proof?.requestID,"request-A")
        XCTAssertEqual(result.proof?.textHash,Read.hash(" exact e\u{301}\n "))
        XCTAssertNotEqual(result.proof?.textHash,Read.hash(" exact é\n "))
    }
    func testMissingJournalAndEmptyOriginalJournalRemainDistinct()throws {
        var raw=try reply();raw["baseline"]=NSNull();raw["proof"]=NSNull()
        let missing=try Read.decodeProof(data(raw),expected:origin,query:.baseline)
        XCTAssertNil(missing.baseline);XCTAssertNil(missing.proof)
        raw["baseline"]=["epoch":"history-A","sequence":"0"]
        XCTAssertEqual(try Read.decodeProof(data(raw),expected:origin,query:.baseline).baseline?.sequence,"0")
        raw["proof"]=(try reply())["proof"]
        XCTAssertThrowsError(try Read.decodeProof(data(raw),expected:origin,query:.baseline))
        raw["baseline"]=NSNull()
        XCTAssertThrowsError(try Read.decodeProof(data(raw),expected:origin,query:query))
    }
    func testWrongOriginalIDHashEpochRangeAndExtraFieldsNeverBecomeProof()throws {
        let original=try reply()
        for change:[String:Any] in [["epoch":"other"],["request_id":"other"],["text_hash":Read.hash("other")],["sequence":"10"],["sequence":"13"],["sequence":"011"],["sequence":11],["text":"caller-supplied"]] {
            var raw=original;raw["proof"]=(original["proof"] as! [String:Any]).merging(change){_,new in new}
            XCTAssertThrowsError(try Read.decodeProof(data(raw),expected:origin,query:query))
        }
        for change:[String:Any] in [["baseline":["epoch":"other","sequence":"12"]],["baseline":["epoch":"history-A","sequence":12]],["page":[]],["origin":try object(Read.Origin(machine:"local",source:origin.source,session:origin.session,created:8,kind:origin.kind))]] {
            XCTAssertThrowsError(try Read.decodeProof(data(original.merging(change){_,new in new}),expected:origin,query:query))
        }
    }
    func testDecimalUInt64AboveJavaScriptPrecisionIsNeverDecodedAsFloat()throws {
        let before=UInt64.max-2,event=UInt64.max-1,current=UInt64.max
        var raw=try reply();raw["baseline"]=["epoch":"history-A","sequence":String(current)]
        var proof=raw["proof"] as! [String:Any];proof["sequence"]=String(event);raw["proof"]=proof
        let query=Read.ProofQuery.consumed(baseline:.init(epoch:"history-A",sequence:before),requestID:"request-A",textHash:Read.hash(" exact e\u{301}\n "))
        let result=try Read.decodeProof(data(raw),expected:origin,query:query)
        XCTAssertEqual(result.proof?.sequence,String(event));XCTAssertEqual(result.baseline?.sequence,String(current))
        raw["baseline"]=["epoch":"history-A","sequence":"18446744073709551616"]
        XCTAssertThrowsError(try Read.decodeProof(data(raw),expected:origin,query:query))
    }
    func testSmallReplyLimitRejectsHugeBodyAndEpochBeforeJSONMaterialization()throws {
        XCTAssertThrowsError(try Read.decodeProof(Data(repeating:255,count:11*1024*1024),expected:origin,query:query))
        var raw=try reply();raw["baseline"]=["epoch":String(repeating:"x",count:257),"sequence":"12"]
        XCTAssertThrowsError(try Read.decodeProof(data(raw),expected:origin,query:query))
        XCTAssertThrowsError(try Read.decodeProof(data(reply()),expected:origin,query:query,maxBytes:1))
    }
}
