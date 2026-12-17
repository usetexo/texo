import AppKit
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct AgentDiagnosticsEditionTests {
    @Test func publicComposerHidesLogsForModernAndLegacyRuntimeCapabilities() throws {
        try #require(BuildEdition.current == .external)
        for modern in [false, true] {
            let model = AgentStreamModel(probeSessionID: "diagnostics-edition", agentTool: "texo-agent")
            defer { model.detach() }
            var event: [String: Any] = ["seq": 1, "type": "session_started", "agent": "texo-agent",
                                      "capabilities": ["diagnostic_export", "files"]]
            if modern { event["protocol_version"] = 1 }
            let data = try JSONSerialization.data(withJSONObject: event)
            model.ingestForProbe(String(decoding: data, as: UTF8.self))
            #expect(model.panelCapabilities.values.contains("diagnostic_export"))
            let composer = AgentComposerContainerNSView(model: model)
            func containsLogs(_ view: NSView) -> Bool {
                if let button = view as? NativeCustomButton, button.titleText == "日志" { return true }
                return view.subviews.contains(where: containsLogs)
            }
            for width: CGFloat in [360, 760, 360] {
                composer.frame = NSRect(x: 0, y: 0, width: width, height: 160)
                _ = composer.syncAndLayout(width: width)
                #expect(!containsLogs(composer))
            }
        }
    }

    @Test func publicLogsEntrypointsLeaveWindowsAndFilesystemUntouched() async throws {
        try #require(BuildEdition.current == .external)
        _ = NSApplication.shared
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        NativeCtxAgentLogsSheet.present(sessionID: "fixture", remote: nil, in: nil)
        #expect(Set(NSApp.windows.map(ObjectIdentifier.init)) == existingWindows)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-public-diagnostics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("agents/fixture"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = AgentLogExportService(root: root)
        #expect(await service.directoryExists(sessionID: "fixture") == false)
        do {
            _ = try await service.export(sessionID: "fixture")
            Issue.record("Public diagnostic export unexpectedly succeeded")
        } catch AgentLogExportService.ExportError.diagnosticsDisabled {
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("log-reports").path))
    }
}
