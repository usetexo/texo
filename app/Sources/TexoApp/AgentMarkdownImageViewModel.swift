import AppKit
import Combine
import TexoCore
import Foundation

protocol AgentMarkdownImageLoading: Sendable {
    func load(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        files: any RemoteFileReading, allowRemoteFetch: Bool
    ) async throws -> AgentMarkdownImageLoader.Loaded
}
struct LiveAgentMarkdownImageLoader: AgentMarkdownImageLoading {
    func load(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        files: any RemoteFileReading, allowRemoteFetch: Bool
    ) async throws -> AgentMarkdownImageLoader.Loaded {
        try await AgentMarkdownImageLoader.load(
            source,
            directory: directory,
            remote: remote,
            files: files,
            allowRemoteFetch: allowRemoteFetch
        )
    }
}

@MainActor
final class AgentMarkdownImageViewModel: ObservableObject {
    @Published private(set) var image: NSImage?
    @Published private(set) var failure: String?
    @Published private(set) var awaitingUserApproval = false
    private let loader: any AgentMarkdownImageLoading
    private let files: any AgentImageFiles
    private var requestID = UUID()
    private var original: NSImage?

    init(loader: any AgentMarkdownImageLoading = LiveAgentMarkdownImageLoader(), files: any AgentImageFiles = AgentImageFileService()) {
        self.loader = loader
        self.files = files
    }
    func load(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        remoteFiles: any RemoteFileReading, allowRemoteFetch: Bool = false
    ) async {
        let request = UUID()
        requestID = request
        image = nil; failure = nil; original = nil
        if source.isRemoteHTTP && !allowRemoteFetch {
            awaitingUserApproval = true
            return
        }
        awaitingUserApproval = false
        do {
            let loaded = try await loader.load(
                source, directory: directory, remote: remote, files: remoteFiles,
                allowRemoteFetch: allowRemoteFetch
            )
            guard !Task.isCancelled, request == requestID else { return }
            image = loaded.nsImage
            original = loaded.originalImage
        } catch {
            guard !Task.isCancelled, request == requestID else { return }
            failure = error.localizedDescription
        }
    }
    func preview(_ source: AgentMarkdownImage, directory: String?, remote: String?) async -> AgentImagePreviewItem? {
        guard let image else { return nil }
        let url = try? source.resolvedURL(directory: directory, remote: nil)
        let file = remote == nil && url?.isFileURL == true ? url : nil
        var picture = original ?? image
        if let file, let full = await files.original(at: file) { picture = full }
        guard !Task.isCancelled else { return nil }
        return AgentImagePreviewItem(image: picture, name: source.name, fileURL: file)
    }
}
