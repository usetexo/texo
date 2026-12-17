import Combine
import TexoCore
import Foundation

protocol AgentVisualizationLoading: Sendable {
    func load(_ source: AgentVisualization) async throws -> String
}
struct AgentVisualizationFileLoader: AgentVisualizationLoading {
    func load(_ source: AgentVisualization) async throws -> String {
        try await Task.detached(priority: .userInitiated) { try source.readHTML() }.value
    }
}

@MainActor
final class AgentVisualizationViewModel: ObservableObject {
    @Published private(set) var html: String?
    @Published private(set) var failure: String?
    @Published private(set) var revision = 0
    private(set) var loadedRevision = -1
    private let loader: any AgentVisualizationLoading
    private var requestID = UUID()
    init(loader: any AgentVisualizationLoading = AgentVisualizationFileLoader()) { self.loader = loader }
    func refresh() { revision += 1 }

    func load(_ source: AgentVisualization, remote: String?, files: any RemoteFileReading) async {
        let request = UUID()
        requestID = request
        failure = nil
        let requestedRevision = revision
        do {
            let value: String
            if let remote {
                let data = try await files.data(
                    remote: remote, path: source.path, limit: AgentVisualization.byteLimit
                )
                value = try await Task.detached(priority: .userInitiated) {
                    try AgentVisualization.decodeHTML(data)
                }.value
            } else {
                value = try await loader.load(source)
            }
            guard !Task.isCancelled, requestID == request else { return }
            html = value
            loadedRevision = requestedRevision
        } catch {
            guard !Task.isCancelled, requestID == request else { return }
            html = nil; failure = error.localizedDescription
        }
    }
}
