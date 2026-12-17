import Combine
import TexoCore
import Foundation

struct SavedPromptRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let preview: String
    let heading: String?
}

/// UI projections and an uncommitted editor; the library owns all saved values.
@MainActor
final class SavedPromptsViewModel: ObservableObject {
    @Published private(set) var rows: [SavedPromptRow] = []
    @Published var query = "" { didSet { projectRows() } }
    @Published private(set) var editing = false
    @Published var title = ""
    @Published var text = ""
    @Published var showsName = false
    @Published private(set) var feedbackError: String?
    private var editingID: UUID?
    private let library: SavedPromptLibrary
    private var subscription: AnyCancellable?
    private var failures: [String: String] = [:]

    init(library: SavedPromptLibrary = .shared) {
        self.library = library
        subscription = library.changes.sink { [weak self] in self?.project() }
        project()
    }

    var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func create(from draft: String) {
        editingID = nil
        text = draft
        title = ""
        showsName = false
        editing = true
    }

    func edit(_ id: UUID) {
        guard let prompt = library.prompts.first(where: { $0.id == id }) else { return }
        editingID = id
        title = prompt.title
        showsName = prompt.title != SavedPrompt.automaticTitle(for: prompt.text)
        text = prompt.text
        editing = true
    }

    func cancelEditing() { editing = false }

    @discardableResult
    func save() -> Bool {
        guard canSave else { return false }
        do {
            try library.save(id: editingID, title: title, text: text)
            setFailure(nil, source: "save")
            editing = false
            query = ""
            return true
        } catch {
            setFailure(L10n.tr("Prompt was not saved. Keep the text and try again.\n%@", String(describing: error)), source: "save")
            return false
        }
    }

    func delete(_ id: UUID) {
        do {
            try library.delete(id)
            setFailure(nil, source: "delete")
        } catch {
            setFailure(L10n.tr("Prompt was not deleted. Try again.\n%@", String(describing: error)), source: "delete")
        }
    }

    func appending(_ id: UUID, to draft: String) -> String? {
        library.prompts.first(where: { $0.id == id })?.appending(to: draft)
    }

    func reload() { do { try library.reload() } catch { /* Projected by the model notification. */ } }

    private func project() {
        projectRows()
        setFailure(library.loadError.map { L10n.tr("Could not load saved prompts. Reload and try again.\n%@", String(describing: $0)) }, source: "load")
    }

    private func projectRows() {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = library.prompts.filter {
            search.isEmpty || $0.title.localizedStandardContains(search) || $0.text.localizedStandardContains(search)
        }.map { prompt in
            SavedPromptRow(id: prompt.id, title: prompt.title,
                           preview: String(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)),
                           heading: prompt.title == SavedPrompt.automaticTitle(for: prompt.text) ? nil : prompt.title)
        }
        if rows != next { rows = next }
    }

    private func setFailure(_ message: String?, source: String) {
        failures[source] = message
        let next = failures.keys.sorted().compactMap { failures[$0] }.joined(separator: "\n\n")
        let error = next.isEmpty ? nil : next
        if feedbackError != error { feedbackError = error }
    }
}
