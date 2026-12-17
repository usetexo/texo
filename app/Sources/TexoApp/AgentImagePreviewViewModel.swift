import Combine
import Foundation

@MainActor
final class AgentImagePreviewViewModel: ObservableObject {
    @Published private(set) var saving = false
    @Published var saveError: String?
    private let files: any AgentImageFiles

    init(files: any AgentImageFiles = AgentImageFileService()) { self.files = files }
    func save(from source: URL, to destination: URL) async {
        guard !saving, source.standardizedFileURL != destination.standardizedFileURL else { return }
        saving = true
        defer { saving = false }
        do { try await files.saveOriginal(from: source, to: destination); saveError = nil }
        catch { if !FeedbackText.isCancellation(error) { saveError = error.localizedDescription } }
    }
}
