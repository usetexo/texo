import TexoCore
import Combine
import Foundation

@MainActor
final class AgentAttachmentActionsViewModel: ObservableObject {
    @Published private(set) var opening = false
    @Published private(set) var error: String?
    private let files: any AgentAttachmentOpening

    init(files: any AgentAttachmentOpening = AgentAttachmentOpenService()) { self.files = files }

    func open(_ file: TranscriptRowSnapshot.FileSlot, remoteFiles: any RemoteFileReading) async -> URL? {
        guard !opening, file.url != nil || file.remote != nil else { return nil }
        opening = true
        defer { opening = false }
        do {
            let url: URL
            if let source = file.url {
                url = try await files.openingURL(for: source, name: file.name)
            } else if let remote = file.remote {
                url = try await files.openingURL(for: remote, name: file.name, files: remoteFiles)
            } else {
                return nil
            }
            error = nil
            return url
        } catch {
            if !FeedbackText.isCancellation(error) {
                let where_ = file.remote == nil ? "Make sure the file is still in the session directory, then retry." : "That machine may be offline; reconnect and try again."
                self.error = L10n.tr("Could not open attachment. %@\n%@", L10n.tr(where_), error.localizedDescription)
            }
            return nil
        }
    }
}
