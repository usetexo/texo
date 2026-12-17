import Combine
import Foundation
import Testing
@testable import TexoCore

@MainActor struct AgentDraftEditsTests {
    private func scope(_ document:String="doc") -> AgentDraftEdits.Scope {
        .init(nativeEpoch:"owner",resource:"private-root",client:"client",window:"window",document:document,source:"source",workspace:"ws")
    }
    private func target() -> AgentDraftEdits.Target {.init(nativeID:"alias/session",created:123,cacheRevision:"descriptor",identity:"scope/canonical")}
    @Test func acknowledgementRetiresTicketAndTypingNeverExhaustsALifetimeBook() {
        let store=AgentTextDraftStore(),edits=AgentDraftEdits(store:store),s=scope(),t=target()
        let first=edits.read(scope:s,target:t).ticket!
        let one=edits.set(scope:s,ticket:first,text:"one",currentTarget:t).receipt!
        #expect(edits.set(scope:s,ticket:first,text:"one",currentTarget:nil).receipt==one)
        #expect(edits.set(scope:s,ticket:first,text:"different",currentTarget:t).state=="rejected")
        #expect(edits.ack(scope:s,ticket:first,digest:one.digest).state=="retired")
        #expect(edits.set(scope:s,ticket:first,text:"one",currentTarget:t).state=="retired")
        for i in 0..<1024 {
            let next=edits.read(scope:s,target:t).ticket!
            #expect(UInt64(next.sequence)==UInt64(i+2))
            let result=edits.set(scope:s,ticket:next,text:String(i),currentTarget:t).receipt!
            #expect(edits.ack(scope:s,ticket:next,digest:result.digest).state=="retired")
        }
        #expect(store.value(for:t.identity).text=="1023")
    }
    @Test func unknownDocumentsBackpressureAndNeverExpireTheirOriginalResult() {
        let store=AgentTextDraftStore(),edits=AgentDraftEdits(store:store,maxDocuments:1)
        let s=scope(),t=target(),ticket=edits.read(scope:s,target:t).ticket!
        let result=edits.set(scope:s,ticket:ticket,text:"original",currentTarget:t).receipt!
        #expect(edits.read(scope:scope("other"),target:t).state=="capacity")
        #expect(edits.query(scope:s,ticket:ticket).receipt==result)
        #expect(edits.read(scope:s,target:t,now:Date.distantFuture).state=="unconfirmed")
        #expect(edits.ack(scope:s,ticket:ticket,digest:String(repeating:"0",count:64)).state=="rejected")
        #expect(edits.query(scope:s,ticket:ticket).receipt==result)
    }
    @Test func unusedQueryAckCannotEraseAWriteAdmittedAfterTheQuery() {
        let store=AgentTextDraftStore(),edits=AgentDraftEdits(store:store),s=scope(),t=target()
        let ticket=edits.read(scope:s,target:t).ticket!,unused=edits.query(scope:s,ticket:ticket).receipt!
        #expect(unused.outcome=="unapplied")
        let result=edits.set(scope:s,ticket:ticket,text:"applied",currentTarget:t).receipt!
        #expect(edits.ack(scope:s,ticket:ticket,digest:unused.digest).state=="rejected")
        #expect(edits.query(scope:s,ticket:ticket).receipt==result)
    }
}
