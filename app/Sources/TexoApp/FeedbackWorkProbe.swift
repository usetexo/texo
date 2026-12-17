import AppKit
import TexoCore

/// A populated sidebar must not schedule hundreds of empty feedback projections
/// for unrelated workspace notifications. Errors still activate their own scope.
enum FeedbackWorkProbe {
    @MainActor static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("feedbackwork")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "a", name: "A"), Workspace(id: "b", name: "B")])
        let window = WindowState(workspaceID: "a"), otherWindow = WindowState(workspaceID: "b")
        model.register(window); model.register(otherWindow)
        let rows = (0..<256).map { FeedbackViewModel(model: model, window: window, session: "row-\($0)") }
        let overview = FeedbackViewModel(model: model, window: window)
        let other = FeedbackViewModel(model: model, window: otherWindow)
        let optimized = ProcessInfo.processInfo.environment["TEXO_FEEDBACK_EMPTY_CONTEXT"] != "0"
        var ok = true
        func check(_ value: Bool, _ name: String) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        ProbeSupport.settle(0.05)
        check(rows.allSatisfy { $0.items.isEmpty } && overview.items.isEmpty && other.items.isEmpty,
              "healthy sidebar begins with empty feedback projections")
        func exercise(_ count: Int) -> Int {
            let before = FeedbackViewModel.captureCount
            for _ in 0..<count {
                model.objectWillChange.send()
                window.objectWillChange.send()
                ProbeSupport.settle(0.001)
            }
            ProbeSupport.settle(0.01)
            return FeedbackViewModel.captureCount - before
        }
        let start = ProcessInfo.processInfo.systemUptime
        let captures = exercise(128)
        print("METRIC feedbackwork " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "rowProjections": rows.count, "contextEvents": 256, "captures": captures,
            "elapsedMS": (ProcessInfo.processInfo.systemUptime - start) * 1000
        ]), as: UTF8.self))
        check(optimized ? captures == 0 : captures >= rows.count,
              optimized ? "unrelated context events schedule no empty captures" : "control exercises empty captures")
        model.feedback.report(source: "work-fixture", scope: .init(workspace: "a", window: window.id, session: "row-0"),
            title: "需要处理", message: "检查后重试", diagnostics: "fixture")
        ProbeSupport.settle(0.05)
        check(rows[0].items.count == 1 && rows.dropFirst().allSatisfy { $0.items.isEmpty }
              && overview.items.count == 1 && other.items.isEmpty,
              "new errors activate only the correct row and workspace")
        window.workspaceID = "b"; ProbeSupport.settle(0.05)
        check(rows[0].items.isEmpty && overview.items.isEmpty, "workspace changes hide errors from the previous workspace")
        window.workspaceID = "a"; ProbeSupport.settle(0.05)
        check(rows[0].items.count == 1 && overview.items.count == 1,
              "hidden unresolved errors reappear on return to their workspace")
        model.feedback.resolve(source: "work-fixture"); ProbeSupport.settle(0.05)
        check(rows.allSatisfy { $0.items.isEmpty } && overview.items.isEmpty && other.items.isEmpty,
              "resolution clears the corresponding projections")
        let afterResolution = withExtendedLifetime((rows, overview, other)) { exercise(16) }
        check(optimized ? afterResolution == 0 : afterResolution >= rows.count,
              optimized ? "resolved feedback resumes skipping empty captures" : "control continues empty captures after resolution")
        return ok
    }
}
