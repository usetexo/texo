import Foundation
import Testing
@testable import TexoCore

struct TerminalUsageTests {
    private var screen: String {
        """
        ─────────────────────────────────────
          Settings  Status  Config  Usage  Stats

          Session
          Total cost:            $0.62
          Total duration (API):  1m 36s
          Total duration (wall): 18m 7s
          Total code changes:    0 lines added, 0 lines removed
          Usage by model:
            claude-haiku-5-5: 1.2k input, 14 output, 0 cache read, 0 cache write ($0.0001)
            claude-opus-5-5: 4.6k input, 5.7k output, 1.4m cache read,
              27.3k cache write ($0.62)
          Prompt cache (main): 22 requests · 97% of input tokens from cache · no misses · warm (1h)

          Current session
          █████████░░░░░░░░░░░ 43% used
          Resets 4:59pm (America/New_York)

          Current week (all models)
          ███░░░░░░░░░░░░░░░░░ 15.5% used
          Resets Oct 27 at 12:00pm (America/New_York)

          Current week (Sonnet only)
          ░░░░░░░░░░░░░░░░░░░░
          0% used
          Resets Oct 27 at 12:00pm (America/New_York)

          Esc to cancel
        """
    }

    @Test func usagePreservesQuotaCostAndWrappedModelDetails() throws {
        let usage = try #require(TerminalUsage.parse(screen))
        #expect(usage.windows.map(\.percent) == [43, 15.5, 0])
        #expect(usage.windows[0].details == ["Resets 4:59pm (America/New_York)"])
        #expect(usage.windows[2].details.count == 1)
        #expect(usage.summary.count == 5)
        #expect(usage.summary[0].value == "$0.62")
        #expect(usage.models.count == 2)
        #expect(usage.models[0].cost == "$0.0001")
        #expect(usage.models[1].tokens.map(\.value) == ["4.6k", "5.7k", "1.4m", "27.3k"])
        #expect(usage.models[1].details == nil)
        #expect(usage.notes.isEmpty)
    }

    @Test func sessionOnlyAndQuotaOnlyAccountsBothWork() throws {
        let header = "Settings Status Config Usage Stats\n"
        let cost = try #require(TerminalUsage.parse(header + "Session\nTotal cost: $0.00"))
        #expect(cost.windows.isEmpty)
        let quota = try #require(TerminalUsage.parse(header + "Current session\n100% used\nResets in 1h"))
        #expect(quota.summary.isEmpty)
        #expect(quota.windows[0].percent == 100)
    }

    @Test func unknownPagesAndUnanchoredProseStayInTerminal() {
        #expect(TerminalUsage.parse("Current session\n43% used") == nil)
        #expect(TerminalUsage.parse("Settings Status Config Usage Stats\nLoading usage…") == nil)
        #expect(TerminalUsage.parse("Settings Status Config Usage Stats\nStatus\nCurrent session\n97% of input tokens from cache") == nil)
        #expect(TerminalUsage.parse("Settings Status Config Usage Stats\nCurrent session\n143% used") == nil)
        #expect(TerminalUsage.parse("Settings Status Config Usage Stats\nCurrent session\n-1% used") == nil)
    }

    @Test func unknownFieldsAndUnavailableQuotaRemainVisible() throws {
        let usage = try #require(TerminalUsage.parse(screen + "\nExtra usage\nExtra usage is not enabled\nLearn more at https://claude.ai/settings/usage"))
        #expect(usage.windows.last?.percent == nil)
        #expect(usage.windows.last?.details.count == 2)
        let changed = try #require(TerminalUsage.parse(screen.replacingOccurrences(of: "14 output", with: "14 output (including reasoning)")))
        #expect(changed.models[0].details == "14 output (including reasoning)")
    }
}
