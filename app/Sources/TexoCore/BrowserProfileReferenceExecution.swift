import Foundation

/// The eventual Model adapter must retain its original already-owned clients,
/// validate their original route/account/resource before and after IO, and never
/// connect a replacement account/remote. No transport or writer is created here.
@MainActor final class BrowserProfileReferenceExecution {
    enum Mode {case submit,query}
    typealias Validate = @MainActor (BrowserProfileReferenceScope,Mode) throws -> Void
    typealias Transact = @MainActor (BrowserProfileReferencePlan.Target,Mode) async throws -> BrowserProfileReferenceReceipt
    private let journal:BrowserOperationJournal
    private let scope:BrowserProfileReferenceScope
    private let validate:Validate
    private let transact:Transact
    init(journal:BrowserOperationJournal,scope:BrowserProfileReferenceScope,validate:@escaping Validate,transact:@escaping Transact) throws {
        _=try journal.referenceProgress(scope)
        self.journal=journal;self.scope=scope;self.validate=validate;self.transact=transact
    }
    private func checked(_ mode:Mode) throws -> BrowserProfileReferenceProgress {
        try validate(scope,mode)
        return try journal.referenceProgress(scope)
    }
    private func request(_ target:BrowserProfileReferencePlan.Target,mode:Mode) async throws -> BrowserProfileReferenceReceipt {
        _=try checked(mode)
        if case .submit = mode {try Task.checkCancellation()}
        let receipt=try await transact(target,mode)
        _=try checked(mode)
        guard receipt.intent==target.intent else {throw CocoaError(.fileReadCorruptFile)}
        try journal.recordReferenceReceipt(scope,receipt:receipt)
        return receipt
    }
    /// Only the same live journal that admitted this brand-new plan can submit.
    /// Repetition or process replacement is query-only for originally submitted
    /// children. An unsent child is never dispatched or queried during recovery.
    func runOriginal() async throws -> BrowserProfileReferenceProgress {
        _=try checked(.query)
        guard try journal.claimReferenceAdmission(scope) else {return try await queryOriginal()}
        defer {journal.endReferenceRun(scope)}
        try Task.checkCancellation()
        let plan=try checked(.submit).plan
        for target in plan.targets {
            try Task.checkCancellation()
            let progress=try checked(.submit)
            if let receipt=progress.receipts[target.intent.requestID] {
                if receipt.outcome == .saved {continue}
                return try await queryOriginal()
            }
            // Durable before IO. A failed persistence cannot send a command.
            try journal.markReferenceSubmitted(scope,requestID:target.intent.requestID)
            let receipt:BrowserProfileReferenceReceipt
            do {receipt=try await request(target,mode:.submit)}
            catch {
                // Query the original ID, never submit the body again. Account/
                // owner/root validation can deny even this readonly recovery.
                receipt=try await request(target,mode:.query)
            }
            if receipt.outcome != .saved {return try await queryOriginal()}
        }
        return try checked(.query)
    }
    func queryOriginal() async throws -> BrowserProfileReferenceProgress {
        let plan=try checked(.query).plan
        for target in plan.targets {
            let progress=try checked(.query)
            if let receipt=progress.receipts[target.intent.requestID],receipt.outcome != .unknown {continue}
            // Querying an unsent ID would itself seal a future child on Core.
            // Only the durably submitted original IDs are eligible for IO.
            if progress.submitted[target.intent.requestID] != true {continue}
            do {_=try await request(target,mode:.query)}
            catch {
                // A source-specific failure can leave this exact child unknown;
                // a retired owner must stop all further IO immediately.
                _=try checked(.query)
            }
        }
        return try checked(.query)
    }
    /// Must be immediately before calling Native pane/layout/store cleanup.
    /// Restored journals have no fresh admission and cannot repeat that work.
    func beginNativeCleanup() throws {
        try Task.checkCancellation()
        let progress=try checked(.submit)
        guard progress.allSaved else {throw CocoaError(.fileLocking)}
        try journal.beginNativeReferenceCleanup(scope,owner:scope.owner)
    }
}
