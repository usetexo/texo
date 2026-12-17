import Foundation
import XCTest
@testable import TexoCore

final class ScheduledTasksTests: XCTestCase {
    private func task(kind: String = #""kind":"every","seconds":90"#) throws -> ScheduledTask {
        try JSONDecoder().decode(ScheduledTask.self, from: Data("""
        {"id":"abc123","title":"任务","prompt":"读仓库","cwd":"/tmp","permission":"read-only",
         "spec":{\(kind)},"enabled":false,"created_at_ms":10,"next_run_at_ms":100,"runs":3,
         "last":{"at_ms":99,"session":"sess01","status":"started","late_ms":0},"workspace":"ws"}
        """.utf8))
    }
    func testEditingPreservesIdentityAndExactInterval() throws {
        let draft = ScheduleDraft(task: try task())
        XCTAssertEqual(draft.taskID, "abc123")
        XCTAssertEqual(draft.interval, "90"); XCTAssertEqual(draft.intervalUnit, "s")
        XCTAssertEqual(Array(draft.arguments.prefix(2)), ["update", "abc123"])
        XCTAssertTrue(draft.arguments.contains("90s"))
        XCTAssertFalse(draft.arguments.contains("--disabled"), "editing must preserve ledger enable state")
    }
    func testNoWorkspaceDoesNotFallBackToCurrentWorkspace() {
        let draft = ScheduleDraft(cwd: "/tmp", workspace: "")
        XCTAssertTrue(draft.arguments.contains("--no-workspace"))
        XCTAssertFalse(draft.arguments.contains("--workspace"))
    }
    func testArgumentsKeepUntrustedTextAsSingleValues() {
        var draft = ScheduleDraft(cwd: "/tmp/a b", workspace: "ws")
        draft.title = "name; $(touch /tmp/no)"; draft.prompt = "line one\nline two 'quotes'"
        let args = draft.arguments
        XCTAssertEqual(args[args.firstIndex(of: "--title")! + 1], draft.title)
        XCTAssertEqual(args[args.firstIndex(of: "--prompt")! + 1], draft.prompt)
        XCTAssertEqual(args[args.firstIndex(of: "--cwd")! + 1], "/tmp/a b")
    }
    func testDraftValidationAndReadOnlyDefault() {
        var draft = ScheduleDraft(cwd: "/tmp", workspace: "ws")
        XCTAssertEqual(draft.permission, "read-only"); XCTAssertNotNil(draft.validation())
        draft.title = "check"; draft.prompt = "read"; draft.frequency = .every
        draft.intervalUnit = "s"; draft.interval = "59"; XCTAssertNotNil(draft.validation())
        draft.interval = "60"; XCTAssertNil(draft.validation())
        draft.interval = String(UInt64.max); XCTAssertNotNil(draft.validation())
        draft.interval = "-1"; XCTAssertNotNil(draft.validation())
    }
    func testOnceValidationRejectsCurrentMinute() {
        let now = Date(timeIntervalSince1970: 1_800_000_020)
        var draft = ScheduleDraft(cwd: "/tmp", workspace: "", now: now)
        draft.title = "check"; draft.prompt = "read"; draft.frequency = .once
        draft.time = now; XCTAssertNotNil(draft.validation(now: now))
        draft.time = now.addingTimeInterval(120); XCTAssertNil(draft.validation(now: now))
    }
    func testCompletedOnceCanBeEditedWithoutRecreatingHistory() throws {
        let draft = ScheduleDraft(task: try task(kind: #""kind":"once","at_ms":1000"#))
        XCTAssertNil(draft.validation())
        XCTAssertEqual(draft.arguments.first, "update")
    }
    func testTimerStatusDistinguishesLoadedAndInstalled() throws {
        let state = try JSONDecoder().decode(ScheduleTimerStatus.self, from: Data(#"{"installed":true,"active":false}"#.utf8))
        XCTAssertTrue(state.installed); XCTAssertFalse(state.active)
    }
    func testAgentDecodingDefaultsToBuiltinAndCarriesTheChosenOne() throws {
        let legacy = try task()
        XCTAssertNil(legacy.agent?.name)
        XCTAssertEqual(ScheduleDraft(task: legacy).agent, .ctxAgent)

        let json = #"{"id":"a1","title":"t","prompt":"p","cwd":"/tmp","permission":"read-only","agent":{"kind":"tui","program":"claude"},"spec":{"kind":"every","seconds":90},"enabled":true,"created_at_ms":0,"next_run_at_ms":1,"runs":0}"#
        let chosen = try JSONDecoder().decode(ScheduledTask.self, from: Data(json.utf8))
        XCTAssertEqual(chosen.agent?.name, "claude")
        let draft = ScheduleDraft(task: chosen)
        XCTAssertEqual(draft.agent, .claude)
        let args = draft.arguments
        XCTAssertEqual(args[args.firstIndex(of: "--agent")! + 1], "claude")
        XCTAssertFalse(args.contains("--permission"), "审批档位只对内置 agent 有意义")
    }
    func testBuiltinAgentSendsItsPermission() {
        var draft = ScheduleDraft(cwd: "/tmp", workspace: "ws")
        draft.title = "t"; draft.prompt = "p"
        XCTAssertEqual(draft.agent, .ctxAgent)
        XCTAssertTrue(draft.agent.usesPermission)
        let args = draft.arguments
        XCTAssertEqual(args[args.firstIndex(of: "--agent")! + 1], "texo-agent")
        XCTAssertEqual(args[args.firstIndex(of: "--permission")! + 1], "read-only")
    }
    func testLoopDraftPreservesFiveStatesAndGuards() throws {
        var original = try task()
        original.session_mode = "reuse_loop"; original.loop_session_id = "loop01"
        original.loop_state = .needs_attention; original.loop_summary = "review"
        original.max_consecutive_failures = 2; original.min_quota_remaining_percent = 25
        original.turn_timeout_seconds = 120; original.max_active_children = 1
        let draft = ScheduleDraft(task: original)
        XCTAssertTrue(draft.reuseLoop); XCTAssertEqual(draft.loopSessionID, "loop01")
        for (flag, expected) in [("--session-mode", "reuse_loop"), ("--max-consecutive-failures", "2"),
                                 ("--min-quota-remaining-percent", "25"), ("--turn-timeout-seconds", "120"), ("--max-active-children", "1")] {
            XCTAssertEqual(draft.arguments[draft.arguments.firstIndex(of: flag)! + 1], expected)
        }
        for state in ["watching", "running", "needs_attention", "quota_paused", "error"] {
            let data = try JSONSerialization.data(withJSONObject: state, options: .fragmentsAllowed)
            XCTAssertFalse(try JSONDecoder().decode(LoopState.self, from: data).label.isEmpty)
        }
    }
    func testTemplatePopulatesAnEditableLoopAndRejectsInvalidGuards() throws {
        let template = try JSONDecoder().decode(LoopTemplate.self, from: Data(#"{"id":"production-watchdog","title":"Production Watchdog","prompt":"Inspect health","every":"5m"}"#.utf8))
        var draft = ScheduleDraft(cwd: "/tmp", workspace: "")
        draft.apply(template)
        XCTAssertTrue(draft.reuseLoop); XCTAssertEqual(draft.interval, "5"); XCTAssertNil(draft.validation())
        draft.prompt = "customize health checks"; XCTAssertEqual(draft.prompt, "customize health checks")
        draft.minQuotaRemainingPercent = "101"; XCTAssertNotNil(draft.validation())
        draft.minQuotaRemainingPercent = "0"; draft.agent = .claude; XCTAssertNotNil(draft.validation())
    }

}
