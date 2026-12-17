import Foundation
import XCTest
@testable import TexoCore

@MainActor final class NativeAgentConnectionTests:XCTestCase {
    private func scope(document:String=UUID().uuidString)->NativeAgentConnection.Scope {
        .init(nativeEpoch:"11111111-1111-4111-8111-111111111111",resource:"native-root",client:"22222222-2222-4222-8222-222222222222",window:"main",document:document,source:"[\"account\",\"root\",\"local\"]",workspace:"private")
    }
    private func origin(created:UInt64=7,session:String="abc123")->RuntimeDraftRead.Origin {
        .init(machine:"local",source:.init(resource:"Core-root",root:"inode-a",incarnation:"Core-A"),session:session,created:created,kind:"agent_stream")
    }
    private func target(generation:UInt64=1)->NativeAgentConnection.Target {
        .init(nativeID:"abc123",created:7,identity:"local/abc123",resolutionToken:"resolved-a",modelToken:"real-model-A",connectionToken:"actual-wire-A",generation:generation,coreToken:"original-Core-object",nativeHost:"original-socket#123")
    }
    private func fixture(maxLive:Int=128)->(NativeAgentConnection,AgentTextDraftStore,NativeAgentConnection.Scope,NativeAgentConnection.Target,NativeAgentConnection.Access) {
        let store=AgentTextDraftStore();store.set("  Native raw e\u{301} \n",for:"local/abc123");let ledger=NativeAgentConnection(store:store,maxLive:maxLive),s=scope(),t=target()
        return (ledger,store,s,t,ledger.open(scope:s,target:t,origin:origin()).access!)
    }
    private func proof(_ ticket:NativeAgentConnection.Ticket,text:String="payload",requestID:String?=nil,epoch:String="history-A",seq:UInt64=11)throws->RuntimeDraftRead.Proof? {
        let event:[String:Any]=["type":"user_message","seq":seq,"request_id":requestID ?? ticket.requestID,"text":text,"images":[],"files":[]]
        let raw:[String:Any]=["res":"runtime_read","origin":try JSONSerialization.jsonObject(with:JSONEncoder().encode(ticket.access.origin)),"page":["type":"panel_snapshot","version":1,"epoch":epoch,"sequence":seq,"before":NSNull(),"events":[event],"state":[]]]
        return try RuntimeDraftRead.decodeHistory(JSONSerialization.data(withJSONObject:raw),expected:ticket.access.origin)?.proof(after:ticket.baseline,requestID:ticket.requestID,textHash:ticket.textHash)
    }
    private func prepare(_ l:NativeAgentConnection,_ s:NativeAgentConnection.Scope,_ t:NativeAgentConnection.Target,_ a:NativeAgentConnection.Access,text:String="payload")->NativeAgentConnection.Ticket {
        l.prepare(scope:s,access:a,text:text,target:t,baseline:.init(epoch:"history-A",sequence:10)).ticket!
    }
    func testLegacyReadOriginHasNoHostAndNeverAdmitsStrictCoreInput()throws {
        let (l,_,s,_,a)=fixture();let snapshot=RuntimeDraftRead.Snapshot(source:a.origin.source,sessions:[.init(session:a.origin.session,created:7,kind:"agent_stream",archived:false,host:nil)])
        XCTAssertTrue(NativeAgentConnection.permitsRead(a.origin,snapshot:snapshot));XCTAssertFalse(snapshot.admits(.init(machine:"local",source:a.origin.source,session:"abc123",created:7,kind:"agent_stream",host:"invented")))
        let raw=try JSONSerialization.jsonObject(with:JSONEncoder().encode(a)) as! [String:Any];XCTAssertEqual(raw["kind"] as? String,"native-agent-connection");XCTAssertNil((raw["origin"] as? [String:Any])?["host"]);XCTAssertNil(raw["identity"]);XCTAssertNil(raw["modelToken"]);XCTAssertNil(l.accessState(scope:s,access:a))
    }
    func testReadRequiresOriginalCreatedSourceKindAndUniqueEntry() {
        let o=origin(),entry=RuntimeDraftRead.Entry(session:o.session,created:7,kind:o.kind,archived:false,host:nil)
        XCTAssertFalse(NativeAgentConnection.permitsRead(origin(created:8),snapshot:.init(source:o.source,sessions:[entry])))
        XCTAssertFalse(NativeAgentConnection.permitsRead(o,snapshot:.init(source:o.source,sessions:[entry,entry])))
        XCTAssertFalse(NativeAgentConnection.permitsRead(o,snapshot:.init(source:.init(resource:"other",root:"inode-a",incarnation:"Core-A"),sessions:[entry])))
    }
    func testActualPayloadBytesAndOriginalRawDraftRemainIndependent() {
        let (l,store,s,t,a)=fixture(),ticket=prepare(l,s,t,a,text:" e\u{301} \n"),claim=l.claim(scope:s,ticket:ticket,target:t)
        XCTAssertEqual(claim?.text," e\u{301} \n");XCTAssertEqual(ticket.textHash,RuntimeDraftRead.hash(" e\u{301} \n"));XCTAssertNotEqual(ticket.textHash,RuntimeDraftRead.hash(" é \n"));XCTAssertEqual(store.value(for:t.identity).text,"  Native raw e\u{301} \n");XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t))
    }
    func testDuplicatePreparedReplyNeverGrantsASecondExecute() {
        let (l,_,s,t,a)=fixture(),ticket=prepare(l,s,t,a)
        XCTAssertEqual(l.prepare(scope:s,access:a,text:"payload",target:t,baseline:.init(epoch:"history-A",sequence:10)).state,"unconfirmed")
        XCTAssertNotNil(l.claim(scope:s,ticket:ticket,target:t));XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t))
    }
    func testPrepareQueryAtomicallyFencesNeverClaimedExecuteAndExactACKRetires() {
        let (l,_,s,t,a)=fixture(),ticket=prepare(l,s,t,a),r=l.preparationQuery(scope:s,access:a)
        XCTAssertEqual(r.receipt?.outcome,"unapplied");XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t));XCTAssertEqual(l.ack(scope:s,ticket:ticket,digest:"wrong").state,"rejected")
        XCTAssertEqual(l.ack(scope:s,ticket:ticket,digest:r.receipt!.digest).state,"retired");XCTAssertEqual(l.preparationQuery(scope:s,access:a).state,"retired");XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t))
    }
    func testUnusedQueryRetiresAccessAndNoEntryReconstructsItsGrant() {
        let (l,_,s,t,a)=fixture();XCTAssertEqual(l.preparationQuery(scope:s,access:a).state,"retired")
        XCTAssertEqual(l.prepare(scope:s,access:a,text:"payload",target:t,baseline:.init(epoch:"history-A",sequence:10)).state,"retired")
        XCTAssertEqual(l.edit(scope:s,access:a,text:"later",target:t).state,"retired")
    }
    func testClaimedIncludingPartialWritesNeverBecomeUnappliedByQueryOrTime() {
        let (l,store,s,t,a)=fixture(),ticket=prepare(l,s,t,a);XCTAssertNotNil(l.claim(scope:s,ticket:ticket,target:t))
        for _ in 0..<10 {XCTAssertEqual(l.preparationQuery(scope:s,access:a).state,"unknown");XCTAssertEqual(l.observe(scope:s,ticket:ticket,target:t,proof:nil).state,"unknown")}
        XCTAssertEqual(store.value(for:t.identity).text,"  Native raw e\u{301} \n");XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t));XCTAssertEqual(l.ack(scope:s,ticket:ticket,digest:"anything").state,"unknown")
    }
    func testOnlyOriginalCoreExactRequestHashEpochSequenceProvesConsumption()throws {
        let (l,store,s,t,a)=fixture(),ticket=prepare(l,s,t,a);_ = l.claim(scope:s,ticket:ticket,target:t)
        for p in [try proof(ticket,requestID:UUID().uuidString),try proof(ticket,text:"other"),try proof(ticket,epoch:"other"),try proof(ticket,seq:10)] {XCTAssertNil(p);XCTAssertEqual(l.observe(scope:s,ticket:ticket,target:t,proof:p).state,"unknown")}
        let p=try proof(ticket);XCTAssertEqual(l.observe(scope:s,ticket:ticket,target:t,proof:p).state,"confirmed");XCTAssertEqual(store.value(for:t.identity).text,"  Native raw e\u{301} \n")
        XCTAssertEqual(l.clear(scope:s,ticket:ticket,target:t,proof:p).receipt?.outcome,"cleared");XCTAssertEqual(store.value(for:t.identity).text,"")
    }
    func testLateOriginalStoreEditAndABAConflictWithConfirmedClear()throws {
        let (l,store,s,t,a)=fixture(),ticket=prepare(l,s,t,a);_ = l.claim(scope:s,ticket:ticket,target:t);let p=try proof(ticket);_ = l.observe(scope:s,ticket:ticket,target:t,proof:p)
        store.set("later",for:t.identity);store.set("  Native raw e\u{301} \n",for:t.identity)
        XCTAssertEqual(l.clear(scope:s,ticket:ticket,target:t,proof:p).receipt?.outcome,"conflict");XCTAssertEqual(store.value(for:t.identity).text,"  Native raw e\u{301} \n")
    }
    func testNewDocumentMayQueryACKButCannotClaimOrClearOriginal()throws {
        let (l,store,s,t,a)=fixture(),ticket=prepare(l,s,t,a),next=scope();XCTAssertNil(l.claim(scope:next,ticket:ticket,target:t));_ = l.claim(scope:s,ticket:ticket,target:t)
        let p=try proof(ticket),r=l.observe(scope:next,ticket:ticket,target:t,proof:p);XCTAssertEqual(r.state,"confirmed");XCTAssertFalse(l.canClear(scope:next,ticket:ticket));XCTAssertEqual(l.clear(scope:next,ticket:ticket,target:t,proof:p).state,"unknown")
        XCTAssertEqual(l.ack(scope:next,ticket:ticket,digest:r.receipt!.digest).state,"retired");XCTAssertFalse(store.value(for:t.identity).text.isEmpty)
    }
    func testWrongGenerationModelSourceAndEpochCannotBorrowOriginalGrant() {
        let (l,_,s,t,a)=fixture(),ticket=prepare(l,s,t,a);XCTAssertNil(l.claim(scope:s,ticket:ticket,target:target(generation:2)))
        let other=NativeAgentConnection.Scope(nativeEpoch:UUID().uuidString,resource:s.resource,client:s.client,window:s.window,document:s.document,source:s.source,workspace:s.workspace)
        XCTAssertEqual(l.preparationQuery(scope:other,access:a).state,"owner-changed");XCTAssertNotNil(l.claim(scope:s,ticket:ticket,target:t))
    }
    func testHMACRejectsEveryChangedAccessFieldAndRemovedAccessNeverMintsAgain()throws {
        let (l,_,s,t,a)=fixture();let data=try JSONEncoder().encode(a),original=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        for (field,value) in [("nativeID","other"),("connectionGeneration","2"),("sequence","01"),("storeEpoch",UUID().uuidString),("baseVersion","99"),("accessID",UUID().uuidString),("kind","runtime-attach")]{var raw=original;raw[field]=value;let altered=try JSONDecoder().decode(NativeAgentConnection.Access.self,from:JSONSerialization.data(withJSONObject:raw));XCTAssertEqual(l.edit(scope:s,access:altered,text:"evil",target:t).state,"unavailable")}
        XCTAssertEqual(l.preparationQuery(scope:s,access:a).state,"retired");XCTAssertEqual(l.preparationQuery(scope:s,access:a).state,"retired")
    }
    func testEditUsesSameStoreCASAndExactReceiptACK() {
        let (l,store,s,t,a)=fixture();store.set("other client",for:t.identity);let r=l.edit(scope:s,access:a,text:"my edit",target:t)
        XCTAssertEqual(r.receipt?.outcome,"conflict");XCTAssertEqual(store.value(for:t.identity).text,"other client");XCTAssertEqual(l.editAck(scope:s,access:a,digest:"bad").state,"rejected");XCTAssertEqual(l.editAck(scope:s,access:a,digest:r.receipt!.digest).state,"retired")
    }
    func testOneThousandACKCyclesHaveNoLifetimeDocumentOrTypingCeiling() {
        let store=AgentTextDraftStore(),l=NativeAgentConnection(store:store,maxLive:2),t=target()
        for i in 0..<1024 {let s=scope(),a=l.open(scope:s,target:t,origin:origin()).access!;let r=l.edit(scope:s,access:a,text:"raw \(i) \n",target:t);XCTAssertEqual(r.receipt?.outcome,"memory-applied");XCTAssertEqual(l.editAck(scope:s,access:a,digest:r.receipt!.digest).state,"retired");XCTAssertEqual(l.editQuery(scope:s,access:a).state,"retired")}
    }
    func testUnknownLiveCapacityNeverEvictsAClaimedOperation() {
        let store=AgentTextDraftStore(),l=NativeAgentConnection(store:store,maxLive:2),t=target();var originals:[(NativeAgentConnection.Scope,NativeAgentConnection.Ticket)]=[]
        for _ in 0..<2 {let s=scope(),a=l.open(scope:s,target:t,origin:origin()).access!,ticket=prepare(l,s,t,a);_ = l.claim(scope:s,ticket:ticket,target:t);originals.append((s,ticket))}
        XCTAssertEqual(l.open(scope:scope(),target:t,origin:origin()).state,"capacity")
        for (s,ticket) in originals {XCTAssertEqual(l.preparationQuery(scope:s,access:ticket.access).state,"unknown");XCTAssertNil(l.claim(scope:s,ticket:ticket,target:t))}
    }
    func testTwoRuntimeAccessesCanCoexistButOnlyOneDocumentOperationIsUnconfirmed() {
        let (l,_,s,t,a)=fixture(),other=NativeAgentConnection.Target(nativeID:"second",created:7,identity:"local/second",resolutionToken:"resolved-a",modelToken:"other-model",connectionToken:"other-wire",generation:1,coreToken:"original-Core-object",nativeHost:"other-socket#124")
        let b=l.open(scope:s,target:other,origin:origin(session:"second")).access!;XCTAssertTrue(l.active(a));XCTAssertTrue(l.active(b));_ = prepare(l,s,t,a)
        XCTAssertEqual(l.edit(scope:s,access:b,text:"new",target:other).state,"blocked")
    }
}
