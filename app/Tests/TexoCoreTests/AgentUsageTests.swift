import Foundation
import Testing
@testable import TexoCore

@Suite("面板额度")
struct AgentUsageTests {
    @Test("局部更新与倒序回放不会丢周额度或覆盖较新的窗口")
    func replay() {
        var usage = AgentUsage()
        usage.ingest(["type": "rate_limit", "windows": [["id": "five_hour", "utilization": 0.7]]], seq: 10)
        usage.ingest(["type": "rate_limit", "plan": "max", "five_hour": ["utilization": 0.2], "seven_day": ["utilization": 0.85, "resets_at": 1790200000]], seq: 3)
        #expect(usage.windows.map(\.percent) == ["70%", "85%"])
        #expect(usage.windows.last?.resetsAt == Date(timeIntervalSince1970: 1790200000))
        #expect(usage.plan == "max")
        usage.ingest(["type": "rate_limit", "plan": NSNull(), "windows": []], seq: 11)
        #expect(usage.windows.count == 2)
        #expect(usage.plan == "max")
        usage.ingest(["type": "rate_limit", "windows": [["id": "seven_day", "utilization": 0.9, "resets_at": NSNull()]]], seq: 12)
        #expect(usage.windows.last?.label == "Weekly · All Models")
        #expect(usage.windows.last?.resetsAt == Date(timeIntervalSince1970: 1790200000))
    }

    @Test("无效数据不是零额度，超额进度不溢出")
    func invalidData() {
        var usage = AgentUsage()
        let rows: [[String: Any]] = [
            ["id": "null", "utilization": NSNull()], ["id": "nan", "utilization": Double.nan],
            ["id": "negative", "utilization": -1], ["id": "bool", "utilization": true],
            ["id": "over", "utilization": 1.2], ["id": "zero", "utilization": 0]
        ]
        usage.ingest(["type": "rate_limit", "windows": rows], seq: 1)
        #expect(usage.windows.map(\.percent) == ["100%", "0%"])
        #expect(usage.windows.first?.utilization == 1.2)
    }

    @Test("上下文与套餐独立更新，压缩后等新值，旧回放不能恢复旧占用")
    func context() {
        var usage = AgentUsage()
        usage.ingest(["type": "context_usage", "used_tokens": 25000, "context_window": 100000], seq: 4)
        usage.ingest(["type": "rate_limit", "plan": "pro"], seq: 5)
        #expect(usage.context?.fraction == 0.25)
        usage.ingest(["type": "context_compacted"], seq: 6)
        usage.ingest(["type": "context_usage", "used_tokens": 90000, "context_window": 100000], seq: 3)
        #expect(usage.context == nil)
        usage.ingest(["type": "context_usage", "used_tokens": 12000, "context_window": NSNull()], seq: 7)
        #expect(usage.context?.used == 12000)
        #expect(usage.context?.fraction == nil)
    }
    @Test("Go 完整快照支持 ISO 重置时间、失败保留、切换清空与旧缓存")
    func goSnapshot() throws {
        var usage = AgentUsage()
        let row: [String: Any] = ["id": "go/rolling", "utilization": 0.42, "resets_at": "2026-10-10T00:00:00.000Z"]
        usage.ingest(["type": "rate_limit", "replace": true, "supported": true, "loading": false, "plan": "OpenCode Go", "windows": [row], "checked_at": 1791580000], seq: 10)
        #expect(usage.windows.first?.percent == "42%")
        #expect(usage.windows.first?.resetsAt != nil)
        #expect(usage.checkedAt != nil)
        usage.ingest(["type": "rate_limit", "replace": true, "supported": true, "windows": [row], "message": "HTTP 403"], seq: 11)
        #expect(usage.windows.first?.percent == "42%")
        #expect(usage.message == "HTTP 403")
        usage.ingest(["type": "rate_limit", "replace": true, "supported": false, "windows": []], seq: 12)
        usage.ingest(["type": "rate_limit", "replace": true, "windows": [row]], seq: 9)
        #expect(usage.windows.isEmpty)
        let encoded = try JSONEncoder().encode(usage)
        #expect(try JSONDecoder().decode(AgentUsage.self, from: encoded) == usage)
        let old = Data(#"{"windows":[],"sequences":{}}"#.utf8)
        #expect(try JSONDecoder().decode(AgentUsage.self, from: old).supported == nil)
    }

    @Test func localizedGoSnapshotPreservesWireLabels() throws {
        var usage = AgentUsage()
        let labels = ["滚动额度", "每周额度", "每月额度"]
        let rows: [[String: Any]] = zip(["go/rolling", "go/weekly", "go/monthly"], labels).map {
            ["id": $0, "label": $1, "utilization": 0.35]
        }
        usage.ingest(["type": "rate_limit", "replace": true, "windows": rows], seq: 1)
        let cached = try JSONDecoder().decode(AgentUsage.self, from: JSONEncoder().encode(usage))
        #expect(cached.windows.map(\.localizedLabel) == [
            L10n.tr("Rolling Limit"), L10n.tr("Weekly Limit"), L10n.tr("Monthly Limit")
        ])
        #expect(cached.windows.map(\.label) == labels)
        let custom = AgentUsage.Window(id: "go/weekly", label: "Custom", utilization: 0, resetsAt: nil)
        #expect(custom.localizedLabel == "Custom")
    }

    @Test("Kimi 快照按 5 小时、周、月共享、月 Code 排列")
    func kimiSnapshot() {
        var usage = AgentUsage()
        let rows: [[String: Any]] = [
            ["id": "kimi/monthly_code", "label": "每月 · Code 额度", "utilization": 0.1],
            ["id": "kimi/weekly", "label": "每周额度", "utilization": 0.4],
            ["id": "kimi/monthly_total", "label": "每月 · 共享额度", "utilization": 0.3],
            ["id": "kimi/five_hour", "label": "5 小时额度", "utilization": 0.2, "resets_at": "2026-10-10T00:00:00.000Z"]
        ]
        usage.ingest(["type": "rate_limit", "replace": true, "supported": true, "plan": "Kimi Code", "windows": rows], seq: 1)
        #expect(usage.plan == "Kimi Code")
        #expect(usage.windows.map(\.localizedLabel) == [
            L10n.tr("5-Hour Limit"), L10n.tr("Weekly Limit"), L10n.tr("Monthly · Shared"), L10n.tr("Monthly · Code")
        ])
        #expect(usage.windows.map(\.id) == ["kimi/five_hour", "kimi/weekly", "kimi/monthly_total", "kimi/monthly_code"])
        #expect(usage.windows.map(\.percent) == ["20%", "40%", "30%", "10%"])
        #expect(usage.windows.first?.resetsAt != nil)
    }

    @Test("Antigravity 额度排序、标签本地化与按模型筛选圆环")
    func antigravityModelScopedRingAndOrderAndLabels() {
        var usage = AgentUsage()
        usage.ingest([
            "type": "rate_limit",
            "replace": true,
            "supported": true,
            "windows": [
                ["id": "antigravity/3p-weekly", "label": "Claude/GPT · Weekly", "utilization": 1.0],
                ["id": "antigravity/gemini-weekly", "label": "Gemini · Weekly", "utilization": 0.37],
                ["id": "antigravity/3p-5h", "label": "Claude/GPT · 5-Hour", "utilization": 0.0],
                ["id": "antigravity/gemini-5h", "label": "Gemini · 5-Hour", "utilization": 0.22],
            ]
        ], seq: 1)
        #expect(usage.windows.map(\.id) == [
            "antigravity/gemini-5h",
            "antigravity/gemini-weekly",
            "antigravity/3p-5h",
            "antigravity/3p-weekly"
        ])

        let geminiWindows = usage.relevantWindows(forModel: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)")
        #expect(geminiWindows.map(\.id) == ["antigravity/gemini-5h", "antigravity/gemini-weekly"])
        #expect(abs((usage.ringFraction(forModel: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)") ?? 0) - 0.37) < 1e-6)
        #expect(abs((usage.ringFraction(forModel: nil, displayName: "Orchestrator (Neon)") ?? 0) - 0.37) < 1e-6)

        for thirdParty in ["claude-opus-5-5", "claude-sonnet-5-5", "gpt-oss-120b"] {
            let scoped = usage.relevantWindows(forModel: thirdParty)
            #expect(scoped.map(\.id) == ["antigravity/3p-5h", "antigravity/3p-weekly"])
            #expect(abs((usage.ringFraction(forModel: thirdParty) ?? 0) - 1.0) < 1e-6)
        }

        #expect(usage.relevantWindows(forModel: nil).count == 4)
        #expect(usage.relevantWindows(forModel: "custom-model").count == 4)
        #expect(abs((usage.ringFraction(forModel: nil) ?? 0) - 1.0) < 1e-6)

        var legacy = AgentUsage()
        legacy.ingest([
            "type": "rate_limit",
            "replace": true,
            "supported": true,
            "windows": [
                ["id": "agy/3p-weekly", "label": "3p-weekly", "utilization": 1.0],
                ["id": "agy/gemini-weekly", "label": "gemini-weekly", "utilization": 0.37],
                ["id": "agy/gemini-5h", "label": "gemini-5h", "utilization": 0.22],
            ]
        ], seq: 1)
        #expect(legacy.windows.map(\.id) == ["agy/gemini-5h", "agy/gemini-weekly", "agy/3p-weekly"])
        #expect(abs((legacy.ringFraction(forModel: "gemini-pro-orchestrator-neon") ?? 0) - 0.37) < 1e-6)
        #expect(legacy.windows.first?.localizedLabel == L10n.tr("Gemini · 5-Hour"))
        #expect(legacy.windows.last?.localizedLabel == L10n.tr("Claude/GPT · Weekly"))
        #expect(AgentUsage.fallbackLabel("antigravity/3p-5h") == L10n.tr("Claude/GPT · 5-Hour"))

        var only3p = AgentUsage()
        only3p.ingest([
            "type": "rate_limit",
            "windows": [["id": "antigravity/3p-weekly", "label": "Claude/GPT · Weekly", "utilization": 0.8]]
        ], seq: 1)
        #expect(only3p.relevantWindows(forModel: "gemini-pro-orchestrator-neon").count == 1)
    }

    @Test("Claude 专属周限按当前模型家族过滤")
    func claudeModelScopedRingFiltersModelSpecificBuckets() {
        var usage = AgentUsage()
        usage.ingest([
            "type": "rate_limit",
            "windows": [
                ["id": "five_hour", "label": "5-Hour Limit", "utilization": 0.2],
                ["id": "seven_day", "label": "Weekly · All Models", "utilization": 0.4],
                ["id": "seven_day_opus", "label": "Weekly · Opus", "utilization": 1.0],
                ["id": "seven_day_sonnet", "label": "Weekly · Sonnet", "utilization": 0.15],
            ]
        ], seq: 1)

        #expect(usage.relevantWindows(forModel: "claude-sonnet-5").map(\.id) == ["five_hour", "seven_day", "seven_day_sonnet"])
        #expect(abs((usage.ringFraction(forModel: "claude-sonnet-5") ?? 0) - 0.4) < 1e-6)
        #expect(usage.relevantWindows(forModel: "claude-opus-5-5[1m]").map(\.id) == ["five_hour", "seven_day", "seven_day_opus"])
        #expect(abs((usage.ringFraction(forModel: "claude-opus-5-5[1m]") ?? 0) - 1.0) < 1e-6)
        #expect(usage.relevantWindows(forModel: "claude-haiku-4-5").map(\.id) == ["five_hour", "seven_day"])
        #expect(abs((usage.ringFraction(forModel: "claude-haiku-4-5") ?? 0) - 0.4) < 1e-6)
        #expect(usage.relevantWindows(forModel: nil).count == 4)
    }

}
