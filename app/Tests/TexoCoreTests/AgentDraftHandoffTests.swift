import Combine
import Foundation
import Testing
@testable import TexoCore

private typealias Read=RuntimeDraftRead
private typealias Handoff=AgentDraftHandoff
private let source=Read.Source(resource:"core-root",root:"original-root",incarnation:"original-core")
private let runtime=Read.Attach(machine:"local",source:source,session:"original",created:7,kind:"agent_stream",host:"actual-core-birth")
private func data(_ value:Any)throws->Data {try JSONSerialization.data(withJSONObject:value)}
private func object<T:Encodable>(_ value:T)throws->Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
private func page(events:[[String:Any]]=[],state:[[String:Any]]=[],epoch:String="history-a",sequence:UInt64=10)throws->Read.History {
    let value=try Read.decodeHistory(data(["res":"runtime_read","origin":object(runtime.origin),"page":["type":"panel_snapshot","version":1,"epoch":epoch,"sequence":sequence,"before":NSNull(),"events":events,"state":state]]),expected:runtime.origin)
    return try #require(value)
}
private func event(_ request:String,text:String="submitted",sequence:UInt64=11,more:[String:Any]=[:])->[String:Any] {
    ["type":"user_message","seq":sequence,"request_id":request,"text":text].merging(more){_,new in new}
}
@MainActor private func makeScope(_ document:String="33333333-3333-4333-8333-333333333333")->Handoff.Scope {
    .init(nativeEpoch:"11111111-1111-4111-8111-111111111111",resource:"native-root",client:"22222222-2222-4222-8222-222222222222",window:"main",document:document,source:"[\"account\",\"layout-root\",\"local\"]",workspace:"workspace")
}
@MainActor private func makeTarget(_ identity:String="local/original",core:String="model-core-a",history:String="resolved-account-a")->Handoff.Target {
    .init(nativeID:"original",created:7,identity:identity,resolutionToken:history,coreToken:core,nativeHost:"original-socket#7")
}
@MainActor private struct Fixture {
    let store=AgentTextDraftStore(),scope=makeScope(),target=makeTarget()
    let ledger:Handoff
    init(){ledger=Handoff(store:store);store.set("Original Native draft",for:target.identity)}
    func prepare()throws->Handoff.Ticket {
        let offer=try #require(ledger.read(scope:scope,target:target,runtime:runtime).offer)
        return try #require(ledger.prepare(scope:scope,offer:offer,text:"submitted",currentTarget:target,baseline:page().baseline).ticket)
    }
    func proof(_ ticket:Handoff.Ticket)throws->Read.Proof {
        try #require(page(events:[event(ticket.requestID)],sequence:11).proof(after:ticket.baseline,requestID:ticket.requestID,textHash:ticket.textHash))
    }
}

@Test func draftRuntimeRegistryRequiresActualUniqueLiveBirth()throws {
    let entry=Read.Entry(session:"original",created:7,kind:"agent_stream",archived:false,host:runtime.host)
    #expect(Read.Snapshot(source:source,sessions:[entry]).admits(runtime))
    #expect(!Read.Snapshot(source:source,sessions:[entry,entry]).admits(runtime))
    for row in [Read.Entry(session:"original",created:8,kind:"agent_stream",archived:false,host:runtime.host),.init(session:"original",created:7,kind:"agent_stream",archived:true,host:runtime.host),.init(session:"original",created:7,kind:"agent_stream",archived:false,host:nil),.init(session:"original",created:7,kind:"agent_stream",archived:false,host:"same-socket-new-birth")] {
        #expect(!Read.Snapshot(source:source,sessions:[row]).admits(runtime))
    }
    #expect(!Read.Snapshot(source:.init(resource:source.resource,root:source.root,incarnation:"new-core"),sessions:[entry]).admits(runtime))
}
@Test func draftTypedReadRejectsUnknownFieldsBoolBirthAndBudgetBeforeJSON()throws {
    let snapshot:[String:Any]=["res":"runtime_sessions","protocol":1,"resource":source.resource,"root":source.root,"incarnation":source.incarnation,"sessions":[["session":"original","created":7,"kind":"agent_stream","archived":false,"host":runtime.host]]]
    #expect(try Read.decodeSnapshot(data(snapshot)).admits(runtime))
    #expect(throws:(any Error).self){try Read.decodeSnapshot(data(snapshot.merging(["catalog_source":"not-runtime"]){_,b in b}))}
    var malformed=snapshot;malformed["sessions"]=[["session":"original","created":true,"kind":"agent_stream","archived":false,"host":runtime.host]]
    #expect(throws:(any Error).self){try Read.decodeSnapshot(data(malformed))}
    #expect(throws:Read.Failure.tooLarge){try Read.decodeSnapshot(Data(repeating:0xff,count:9),maxBytes:8)}
    #expect(throws:(any Error).self){try Read.decodeSnapshot(data(snapshot),maxSessions:0)}
}
@Test func draftConsumptionRequiresOriginalIDHashEpochSequenceAndNoAttachments()throws {
    let baseline=Read.Baseline(epoch:"history-a",sequence:10),hash=Read.hash("submitted")
    #expect(try page(events:[event("request")],sequence:11).proof(after:baseline,requestID:"request",textHash:hash) != nil)
    let invalid:[Read.History]=try [page(events:[event("other")],sequence:11),page(events:[event("request",text:"other")],sequence:11),page(events:[event("request",sequence:10)]),page(events:[event("request")],epoch:"history-b",sequence:11),page(events:[event("request",more:["files":[["name":"attachment"]]])],sequence:11),page(state:[event("request")],sequence:11),page(events:[event("request"),event("request",sequence:12)],sequence:12)]
    for history in invalid {#expect(history.proof(after:baseline,requestID:"request",textHash:hash)==nil)}
    #expect(try page(events:[event("request",more:["images":[],"files":[]])],sequence:11).proof(after:baseline,requestID:"request",textHash:hash) != nil)
}
@Test func draftTextProofUsesExactUTF8RatherThanSwiftCanonicalEquality()throws {
    let nfc="é",nfd="e\u{301}";#expect(nfc==nfd);#expect(Read.hash(nfc) != Read.hash(nfd))
    #expect(try page(events:[event("request",text:nfd)],sequence:11).proof(after:.init(epoch:"history-a",sequence:10),requestID:"request",textHash:Read.hash(nfc))==nil)
}
@Test func draftFiniteReadProtocolCannotEncodeAnInputOrAttach()throws {
    let snapshot=try JSONSerialization.jsonObject(with:Read.Request.sessions.encoded(sequence:1)) as! [String:Any]
    #expect(snapshot["req"] as? String=="runtime_sessions");#expect(Set(snapshot.keys)==["seq","req"])
    let history=try JSONSerialization.jsonObject(with:Read.Request.history(origin:runtime.origin,epoch:"history-a").encoded(sequence:2)) as! [String:Any]
    #expect(history["req"] as? String=="read_runtime");#expect(Set(history.keys)==["seq","req","origin","epoch"])
}
@Test func draftRawFrameBudgetDiscardsOnlyBoundedReplyAndPreservesLegacyTraffic()throws {
    var frames=RuntimeDraftFrames(maxBytes:64),legacy=Data(),results:[RuntimeDraftFrames.Reply]=[]
    let normal="{\"seq\":2,\"res\":\"sessions\",\"body\":\""+String(repeating:"x",count:4000)+"\"}\n"
    let wire=Data(("{\"seq\":1,\"res\":\"runtime_read\",\"body\":\""+String(repeating:"y",count:4000)+"\"}\n"+normal+"{\"seq\":3,\"res\":\"runtime_sessions\"}\n").utf8)
    for byte in wire {let batch=frames.ingest(Data([byte]),bounded:[1,3]);legacy.append(batch.legacy);results+=batch.replies}
    #expect(legacy==Data(normal.utf8));#expect(results.count==2);#expect(results[0].sequence==1)
    if case .failure(.tooLarge)=results[0].result {}else{Issue.record("oversized typed reply was not rejected")}
    if case .success(let value)=results[1].result {#expect(String(decoding:value,as:UTF8.self)=="{\"seq\":3,\"res\":\"runtime_sessions\"}")}else{Issue.record("next frame did not recover")}
    #expect(frames.peakBufferedBytes<=64)
}
@Test func draftFrameBudgetHandlesSameChunkManyFramesAndEmptyLines() {
    var frames=RuntimeDraftFrames(maxBytes:128)
    let bytes=Data("\n{\"seq\":1,\"res\":\"runtime_sessions\"}\n{\"seq\":2,\"res\":\"ok\"}\n".utf8),batch=frames.ingest(bytes,bounded:[1])
    #expect(batch.replies.count==1);#expect(batch.legacy==Data("\n{\"seq\":2,\"res\":\"ok\"}\n".utf8))
}
@Test @MainActor func draftReadUsesOneOriginalResolvedKeyAndPreservesWhitespace()throws {
    let store=AgentTextDraftStore(),ledger=Handoff(store:store),identity=AgentTextDraftStore.identity(sessionID:"original",replicaScope:"account-scope",canonical:"machine/original")
    store.set("  original\n",for:identity);store.set("another",for:"local/original")
    let value=ledger.read(scope:makeScope(),target:makeTarget(identity),runtime:runtime)
    #expect(value.value?.text=="  original\n");#expect(value.value?.version=="1")
    #expect(try String(decoding:JSONEncoder().encode(value),as:UTF8.self).contains("account-scope/machine/original")==false)
}
@Test @MainActor func draftPrepareIsIdempotentAndWrittenIsNotConsumption()throws {
    let f=Fixture(),ticket=try f.prepare(),base=f.store.value(for:f.target.identity)
    let duplicate=f.ledger.prepare(scope:f.scope,offer:ticket.offer,text:"submitted",currentTarget:f.target,baseline:try page().baseline)
    #expect(duplicate.ticket?.requestID==ticket.requestID)
    #expect(f.ledger.prepare(scope:f.scope,offer:ticket.offer,text:"changed",currentTarget:f.target,baseline:try page().baseline).state=="rejected")
    #expect(f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:nil).state=="unknown")
    #expect(f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:try f.proof(ticket)).state=="unknown")
    #expect(f.store.value(for:f.target.identity)==base)
    #expect(f.ledger.ack(scope:f.scope,ticket:ticket,digest:String(repeating:"0",count:64)).state=="unknown")
}
@Test @MainActor func draftOnlyConfirmedOriginalProofThenFreshProofClearsAndExactAckRetires()throws {
    let f=Fixture(),ticket=try f.prepare(),proof=try f.proof(ticket)
    let consumed=f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
    #expect(consumed.state=="confirmed");#expect(f.store.value(for:f.target.identity).text=="Original Native draft")
    #expect(f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:nil).state=="unknown")
    let cleared=f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
    #expect(cleared.receipt?.outcome=="cleared");#expect(f.store.value(for:f.target.identity).text=="")
    #expect(f.ledger.ack(scope:f.scope,ticket:ticket,digest:try #require(consumed.receipt).digest).state=="rejected")
    #expect(f.ledger.ack(scope:f.scope,ticket:ticket,digest:try #require(cleared.receipt).digest).state=="retired")
    #expect(f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof).state=="retired")
}
@Test @MainActor func draftLateEditsAndSameTextABAArePreserved()throws {
    for edit in ["late","Original Native draft"] {
        let f=Fixture(),ticket=try f.prepare(),proof=try f.proof(ticket)
        _=f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
        f.store.set("intermediate",for:f.target.identity);f.store.set(edit,for:f.target.identity)
        let before=f.store.value(for:f.target.identity),result=f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
        #expect(result.receipt?.outcome=="conflict");#expect(f.store.value(for:f.target.identity)==before)
    }
}
@Test @MainActor func draftChangedModelCoreHistoryKeyAndNewDocumentCannotClear()throws {
    let f=Fixture(),ticket=try f.prepare(),proof=try f.proof(ticket)
    for changed in [makeTarget(core:"model-core-b"),makeTarget(history:"account-b"),makeTarget("local/other")] {
        #expect(!f.ledger.matches(scope:f.scope,ticket:ticket,target:changed))
        #expect(f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:changed,proof:proof).state=="unknown")
    }
    let other=makeScope("44444444-4444-4444-8444-444444444444")
    #expect(f.ledger.observe(scope:other,ticket:ticket,currentTarget:f.target,proof:proof).state=="confirmed")
    #expect(!f.ledger.canClear(scope:other,ticket:ticket));#expect(f.ledger.clear(scope:other,ticket:ticket,currentTarget:f.target,proof:proof).state=="unknown")
    #expect(f.store.value(for:f.target.identity).text=="Original Native draft")
}
@Test @MainActor func draftAckAllows1024SequencesWithoutLifetimeSendCap()throws {
    let f=Fixture();var previous:Handoff.Ticket?
    for number in 1...1024 {
        let ticket=try f.prepare(),proof=try f.proof(ticket)
        #expect(ticket.offer.sequence==String(number))
        let confirmed=f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
        #expect(f.ledger.ack(scope:f.scope,ticket:ticket,digest:try #require(confirmed.receipt).digest).state=="retired")
        if let previous {#expect(f.ledger.ack(scope:f.scope,ticket:previous,digest:try #require(confirmed.receipt).digest).state=="retired")}
        previous=ticket
    }
    #expect(f.store.value(for:f.target.identity).text=="Original Native draft")
}
@Test @MainActor func draftUnknownCapacityNeverExpiresOrEvictsPending()throws {
    let store=AgentTextDraftStore(),ledger=Handoff(store:store,maxDocuments:2),base=try page().baseline
    var tickets:[Handoff.Ticket]=[]
    for _ in 0..<2 {
        let s=makeScope(UUID().uuidString),offer=try #require(ledger.read(scope:s,target:makeTarget(),runtime:runtime).offer)
        tickets.append(try #require(ledger.prepare(scope:s,offer:offer,text:"submitted",currentTarget:makeTarget(),baseline:base).ticket))
    }
    #expect(ledger.read(scope:makeScope(UUID().uuidString),target:makeTarget(),runtime:runtime,now:Date(timeIntervalSince1970:1e10)).state=="capacity")
    for ticket in tickets {#expect(ledger.observe(scope:ticket.offer.scope,ticket:ticket,currentTarget:makeTarget(),proof:nil).state=="unknown")}
}
@Test @MainActor func draftUnusedDocumentFencesHaveExplicitBackpressure()throws {
    let ledger=Handoff(store:AgentTextDraftStore(),maxRetiredDocuments:1)
    let first=try #require(ledger.read(scope:makeScope(),target:makeTarget(),runtime:runtime).offer)
    _=ledger.read(scope:makeScope(UUID().uuidString),target:makeTarget(),runtime:runtime)
    #expect(ledger.preparation(scope:makeScope(),offer:first,text:"submitted")?.state=="retired")
    #expect(ledger.read(scope:makeScope(UUID().uuidString),target:makeTarget(),runtime:runtime).state=="capacity")
}
@Test @MainActor func draftSynchronousStorePublicationCannotAckMidClearOrLoseLaterBuffer()throws {
    let f=Fixture(),ticket=try f.prepare(),proof=try f.proof(ticket)
    let consumed=f.ledger.observe(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof),digest=try #require(consumed.receipt).digest
    var nested:String?
    let subscription=f.store.changes(for:f.target.identity).sink {value in
        if value.text.isEmpty {nested=f.ledger.ack(scope:f.scope,ticket:ticket,digest:digest).state;f.store.set("later buffer",for:f.target.identity)}
    }
    let cleared=f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof)
    #expect(nested=="unknown");#expect(cleared.receipt?.outcome=="cleared");#expect(f.store.value(for:f.target.identity).text=="later buffer")
    #expect(f.ledger.clear(scope:f.scope,ticket:ticket,currentTarget:f.target,proof:proof).receipt?.digest==cleared.receipt?.digest)
    #expect(f.store.value(for:f.target.identity).text=="later buffer");withExtendedLifetime(subscription){}
}

@Test func typedReplyWatermarkBoundsRetiredRepliesBeyond4096WithoutLimitingReads() {
    var frames=RuntimeDraftFrames(maxBytes:128)
    // More than4096 later successful reads do not erase sequence1's boundary.
    for sequence in 2...5000 {
        let wire=Data("{\"seq\":\(sequence),\"res\":\"ok\"}\n".utf8)
        let batch=frames.ingest(wire,boundedThrough:UInt64(sequence),legacyPending:[7_000])
        #expect(batch.legacy.isEmpty);#expect(batch.replies.count==1)
    }
    let late=Data(("{\"seq\":1,\"res\":\"error\",\"message\":\""+String(repeating:"x",count:1024)+"\"}\n").utf8)
    let bounded=frames.ingest(late,boundedThrough:9_000,legacyPending:[7_000])
    #expect(bounded.legacy.isEmpty);#expect(bounded.replies.count==1)
    if case .failure(.tooLarge)=bounded.replies.first?.result {}else{Issue.record("old typed sequence escaped the byte budget")}
    let waiting=Data(("{\"seq\":7000,\"res\":\"ok\",\"value\":\""+String(repeating:"y",count:1024)+"\"}\n").utf8)
    let normal=frames.ingest(waiting,boundedThrough:9_000,legacyPending:[7_000])
    #expect(normal.legacy==waiting);#expect(normal.replies.isEmpty)
    // Once the original legacy consumer is gone, its duplicate is bounded too.
    let duplicate=frames.ingest(waiting,boundedThrough:9_000,legacyPending:[])
    #expect(duplicate.legacy.isEmpty);#expect(duplicate.replies.count==1)
    #expect(frames.peakBufferedBytes<=128)
}

@Test @MainActor func onlineEditSharesOriginalStoreWhitespaceAndExactAckSequence()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"  online\n")==nil)
    let result=f.ledger.completeEdit(scope:f.scope,offer:offer,text:"  online\n",currentTarget:f.target)
    #expect(result.receipt?.outcome=="memory-applied");#expect(result.receipt?.value.text=="  online\n")
    #expect(f.store.value(for:f.target.identity).text=="  online\n")
    #expect(f.ledger.ackEdit(scope:f.scope,offer:offer,digest:String(repeating:"0",count:64)).state=="rejected")
    let digest=try #require(result.receipt?.digest)
    #expect(f.ledger.ackEdit(scope:f.scope,offer:offer,digest:digest).state=="retired")
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"late")?.state=="retired")
    let next=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(UInt64(next.sequence)==UInt64(offer.sequence)!+1)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:next,text:"")==nil)
    #expect(f.ledger.completeEdit(scope:f.scope,offer:next,text:"",currentTarget:f.target).receipt?.value.text=="")
}
@Test @MainActor func onlineEditCASRejectsLateNativeChangeAndSameTextABA()throws {
    for changed in ["Native edit","Original Native draft"] {
        let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
        #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"web local")==nil)
        f.store.set("intermediate",for:f.target.identity);f.store.set(changed,for:f.target.identity)
        let result=f.ledger.completeEdit(scope:f.scope,offer:offer,text:"web local",currentTarget:f.target)
        #expect(result.receipt?.outcome=="conflict");#expect(result.receipt?.value.text==changed)
        #expect(f.store.value(for:f.target.identity).text==changed)
        #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"web local")?.receipt?.digest==result.receipt?.digest)
        #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"new typing")?.state=="rejected")
    }
}
@Test @MainActor func onlineEditAndSenderUseOneMutuallyExclusiveSlot()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"local")==nil)
    #expect(f.ledger.preparation(scope:f.scope,offer:offer,text:"submitted")?.state=="blocked")
    #expect(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).state=="blocked")
    #expect(f.ledger.queryEdit(scope:f.scope,offer:offer).state=="unknown")
    let g=Fixture(),ticket=try g.prepare()
    #expect(g.ledger.beginEdit(scope:g.scope,offer:ticket.offer,text:"local")?.state=="blocked")
    #expect(g.ledger.queryEdit(scope:g.scope,offer:ticket.offer).state=="blocked")
}
@Test @MainActor func onlineEditQueryFencesNeverRunSetAndCrossDocumentCannotMutate()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer),reload=makeScope("44444444-4444-4444-8444-444444444444")
    #expect(f.ledger.beginEdit(scope:reload,offer:offer,text:"wrong document")?.state=="rejected")
    let query=f.ledger.queryEdit(scope:reload,offer:offer)
    #expect(query.receipt?.outcome=="unapplied");#expect(query.receipt?.proposedHash==nil)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"late")?.state=="rejected")
    #expect(f.ledger.ackEdit(scope:reload,offer:offer,digest:try #require(query.receipt?.digest)).state=="retired")
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"later")?.state=="retired")
    #expect(f.store.value(for:f.target.identity).text=="Original Native draft")
}
@Test @MainActor func onlineEditFailedValidationRetainsOriginalReceiptAndNeverRetriesCAS()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"proposal")==nil)
    #expect(f.ledger.completeEdit(scope:f.scope,offer:offer,text:"proposal",currentTarget:makeTarget(core:"replacement")).state=="unknown")
    f.ledger.finishUnappliedEdit(scope:f.scope,offer:offer)
    let query=f.ledger.queryEdit(scope:f.scope,offer:offer)
    #expect(query.receipt?.outcome=="unapplied");#expect(query.receipt?.proposedHash==Read.hash("proposal"))
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"proposal")?.receipt?.digest==query.receipt?.digest)
    #expect(f.store.value(for:f.target.identity).text=="Original Native draft")
}
@Test @MainActor func onlineEditReentrantPublicationCannotRetireOrOverwriteLaterText()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    var query:String?,ack:String?,read:String?
    let subscription=f.store.changes(for:f.target.identity).sink {value in
        guard value.text=="proposal" else {return}
        query=f.ledger.queryEdit(scope:f.scope,offer:offer).state
        ack=f.ledger.ackEdit(scope:f.scope,offer:offer,digest:"wrong").state
        read=f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).state
        f.store.set("newer Native typing",for:f.target.identity)
    };defer{subscription.cancel()}
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"proposal")==nil)
    let result=f.ledger.completeEdit(scope:f.scope,offer:offer,text:"proposal",currentTarget:f.target)
    #expect(query=="unknown");#expect(ack=="unknown");#expect(read=="blocked")
    #expect(result.receipt?.outcome=="memory-applied");#expect(result.receipt?.value.text=="proposal")
    #expect(f.store.value(for:f.target.identity).text=="newer Native typing")
    #expect(f.ledger.queryEdit(scope:f.scope,offer:offer).receipt?.digest==result.receipt?.digest)
}
@Test @MainActor func onlineEditHasNoLifetimeTypingLimitAndUnknownDocumentsRemainBounded()throws {
    let f=Fixture()
    for count in 1...1024 {
        let offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
        #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:String(count))==nil)
        let result=f.ledger.completeEdit(scope:f.scope,offer:offer,text:String(count),currentTarget:f.target)
        #expect(result.receipt?.outcome=="memory-applied")
        #expect(f.ledger.ackEdit(scope:f.scope,offer:offer,digest:try #require(result.receipt?.digest)).state=="retired")
    }
    #expect(f.store.value(for:f.target.identity).text=="1024")
    let limited=Handoff(store:f.store,maxDocuments:1),offer=try #require(limited.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(limited.beginEdit(scope:f.scope,offer:offer,text:"pending")==nil)
    #expect(limited.read(scope:makeScope("44444444-4444-4444-8444-444444444444"),target:f.target,runtime:runtime).state=="capacity")
    #expect(limited.queryEdit(scope:f.scope,offer:offer).state=="unknown")
}
@Test @MainActor func onlineEditUsesExactUTF8AndCannotReuseWrongAuthority()throws {
    let f=Fixture(),offer=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"é")==nil)
    let result=f.ledger.completeEdit(scope:f.scope,offer:offer,text:"é",currentTarget:f.target)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:offer,text:"e\u{301}")?.state=="rejected")
    let other=Handoff.Scope(nativeEpoch:f.scope.nativeEpoch,resource:f.scope.resource,client:f.scope.client,window:f.scope.window,document:f.scope.document,source:"other",workspace:f.scope.workspace)
    #expect(f.ledger.queryEdit(scope:other,offer:offer).state=="unavailable")
    #expect(f.ledger.ackEdit(scope:other,offer:offer,digest:try #require(result.receipt?.digest)).state=="unavailable")
}

@Test @MainActor func onlineEditTwoClientsConflictWithoutSharingOrRetiringTheOtherReceipt()throws {
    let f=Fixture(),a=try #require(f.ledger.read(scope:f.scope,target:f.target,runtime:runtime).offer)
    let other=Handoff.Scope(nativeEpoch:f.scope.nativeEpoch,resource:f.scope.resource,client:"55555555-5555-4555-8555-555555555555",window:"other",document:"66666666-6666-4666-8666-666666666666",source:f.scope.source,workspace:f.scope.workspace)
    let b=try #require(f.ledger.read(scope:other,target:f.target,runtime:runtime).offer)
    #expect(f.ledger.beginEdit(scope:f.scope,offer:a,text:"client A")==nil)
    #expect(f.ledger.beginEdit(scope:other,offer:b,text:"client B")==nil)
    let applied=f.ledger.completeEdit(scope:f.scope,offer:a,text:"client A",currentTarget:f.target)
    let conflict=f.ledger.completeEdit(scope:other,offer:b,text:"client B",currentTarget:f.target)
    #expect(applied.receipt?.outcome=="memory-applied");#expect(conflict.receipt?.outcome=="conflict")
    #expect(conflict.receipt?.value.text=="client A");#expect(f.store.value(for:f.target.identity).text=="client A")
    #expect(f.ledger.ackEdit(scope:f.scope,offer:a,digest:try #require(conflict.receipt?.digest)).state=="rejected")
    #expect(f.ledger.ackEdit(scope:f.scope,offer:a,digest:try #require(applied.receipt?.digest)).state=="retired")
    #expect(f.ledger.queryEdit(scope:other,offer:b).receipt?.digest==conflict.receipt?.digest)
    #expect(f.ledger.ackEdit(scope:other,offer:b,digest:try #require(conflict.receipt?.digest)).state=="retired")
    let fresh=try #require(f.ledger.read(scope:other,target:f.target,runtime:runtime).offer)
    // Keeping B's local buffer is an explicit second CAS over freshly read A.
    #expect(f.ledger.beginEdit(scope:other,offer:fresh,text:"client B")==nil)
    #expect(f.ledger.completeEdit(scope:other,offer:fresh,text:"client B",currentTarget:f.target).receipt?.outcome=="memory-applied")
    #expect(f.store.value(for:f.target.identity).text=="client B")
}
