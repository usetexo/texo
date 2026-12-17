import Foundation
import XCTest
@testable import TexoCore

@MainActor final class NativeAgentLiveRelayTests:XCTestCase {
    private func line(_ value:[String:Any])throws->Data {try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes])+Data([10])}
    private func event(_ n:Int)throws->Data {try line(["type":"assistant_delta","seq":n,"text":"原正文 \(n)"])}
    func testUnobservedNativeGUIWireDoesNotStageOrCopyHistory()throws {
        let relay=NativeAgentLiveRelay();relay.begin(generation:1);relay.append(Data(repeating:65,count:4*1024*1024),generation:1)
        let result=relay.observe(cursor:nil,generation:1,observer:"reader");XCTAssertEqual(result.state,"resync");XCTAssertEqual(result.cursor?.sequence,"0");XCTAssertTrue(result.frames.isEmpty)
    }
    func testInitialTailThenOriginalUTF8RecordAndFragmentedEnvelopeAreRelayedOnce()throws {
        let relay=NativeAgentLiveRelay();relay.begin(generation:1);let start=relay.observe(cursor:nil,generation:1,observer:"reader").cursor!,raw=try event(123)
        relay.append(raw.prefix(5),generation:1);relay.append(raw.dropFirst(5),generation:1)
        let first=relay.observe(cursor:start,generation:1,observer:"reader");XCTAssertEqual(first.frames.count,1);XCTAssertEqual(first.frames[0].sequence,"1");XCTAssertEqual(first.frames[0].data,String(decoding:raw.dropLast(),as:UTF8.self));XCTAssertNotEqual(first.frames[0].sequence,"123")
        let text=String(decoding:try event(124).dropLast(),as:UTF8.self),parts=[String(text.prefix(9)),String(text.dropFirst(9))]
        relay.append(try line(["type":"panel_sync_begin"]),generation:1);for part in parts {relay.append(try line(["type":"panel_sync_part","data":part]),generation:1)}
        XCTAssertTrue(relay.observe(cursor:first.cursor,generation:1,observer:"reader").frames.isEmpty)
        relay.append(try line(["type":"panel_sync_end"]),generation:1);let end=relay.observe(cursor:first.cursor,generation:1,observer:"reader");XCTAssertEqual(end.frames.map(\.data),[text])
    }
    func testOverflowReturnsTailResyncThenOnlyNewFramesAfterThatCursor()throws {
        let relay=NativeAgentLiveRelay(maxQueue:2048,maxFrames:2);relay.begin(generation:1);let start=relay.observe(cursor:nil,generation:1,observer:"r").cursor!
        for n in 1...4 {relay.append(try event(n),generation:1)}
        let lost=relay.observe(cursor:start,generation:1,observer:"r");XCTAssertEqual(lost.state,"resync");XCTAssertEqual(lost.reason,"overflow");XCTAssertTrue(lost.frames.isEmpty);XCTAssertEqual(lost.cursor?.sequence,"4")
        relay.append(try event(5),generation:1);let fresh=relay.observe(cursor:lost.cursor,generation:1,observer:"r");XCTAssertEqual(fresh.frames.count,1);XCTAssertEqual(fresh.frames[0].sequence,"5")
    }
    func testOversizedFragmentIsDiscardedAndNeverReassembledIntoAFullSnapshot()throws {
        let relay=NativeAgentLiveRelay(maxLogical:128);relay.begin(generation:1);let start=relay.observe(cursor:nil,generation:1,observer:"r").cursor!
        relay.append(try line(["type":"panel_sync_begin"]),generation:1)
        for _ in 0..<100 {relay.append(try line(["type":"panel_sync_part","data":String(repeating:"x",count:100)]),generation:1)}
        relay.append(try line(["type":"panel_sync_end"]),generation:1)
        let result=relay.observe(cursor:start,generation:1,observer:"r");XCTAssertEqual(result.state,"resync");XCTAssertEqual(result.reason,"logical-too-large");XCTAssertEqual(result.cursor?.sequence,"1");XCTAssertTrue(result.frames.isEmpty)
        relay.append(try event(6),generation:1);XCTAssertEqual(relay.observe(cursor:result.cursor,generation:1,observer:"r").frames.count,1)
    }
    func testLineAndDanglingInvalidFragmentBudgetsCannotPublishPartialOrInvalidFrames()throws {
        let relay=NativeAgentLiveRelay(maxLine:128,maxLogical:128);relay.begin(generation:1);let start=relay.observe(cursor:nil,generation:1,observer:"r").cursor!
        relay.append(Data(repeating:65,count:5000),generation:1);relay.append(Data([10]),generation:1);relay.append(try event(1),generation:1)
        let oversized=relay.observe(cursor:start,generation:1,observer:"r");XCTAssertEqual(oversized.state,"resync");XCTAssertTrue(oversized.frames.isEmpty)
        relay.append(try line(["type":"panel_sync_part","data":"bad"]),generation:1);relay.append(try line(["type":"panel_sync_end"]),generation:1)
        XCTAssertEqual(relay.observe(cursor:oversized.cursor,generation:1,observer:"r").state,"resync")
    }
    func testGenerationAndCursorABARequireResyncAndOldCallbacksCannotAppend()throws {
        let relay=NativeAgentLiveRelay();relay.begin(generation:1);let old=relay.observe(cursor:nil,generation:1,observer:"r").cursor!;relay.end(generation:1)
        XCTAssertEqual(relay.observe(cursor:old,generation:1,observer:"r").state,"unavailable")
        relay.begin(generation:3);relay.append(try event(9),generation:1);let fresh=relay.observe(cursor:old,generation:3,observer:"r");XCTAssertEqual(fresh.state,"resync");XCTAssertEqual(fresh.cursor?.sequence,"0");XCTAssertNotEqual(fresh.cursor?.epoch,old.epoch)
    }
    func testBatchLimitsAdvanceOnlyReturnedCursorAndPreserveMore()throws {
        let relay=NativeAgentLiveRelay(maxBatchFrames:1);relay.begin(generation:1);let start=relay.observe(cursor:nil,generation:1,observer:"r").cursor!
        relay.append(try event(1),generation:1);relay.append(try event(2),generation:1)
        let a=relay.observe(cursor:start,generation:1,observer:"r");XCTAssertTrue(a.more);XCTAssertEqual(a.cursor?.sequence,"1")
        let b=relay.observe(cursor:a.cursor,generation:1,observer:"r");XCTAssertFalse(b.more);XCTAssertEqual(b.cursor?.sequence,"2")
    }
    func testRetiringOneReaderKeepsOtherReaderAndLastReaderRetirementReleasesQueue()throws {
        let relay=NativeAgentLiveRelay();relay.begin(generation:1);let a=relay.observe(cursor:nil,generation:1,observer:"a").cursor!;_ = relay.observe(cursor:nil,generation:1,observer:"b")
        relay.removeObserver("a");relay.append(try event(1),generation:1);XCTAssertEqual(relay.observe(cursor:a,generation:1,observer:"b").frames.count,1)
        relay.removeObserver("b");relay.append(Data(repeating:65,count:1024*1024),generation:1);let next=relay.observe(cursor:a,generation:1,observer:"c");XCTAssertEqual(next.state,"resync");XCTAssertEqual(next.cursor?.sequence,"0")
    }
}
