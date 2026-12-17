import Foundation

extension BrowserAccountService {
    /// Validate admission storage before a production Model can mutate anything.
    public static func validatePersistentJournal(root:String) throws {
        _ = try BrowserOperationJournal(root:root)
    }
}
