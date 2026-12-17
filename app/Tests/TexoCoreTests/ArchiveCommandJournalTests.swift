import XCTest
@testable import TexoCore
final class ArchiveCommandJournalTests:XCTestCase {
    func testAdmissionIsDurableAndCannotChangeOriginalIntent() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let store=ArchiveCommandJournal(root:root.path),id=UUID().uuidString
        XCTAssertNil(try store.read(id));XCTAssertFalse(FileManager.default.fileExists(atPath:root.path))
        let original=ArchiveCommandJournal.Intent(requestID:id,target:"remote/s",machine:"remote",session:"s",created:42,resource:"scope",operation:"delete",workspace:"w",documents:["d"])
        XCTAssertEqual(try store.begin(original).outcome,"unknown")
        XCTAssertEqual(try ArchiveCommandJournal(root:root.path).read(id)?.intent,original)
        var changed=original;changed.moveDocuments=true
        XCTAssertThrowsError(try store.begin(changed))
        XCTAssertEqual(try store.read(id)?.intent,original)
        try store.write(.init(intent:original,outcome:"saved"))
        XCTAssertEqual(try store.begin(original).outcome,"saved")
    }
    func testCorruptionAndInvalidIDsNeverBecomeEmptyLedger() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let store=ArchiveCommandJournal(root:root.path),id=UUID().uuidString.lowercased()
        let intent=ArchiveCommandJournal.Intent(requestID:id,target:"a",machine:"local",session:"a",created:1,resource:nil,operation:"archive",workspace:nil,documents:[])
        _=try store.begin(intent)
        let file=root.appendingPathComponent("archives/command-receipts/\(id).json")
        try Data("broken".utf8).write(to:file)
        XCTAssertThrowsError(try store.read(id));XCTAssertThrowsError(try store.begin(intent))
        XCTAssertEqual(try String(contentsOf:file,encoding:.utf8),"broken")
        XCTAssertThrowsError(try store.read("../../state"))
    }
}
