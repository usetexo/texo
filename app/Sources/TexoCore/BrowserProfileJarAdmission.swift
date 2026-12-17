import Foundation

/// One original journal instance per production Native owner. Constructed before
/// its Model/views, then injected into the account service and every jar client.
/// Restoration is synchronous. A stopped/corrupt owner never opens a fresh jar.
@MainActor public final class BrowserProfileJarAdmission {
    let journal: BrowserOperationJournal
    private var retired = false
    private var validation: (@MainActor () throws -> Void)?
    public init(root: String) throws { journal = try BrowserOperationJournal(root:root) }
    public func bindOwnerValidation(_ check: @escaping @MainActor () throws -> Void) throws {
        guard validation == nil,!retired else {throw CocoaError(.fileLocking)}
        try check();try journal.checkRoot();validation=check
    }
    func check() throws {
        guard !retired else {throw CocoaError(.fileLocking)}
        do {try validation?();try journal.checkRoot()}
        catch {retired=true;throw error}
    }
    public func allowsJar(_ token: String?) -> Bool {
        guard validation != nil else {return false}
        guard (try? check()) != nil else {return false}
        return journal.allowsProfileJar(token)
    }
    var hasOwnerBinding:Bool {validation != nil && (try? check()) != nil}
    public func retire() { retired=true }
}
