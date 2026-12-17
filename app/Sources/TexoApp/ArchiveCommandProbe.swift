import AppKit
import TexoCore
import Foundation

/// Explicit opt-in transport harness over the real native WorkspaceModel and
/// private account replica. Fixture layout is not a logged-in user's layout.
enum ArchiveCommandProbe {
    @MainActor static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let root=env["TEXO_HOME"],root.hasPrefix("/tmp/"),
              (try? String(contentsOfFile:root+"/.archive-management-root",encoding:.utf8))=="isolated\n" else {
            print("Archive integration refused: private marked TEXO_HOME required"); return false
        }
        do {try PrivateModelProbeSeed.prepare(root:root)}catch {print("Archive integration refused: private Model seeds unavailable");return false}
        final class State {var done=false;var passed=false}
        let state=State()
        Task { @MainActor in
            let model=WorkspaceModel()
            await model.connectArchiveProbe()
            defer {model.stop();state.done=true}
            guard model.archiveConnectedSources.contains(""),NSApp.windows.allSatisfy({!$0.isVisible}),
                  NSApp.activationPolicy() == .prohibited else {return}
            try? Data("ready\n".utf8).write(to:URL(fileURLWithPath:root+"/archive-host-ready"))
            let deadline=Date().addingTimeInterval(180)
            while !FileManager.default.fileExists(atPath:root+"/archive-host-stop"),Date()<deadline {
                if NSApp.windows.contains(where:{$0.isVisible}) {return}
                try? await Task.sleep(for:.milliseconds(50))
            }
            state.passed=FileManager.default.fileExists(atPath:root+"/archive-host-stop") && NSApp.windows.allSatisfy({!$0.isVisible})
        }
        let deadline=Date().addingTimeInterval(190)
        while !state.done,Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        print("archive native fixture host prohibited; visible windows=\(NSApp.windows.filter(\.isVisible).count); passed=\(state.passed)")
        return state.done && state.passed
    }
}
