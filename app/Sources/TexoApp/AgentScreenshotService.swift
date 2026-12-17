import TexoCore
import CoreGraphics
import Foundation

@MainActor
protocol AgentScreenshotCapturing: AnyObject {
    /// A cancelled system selection has no attachment.
    func capture() async throws -> AgentAttachmentFile?
}

/// The system picker supports region selection, Space for a window, and Esc to cancel.
/// Shared across sessions so two composers cannot open competing screen pickers.
@MainActor
final class AgentScreenshotService: AgentScreenshotCapturing {
    static let shared = AgentScreenshotService()
    private let access: () -> Bool
    private let command: [String]
    private var capturing = false

    init(access: @escaping () -> Bool = {
        CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    }, command: [String] = ["/usr/sbin/screencapture", "-i", "-x", "-o", "-t", "png"]) {
        self.access = access
        self.command = command
    }

    func capture() async throws -> AgentAttachmentFile? {
        guard !capturing else { throw CaptureError.busy }
        try Task.checkCancellation()
        guard access() else { throw CaptureError.permission }
        capturing = true
        defer { capturing = false }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-screenshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let file = directory.appendingPathComponent("截图-\(formatter.string(from: Date())).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst()) + [file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try Task.checkCancellation()
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            // Serialize cancellation with launch; cleanup waits for actual process exit.
            Task { @MainActor in
                if process.isRunning { process.terminate() }
            }
        }
        try Task.checkCancellation()
        // screencapture exits with 1 and no file on Esc. Control can redirect to the clipboard.
        guard FileManager.default.fileExists(atPath: file.path) else {
            if status == 0 || status == 1 { return nil }
            throw CaptureError.failed
        }
        guard status == 0 else { throw CaptureError.failed }
        return try await AgentAttachmentService().read(file)
    }

    enum CaptureError: LocalizedError {
        case busy, permission, failed
        var errorDescription: String? {
            switch self {
            case .busy: L10n.tr("Another session is taking a screenshot. Finish or cancel it first.")
            case .permission: L10n.tr("Allow Texo in System Settings → Privacy & Security → Screen & System Audio Recording, then retry. Reopen Texo if prompted.")
            case .failed: L10n.tr("Could not take a screenshot. Try again.")
            }
        }
    }
}
