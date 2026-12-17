import Combine
import Foundation
import Testing
@testable import TexoCore

@MainActor
struct AgentTextDraftStoreTests {
    @Test func whitespaceEmptyABAAndCrossScopeCAS() {
        let store=AgentTextDraftStore(epoch:"private-a")
        let empty=store.value(for:"scope/canonical")
        #expect(empty.text.isEmpty && empty.version==0)
        #expect(store.set(" \n",for:empty.identity,matching:empty).accepted)
        let original=store.value(for:empty.identity)
        #expect(original.text==" \n")
        #expect(store.clear(ifUnchanged:original).accepted)
        #expect(store.set(original.text,for:empty.identity).accepted)
        #expect(!store.clear(ifUnchanged:original).accepted)
        #expect(!store.set("wrong",for:"other",matching:store.value(for:empty.identity)).accepted)
        let other=AgentTextDraftStore(epoch:"private-b")
        #expect(!store.set("wrong",for:empty.identity,matching:other.value(for:empty.identity)).accepted)
        #expect(other.value(for:empty.identity).text.isEmpty)
    }
    @Test func unchangedAndEmptyPreservePublishNothing() {
        let store=AgentTextDraftStore();var changes=0
        let token=store.changes.sink {_ in changes+=1}
        #expect(store.preserve("",for:"key")==nil)
        #expect(changes==0)
        #expect(store.set("original",for:"key").accepted)
        let current=store.value(for:"key")
        #expect(store.set(current.text,for:"key").accepted)
        #expect(store.preserve("",for:"key")==nil)
        #expect(store.value(for:"key")==current && changes==1)
        withExtendedLifetime(token) {}
    }
    @Test func repeatedSameKeyEditsHaveNoLifetimeAdmissionCount() {
        let store=AgentTextDraftStore()
        for i in 0..<2048 {
            let base=store.value(for:"key")
            #expect(store.set(String(i),for:"key",matching:base).accepted)
        }
        #expect(store.value(for:"key").version==2048)
    }
}
