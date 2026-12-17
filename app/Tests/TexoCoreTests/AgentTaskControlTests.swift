import XCTest
@testable import TexoCore

final class AgentTaskControlTests:XCTestCase {
    final class Store:AgentTaskControlPersisting {
        var data:Data?;var fail=false
        func load() throws -> Data? {data}
        func save(_ data:Data) throws {if fail{throw CocoaError(.fileWriteOutOfSpace)};self.data=data}
    }
    private func task(_ request:String?=nil,seq:UInt64=10,kind:String="user_input_required",instance:String="worker-a")->AgentBackgroundTask {
        var v:[String:Any]=["id":"task-"+String(repeating:"1",count:32),"state":request==nil ? "idle":"waiting","control_version":3,"control_instance":instance,"generation":1]
        if let request {v["pending"]=["request_id":request,"approval_id":request,"type":kind,"seq":seq] as [String:Any]}
        return AgentBackgroundTask(v)!
    }
    private func model(_ store:Store=Store())->AgentTaskControlModel {
        let m=AgentTaskControlModel();m.configure(source:"local/private",created:"123",store:store);m.bind(window:"window-a",epoch:"runtime-a");return m
    }
    private func receipt(_ r:AgentTaskControlRequest,phase:String,version:Int=2)throws->[String:Any] {
        ["type":"task_control_receipt","request":try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)),"phase":phase,"receipt_version":version]
    }
    func testSocketAndAdmissionNeverClearQuestionDraftAndVersionOneCannotConfirm()throws {
        let m=model(),t=task("original"),target=m.target(t)!;m.setDraft("original answer",target:target)
        let r=m.reserve(target:target,current:t,action:"task_reply",text:"original answer")!
        XCTAssertEqual(m.drafts[target.draftKey],"original answer");m.ingest(try receipt(r,phase:"admitted"));XCTAssertEqual(m.drafts[target.draftKey],"original answer")
        m.ingest(try receipt(r,phase:"confirmed",version:1));XCTAssertEqual(m.records[0].phase,"unknown");XCTAssertEqual(m.drafts[target.draftKey],"original answer")
        m.ingest(try receipt(r,phase:"confirmed"));XCTAssertNil(m.drafts[target.draftKey]);XCTAssertEqual(m.records[0].phase,"confirmed")
    }
    func testOtherAnswerIdentityAndLegacyResolutionCannotConfirm()throws {
        let m=model(),t=task("original"),target=m.target(t)!;m.setDraft("keep",target:target);let r=m.reserve(target:target,current:t,action:"task_reply",text:"keep")!
        m.ingest(["type":"user_input_resolved","request_id":"original"]);XCTAssertEqual(m.records[0].phase,"reserved")
        var event=try receipt(r,phase:"confirmed");var raw=event["request"] as! [String:Any];raw["answers"]=["answer":"another"];event["request"]=raw;m.ingest(event);XCTAssertEqual(m.records[0].phase,"reserved");XCTAssertEqual(m.drafts[target.draftKey],"keep")
    }
    func testPendingAndWindowABACannotApproveNewRequest() {
        let m=model(),old=task("A",seq:10),target=m.target(old)!
        XCTAssertNil(m.reserve(target:target,current:task("A",seq:12),action:"task_reply",text:"allow_once"))
        m.bind(window:"B",epoch:"runtime-a");m.bind(window:"window-a",epoch:"runtime-a");XCTAssertNil(m.reserve(target:target,current:old,action:"task_reply",text:"allow_once"))
    }
    func testRestartQueriesOriginalIdentityAndNeverReservesAgain()throws {
        let store=Store(),m=model(store),t=task("q"),target=m.target(t)!;m.setDraft("keep",target:target);let r=m.reserve(target:target,current:t,action:"task_reply",text:"keep")!
        let restored=model(store);XCTAssertEqual(restored.records[0].request,r);XCTAssertEqual(restored.records[0].phase,"unknown");XCTAssertEqual(restored.drafts[target.draftKey],"keep");XCTAssertNil(restored.reserve(target:restored.target(t)!,current:t,action:"task_reply",text:"keep"))
        XCTAssertEqual(r.query["request_id"] as? String,r.request_id)
    }
    func testNewEditOtherTaskAndExplicitRejectionKeepDrafts()throws {
        let m=model(),t=task(),target=m.target(t)!;m.setDraft("old",target:target);let r=m.reserve(target:target,current:t,action:"task_send",text:"old")!;m.setDraft("new edit",target:target);m.ingest(try receipt(r,phase:"confirmed"));XCTAssertEqual(m.drafts[target.draftKey],"new edit")
        let t2=task("next"),target2=m.target(t2)!;m.setDraft("rejected answer",target:target2);let r2=m.reserve(target:target2,current:t2,action:"task_reply",text:"rejected answer")!;m.ingest(try receipt(r2,phase:"rejected"));XCTAssertEqual(m.drafts[target2.draftKey],"rejected answer")
    }
    func testDraftABACannotBeClearedByOriginalReceipt()throws {
        let m=model(),t=task(),target=m.target(t)!;m.setDraft("same",target:target);let r=m.reserve(target:target,current:t,action:"task_send",text:"same")!;m.setDraft("different",target:target);m.setDraft("same",target:target);m.ingest(try receipt(r,phase:"confirmed"));XCTAssertEqual(m.drafts[target.draftKey],"same")
    }
    func testDiskFailureStopsIOAndPreservesOriginalError() {
        let store=Store(),m=model(store),t=task(),target=m.target(t)!;m.setDraft("keep",target:target);store.fail=true
        XCTAssertNil(m.reserve(target:target,current:t,action:"task_send",text:"keep"));XCTAssertEqual(m.drafts[target.draftKey],"keep");XCTAssertNotNil(m.problems["journal"])
        store.fail=false;m.retryJournal();XCTAssertTrue(m.journalReady)
    }
    func testStopRequiresOriginalHandlerReceiptAndOldWorkerTwoStaysReadOnly()throws {
        let m=model(),t=task(),target=m.target(t)!,r=m.reserve(target:target,current:t,action:"task_stop")!
        m.ingest(try receipt(r,phase:"confirmed",version:2));XCTAssertEqual(m.records[0].phase,"unknown")
        m.ingest(try receipt(r,phase:"confirmed",version:3));XCTAssertEqual(m.records[0].phase,"confirmed")
        XCTAssertNil(m.target(AgentBackgroundTask(["id":"legacy-two","state":"running","control_version":2,"control_instance":"w","generation":1])!))
    }
    func testRejectedErrorAndOriginalDraftSurviveNativeRestart()throws {
        let store=Store(),m=model(store),t=task("q"),target=m.target(t)!;m.setDraft("keep answer",target:target)
        let r=m.reserve(target:target,current:t,action:"task_reply",text:"keep answer")!
        var event=try receipt(r,phase:"rejected");event["detail"]="Original pending resolved by another input";m.ingest(event)
        let restored=model(store);XCTAssertEqual(restored.records.first?.phase,"rejected");XCTAssertEqual(restored.drafts[target.draftKey],"keep answer");XCTAssertTrue(restored.problems[r.request_id]?.contains("another input")==true)
    }
    func testCorruptLogCannotBeOverwrittenByDraft() {
        let store=Store();store.data=Data("broken original".utf8);let m=model(store),t=task(),target=m.target(t)!;m.setDraft("keep",target:target);XCTAssertEqual(store.data,Data("broken original".utf8));XCTAssertNil(m.reserve(target:target,current:t,action:"task_send",text:"keep"))
    }
    func testReadOnlyOldWorkersAndMissingOriginNeverGrantTargets() {
        let m=model();XCTAssertNil(m.target(AgentBackgroundTask(["id":"old","state":"running"])!));XCTAssertNil(m.target(AgentBackgroundTask(["id":"provider","state":"running","read_only":true,"control_version":3,"control_instance":"w","generation":1])!))
        m.bind(window:nil,epoch:"runtime-a");XCTAssertNil(m.target(task()))
    }
    func testNativeRootReplacementCannotBorrowOriginalInputJournal()throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),root=base.appendingPathComponent("root"),old=base.appendingPathComponent("old")
        defer{try? FileManager.default.removeItem(at:base)};try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file=AgentTaskControlFile(root:root.path,scope:"private");try file.save(Data("original".utf8));try FileManager.default.moveItem(at:root,to:old);try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        XCTAssertFalse(file.current);XCTAssertThrowsError(try file.save(Data("must not write B".utf8)));XCTAssertThrowsError(try file.load());XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),[])
        try FileManager.default.removeItem(at:root);try FileManager.default.moveItem(at:old,to:root);XCTAssertTrue(file.current);XCTAssertEqual(try file.load(),Data("original".utf8))
    }
    func testNativeFilePersistsOriginalBeforeDispatch()throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file=AgentTaskControlFile(root:root.path,scope:"private"),m=AgentTaskControlModel();m.configure(source:"local/private",created:"123",store:file);m.bind(window:"w",epoch:"runtime-a");let t=task(),target=m.target(t)!;m.setDraft("persist",target:target);let r=m.reserve(target:target,current:t,action:"task_send",text:"persist")!
        let restored=AgentTaskControlModel();restored.configure(source:"local/private",created:"123",store:file);XCTAssertEqual(restored.records.first?.request,r);XCTAssertEqual(restored.records.first?.phase,"unknown")
    }
}
