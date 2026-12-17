import AppKit
import Foundation

protocol AgentImageFiles: Sendable {
    @MainActor func original(at url: URL) async -> NSImage?
    func saveOriginal(from source: URL, to destination: URL) async throws
}

struct AgentImageFileService: AgentImageFiles {
    func original(at url: URL) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { UncheckedSendableBox(NSImage(contentsOf: url)) }.value.value
    }
    func saveOriginal(from source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let bytes = try Data(contentsOf: source)
            try bytes.write(to: destination, options: .atomic)
        }.value
    }
}
