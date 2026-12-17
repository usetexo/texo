import Foundation
import Testing
@testable import TexoCore

@Suite struct ProfileReferenceTests {
    static let profile = "737C5064-BBA2-47EE-A205-AF55EB634D24"
    static let request = "DB9A3651-5715-41EC-AE1C-6373EB9EE5E1"
    static func snapshotJSON() -> [String: Any] {
        ["resource":"original-core","sessions":[["id":"web-original","title":"private","kind":"web","url":"http://127.0.0.1/","profile":profile,"created_at":0,"state":"idle","liveness":"restorable"]],"binding_generations":["web-original":0],"metadata_revisions":["web-original":0]]
    }
    static func decode(_ object: [String: Any]) throws -> BrowserProfileReferenceSnapshot {
        try JSONDecoder().decode(BrowserProfileReferenceSnapshot.self,from:JSONSerialization.data(withJSONObject:object))
    }
    static func intent() throws -> BrowserProfileReferenceIntent {
        try decode(snapshotJSON()).clearIntent(sessionID:"web-original",originalProfile:profile.lowercased(),requestID:request)
    }
    static func receipt(_ object: [String: Any]) throws -> BrowserProfileReferenceReceipt {
        try JSONDecoder().decode(BrowserProfileReferenceReceipt.self,from:JSONSerialization.data(withJSONObject:object))
    }
    @Test func frozenNullMutationAndOriginalQueryWire() throws {
        let original = try Self.intent()
        #expect(original.fingerprint == "e5e2a902282998ff6e58c23d6dc714dd2445cb3dbdb81038b0fab0136b7c3bcc")
        let command = BrokerRequest.clearWebProfileReference(original).json(seq:41)
        #expect(command["req"] as? String == "web_session_command")
        let mutation = try #require(command["mutation"] as? [String:Any])
        #expect(try JSONSerialization.data(withJSONObject:mutation,options:[.sortedKeys]) == BrowserProfileReferenceIntent.mutationBytes)
        let query = BrokerRequest.queryWebProfileReference(original).json(seq:42)
        #expect(query["mutation"] == nil)
        #expect(query["req"] as? String == "web_session_query")
        let sent = try #require(query["intent"] as? [String:Any])
        #expect(try JSONDecoder().decode(BrowserProfileReferenceIntent.self,from:JSONSerialization.data(withJSONObject:sent)) == original)
        #expect(original.created == 0 && original.bindingGeneration == 0 && original.revision == 0)
    }
    @Test func explicitZeroIsDifferentFromMissingBirthOrGenerations() throws {
        var raw = Self.snapshotJSON()
        raw["binding_generations"] = [:] as [String:UInt64]
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw = Self.snapshotJSON();raw.removeValue(forKey:"metadata_revisions")
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw = Self.snapshotJSON()
        var rows = raw["sessions"] as! [[String:Any]];rows[0].removeValue(forKey:"created_at");raw["sessions"]=rows
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw = Self.snapshotJSON();raw["binding_generations"] = ["web-original":true]
        #expect(throws:(any Error).self) {try Self.decode(raw)}
    }
    @Test func changedOrArchivedSourceNeverProducesDefaultTransition() throws {
        let original = try Self.decode(Self.snapshotJSON())
        #expect(throws:(any Error).self) {try original.clearIntent(sessionID:"another-session",originalProfile:Self.profile,requestID:Self.request)}
        #expect(throws:(any Error).self) {try original.clearIntent(sessionID:"web-original",originalProfile:UUID().uuidString,requestID:Self.request)}
        var raw = Self.snapshotJSON();var rows=raw["sessions"] as! [[String:Any]];rows[0]["archived"]=true;raw["sessions"]=rows
        let archived=try Self.decode(raw)
        #expect(throws:(any Error).self) {try archived.clearIntent(sessionID:"web-original",originalProfile:Self.profile,requestID:Self.request)}
        rows[0]["archived"]=false;rows[0].removeValue(forKey:"profile");raw["sessions"]=rows
        let alreadyDefault=try Self.decode(raw)
        #expect(throws:(any Error).self) {try alreadyDefault.clearIntent(sessionID:"web-original",originalProfile:Self.profile,requestID:Self.request)}
    }
    @Test func archiveClearRequiresExplicitOriginalSnapshotCapabilityAndOnlyTargetsItsCustomProfile() throws {
        var raw=Self.snapshotJSON(),rows=raw["sessions"] as! [[String:Any]];rows[0]["archived"]=true;raw["sessions"]=rows
        #expect(!(try Self.decode(raw)).canClearArchivedProfileReferences)
        raw["profile_reference_clear_archived"]=true
        let current=try Self.decode(raw),intent=try current.clearIntent(sessionID:"web-original",originalProfile:Self.profile,requestID:Self.request)
        #expect(current.canClearArchivedProfileReferences && intent.revision==0 && intent.bindingGeneration==0)
        #expect(throws:(any Error).self) {try current.clearIntent(sessionID:"web-original",originalProfile:UUID().uuidString,requestID:Self.request)}
        raw["profile_reference_clear_archived"]="true"
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw["profile_reference_clear_archived"]=true;rows[0].removeValue(forKey:"profile");raw["sessions"]=rows
        #expect(throws:(any Error).self) {try Self.decode(raw).clearIntent(sessionID:"web-original",originalProfile:Self.profile,requestID:Self.request)}
    }
    @Test func duplicateAndUnmatchedSnapshotIdentityFails() throws {
        var raw=Self.snapshotJSON();let rows=raw["sessions"] as! [[String:Any]];raw["sessions"]=rows+rows
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw=Self.snapshotJSON();raw["metadata_revisions"]=["another-session":0]
        #expect(throws:(any Error).self) {try Self.decode(raw)}
        raw=Self.snapshotJSON();raw["binding_generations"]=["web-original":UInt64.max]
        #expect(throws:(any Error).self) {try Self.decode(raw)}
    }
    @Test func savedReceiptRequiresOriginalTransitionCounters() throws {
        let original=try Self.intent()
        var row:[String:Any]=["intent":original.brokerJSON,"outcome":"saved","revision":1,"binding_generation":1]
        #expect(try Self.receipt(row).intent == original)
        row["revision"]=0
        #expect(throws:(any Error).self) {try Self.receipt(row)}
        row["revision"]=1;row["binding_generation"]=0
        #expect(throws:(any Error).self) {try Self.receipt(row)}
        row["outcome"]="unknown";row["binding_generation"]=1
        #expect(throws:(any Error).self) {try Self.receipt(row)}
        row["revision"]=NSNull();row["binding_generation"]=NSNull()
        #expect(try Self.receipt(row).outcome == .unknown)
        var conflicting=original.brokerJSON;conflicting["fingerprint"]=String(repeating:"0",count:64);row["intent"]=conflicting
        #expect(throws:(any Error).self) {try Self.receipt(row)}
    }
    @Test func actualBrokerDecoderPreservesReceiptScopeAndSequence() throws {
        var wire=Self.snapshotJSON();wire["seq"]=8;wire["res"]="web_sessions"
        let line=String(decoding:try JSONSerialization.data(withJSONObject:wire),as:UTF8.self)
        guard case .response(8,.webProfileReferences(let snapshot))=try BrokerDecoder.decode(line:line) else {Issue.record("typed snapshot did not reach the original response dispatcher");return}
        let original=try snapshot.clearIntent(sessionID:"web-original",originalProfile:Self.profile,requestID:Self.request)
        let row:[String:Any]=["intent":original.brokerJSON,"outcome":"rejected","revision":NSNull(),"binding_generation":NSNull()]
        let receiptLine=String(decoding:try JSONSerialization.data(withJSONObject:["seq":9,"res":"web_session_receipt","receipt":row]),as:UTF8.self)
        guard case .response(9,.webProfileReferenceReceipt(let rejected))=try BrokerDecoder.decode(line:receiptLine) else {Issue.record("typed receipt did not reach original dispatcher");return}
        #expect(rejected.intent==original && rejected.outcome == .rejected)
    }
}
