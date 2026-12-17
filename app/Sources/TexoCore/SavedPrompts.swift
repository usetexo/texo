import Combine
import Foundation

public struct SavedPrompt: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var text: String

    public init(id: UUID = UUID(), title: String, text: String) {
        self.id = id
        self.title = title
        self.text = text
    }

    public static func automaticTitle(for text: String) -> String {
        let opening = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).first ?? ""
        return String(opening.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reuse never sends a message or consumes the existing draft.
    public func appending(to draft: String) -> String {
        draft.isEmpty ? text : draft + (draft.hasSuffix("\n\n") ? "" : draft.hasSuffix("\n") ? "\n" : "\n\n") + text
    }
}

/// One local library per TEXO_HOME, shared by all session/window presentation models.
/// Publish only after an atomic write succeeds; failed edits keep the old library intact.
@MainActor
public final class SavedPromptLibrary {
    public static let shared = SavedPromptLibrary()
    public private(set) var prompts: [SavedPrompt] = []
    public private(set) var loadError: Error?
    public var changes: AnyPublisher<Void, Never> { changed.eraseToAnyPublisher() }
    private let changed = PassthroughSubject<Void, Never>()
    private struct DirectEntry {
        weak var owner: AnyObject?
        let handler: @MainActor () -> Void
    }
    private var directEntries: [DirectEntry] = []
    private let url: URL

    public func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        directEntries.removeAll { $0.owner == nil || $0.owner === owner }
        directEntries.append(DirectEntry(owner: owner, handler: handler))
    }

    public func removeDirectObserver(_ owner: AnyObject) {
        directEntries.removeAll { $0.owner == nil || $0.owner === owner }
    }

    private func emitChange() {
        changed.send()
        directEntries.removeAll { $0.owner == nil }
        let snapshot = directEntries
        for entry in snapshot where entry.owner != nil {
            entry.handler()
        }
    }

    private struct Document: Codable {
        let version: Int
        let prompts: [SavedPrompt]
    }

    public enum Failure: Error {
        case invalidDocument, emptyPrompt, missingPrompt, unreadableLibrary
    }

    public init(url: URL = URL(fileURLWithPath: Paths.root()).appendingPathComponent("saved-prompts.json")) {
        self.url = url
        do { try reload() } catch { loadError = error }
    }

    public func reload() throws {
        do {
            let values: [SavedPrompt]
            do {
                let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
                guard document.version == 1,
                      Set(document.prompts.map(\.id)).count == document.prompts.count,
                      document.prompts.allSatisfy({ Self.valid(title: $0.title, text: $0.text) }) else {
                    throw Failure.invalidDocument
                }
                values = document.prompts
            } catch CocoaError.fileReadNoSuchFile {
                values = []
            }
            let needsUpdate = prompts != values || loadError != nil
            prompts = values
            loadError = nil
            if needsUpdate { emitChange() }
        } catch {
            loadError = error
            emitChange()
            throw error
        }
    }

    @discardableResult
    public func save(id: UUID? = nil, title: String = "", text: String) throws -> UUID {
        guard loadError == nil else { throw Failure.unreadableLibrary }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Persist a nonempty label so existing libraries and rollback builds keep
        // reading the same version-1 format. Naming is optional at the input edge.
        let title = name.isEmpty ? SavedPrompt.automaticTitle(for: text) : name
        guard Self.valid(title: title, text: text) else { throw Failure.emptyPrompt }
        var next = prompts
        let promptID: UUID
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { throw Failure.missingPrompt }
            next[index] = SavedPrompt(id: id, title: title, text: text)
            promptID = id
        } else if let existing = next.first(where: { $0.title == title && $0.text == text }) {
            return existing.id
        } else {
            let prompt = SavedPrompt(title: title, text: text)
            next.insert(prompt, at: 0)
            promptID = prompt.id
        }
        try commit(next)
        return promptID
    }

    public func delete(_ id: UUID) throws {
        guard loadError == nil else { throw Failure.unreadableLibrary }
        guard prompts.contains(where: { $0.id == id }) else { throw Failure.missingPrompt }
        try commit(prompts.filter { $0.id != id })
    }

    private func commit(_ next: [SavedPrompt]) throws {
        guard next != prompts else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(version: 1, prompts: next))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        prompts = next
        emitChange()
    }

    private static func valid(title: String, text: String) -> Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
