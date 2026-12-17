import Foundation
import Testing
@testable import TexoCore

@Suite struct WorkspacePersistenceRetryTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storedWriters: [String] = []
        private var remainingFailures: Int
        private var failing: Bool
        init(failures: Int = 0, failing: Bool = false) {
            remainingFailures = failures
            self.failing = failing
        }
        func setFailing(_ value: Bool) { lock.lock(); failing = value; lock.unlock() }
        func begin(_ writer: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            storedWriters.append(writer)
            if remainingFailures > 0 { remainingFailures -= 1; return false }
            return !failing
        }
        var writers: [String] { lock.lock(); defer { lock.unlock() }; return storedWriters }
    }

    private func edit(_ writer: String) -> WorkspacePersistence.Edit {
        WorkspacePersistence.Edit(before: Workspaces(), after: Workspaces(), identity: nil,
                                  excluded: [], writer: writer, automatic: false,
                                  moving: [], removedFolders: [])
    }

    private func waitUntil(_ seconds: TimeInterval, _ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    @Test func failedHeadRetriesAndKeepsOrder() async {
        let recorder = Recorder(failures: 1)
        let persistence = WorkspacePersistence { edit in
            guard recorder.begin(edit.writer) else { throw CocoaError(.fileWriteUnknown) }
            return nil
        }
        persistence.enqueue(edit("one"), revision: 1) { _ in }
        persistence.enqueue(edit("two"), revision: 2) { _ in }

        let drained = await waitUntil(8) { await persistence.flush() }
        #expect(drained, "队首失败后必须能把队列排空")

        let writers = recorder.writers
        #expect(writers.first == "one", "第一次写入来自队首")
        #expect(writers.last == "two", "后来的写入只能在队首成功之后")
        #expect(writers.filter { $0 == "one" }.count >= 2, "队首应被重试")
    }

    @Test func persistentFailureExposesBlockedThenRecovers() async {
        let recorder = Recorder(failing: true)
        let persistence = WorkspacePersistence { edit in
            guard recorder.begin(edit.writer) else { throw CocoaError(.fileWriteUnknown) }
            return nil
        }
        persistence.enqueue(edit("stuck"), revision: 3) { _ in }
        let blocked = await waitUntil(3) { persistence.blockedFailure != nil }
        #expect(blocked, "持续失败时应暴露 blockedFailure")
        #expect(await persistence.flush() == false, "阻塞期间 flush 不应报成功")

        recorder.setFailing(false)
        persistence.retry()
        let drained = await waitUntil(8) { await persistence.flush() }
        #expect(drained, "条件恢复后应能排空")
        let cleared = await waitUntil(2) { persistence.blockedFailure == nil }
        #expect(cleared, "排空后阻塞状态应清除")
    }

    @Test func manualRetryAdvancesTheHead() async {
        let recorder = Recorder(failures: 1)
        let persistence = WorkspacePersistence { edit in
            guard recorder.begin(edit.writer) else { throw CocoaError(.fileWriteUnknown) }
            return nil
        }
        persistence.enqueue(edit("only"), revision: 7) { _ in }
        persistence.retry()
        let drained = await waitUntil(5) { await persistence.flush() }
        #expect(drained)
    }
}
