import AppKit
import TexoCore
import SwiftUI

/// Render the real popover body and exercise the event path without opening a live session.
enum AgentUsageProbe {
    @MainActor
    static func run() -> Bool {
        let model = AgentStreamModel(probeSessionID: "usage")
        let now = Date().timeIntervalSince1970
        model.ingestForProbe("""
        {"type":"rate_limit","seq":10,"plan":"max","windows":[
          {"id":"five_hour","label":"5 小时额度","utilization":0.3,"resets_at":\(now + 17940)},
          {"id":"seven_day","label":"每周 · 所有模型","utilization":0.85,"resets_at":\(now + 400000)},
          {"id":"seven_day_overage_included","label":"每周 · 专属额度","utilization":0.39,"resets_at":\(now + 400000)}]}
        """.replacingOccurrences(of: "\n", with: ""))
        model.ingestForProbe(#"{"type":"context_usage","seq":11,"used_tokens":42600,"context_window":1000000}"#)
        model.ingestForProbe(#"{"type":"rate_limit","seq":3,"five_hour":{"utilization":0.1}}"#)
        guard model.usage.windows.first?.percent == "30%", model.usage.windows.count == 3,
              model.usage.context?.used == 42600 else { print("✗ 额度事件合并"); return false }
        guard nativePopoverChecks(model.usage) else { return false }
        let variant = ProcessInfo.processInfo.environment["TEXO_USAGE_SHOT"] ?? "normal"
        var usage = model.usage
        if variant == "empty" { usage = AgentUsage() }
        if variant == "nocap" { usage.ingest(["type": "context_usage", "used_tokens": 83026], seq: 20) }
        if variant == "expired" {
            usage.ingest(["type": "rate_limit", "windows": [["id": "five_hour", "label": "5 小时额度", "utilization": 1, "resets_at": now - 60]]], seq: 20)
        }
        let view = AgentUsagePopover(usage: usage, style: .current)
            .background(AgentPaneStyle.current.canvas)
            .preferredColorScheme(.dark)
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return false }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-usage-\(variant).png"
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); return false }
        window.orderOut(nil)
        print("✓ 额度事件合并；弹窗 \(Int(size.width))×\(Int(size.height))：\(path)")
        return true
    }

    @MainActor
    private static func nativePopoverChecks(_ usage: AgentUsage) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail)")
            ok = passed && ok
        }
        typealias Popover = NativeUsagePopoverController
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 22)) ?? Date()
        let later = calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 23, minute: 40)) ?? now
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 0, minute: 30)) ?? now
        let tuesday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 11)) ?? now
        let far = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 9)) ?? now
        let labels = [later, tomorrow, tuesday, far].map { Popover.resetLabel($0, now: now) }
        check(labels == ["今天 23:40 重置", "明天 00:30 重置", "周二 11:00 重置", "12月20日 09:00 重置"],
              "重置时间写成「今天 / 明天 / 周几 / 几月几日 + 几点」", labels.joined(separator: "，"))
        check(Popover.resetLabel(nil, now: now) == "重置时间未知" && Popover.resetLabel(now.addingTimeInterval(-60), now: now) == "已重置，待刷新",
              "没有重置时间、已经过了重置时间各有一句")
        let tokens = [83026, 42600, 1_000_000, 1_500_000, 512, 128_400].map { Popover.tokens(Double($0)) }
        check(tokens == ["83k", "42.6k", "1M", "1.5M", "512", "128k"], "上下文 token 数写短、不带「.0」",
              tokens.joined(separator: "，"))
        var opened = 0
        let content = Popover.makeContent(usage: usage, style: .current, now: Date(), onOpenAll: { opened += 1 })
        let texts = content.descendants(NSTextField.self).map(\.stringValue)
        check(texts.contains("使用限额 · Max") && texts.contains("5 小时额度") && texts.contains("上下文 42.6k / 1M · 4%"),
              "卡片写着「使用限额 · 套餐」、各窗口和一行上下文小字", texts.joined(separator: " | "))
        let buttons = content.descendants(NativeCustomButton.self)
        buttons.first { $0.accessibilityIdentifier() == "usage-open-all" }?.performClick(nil)
        check(opened == 1, "「查看全部」按下去打开「机器与额度」", "回调 \(opened) 次")
        check(buttons.count == 1 && !texts.contains { $0.hasPrefix("更新于") },
              "卡片里只有「查看全部」一颗按钮，不再有「更新于」「刷新」", "按钮 \(buttons.count) 颗")
        check(Popover.contextLine(.none) == nil, "没有上下文数据就不写那行小字")
        let at = Date()
        var fresh = AgentUsage()
        fresh.ingest(["type": "rate_limit", "replace": true, "supported": true, "checked_at": at.timeIntervalSince1970 - 10,
                      "windows": [["id": "five_hour", "utilization": 0.2]]], seq: 1)
        var stale = fresh
        stale.ingest(["type": "rate_limit", "replace": true, "supported": true, "checked_at": at.timeIntervalSince1970 - 90,
                      "windows": [["id": "five_hour", "utilization": 0.2]]], seq: 2)
        var loading = AgentUsage()
        loading.ingest(["type": "rate_limit", "replace": true, "supported": true, "loading": true], seq: 1)
        var unsupported = AgentUsage()
        unsupported.ingest(["type": "rate_limit", "replace": true, "supported": false], seq: 1)
        let decisions = [fresh, stale, loading, unsupported].map { Popover.shouldRefresh($0, now: at) }
        check(decisions == [false, true, false, false], "打开卡片时只在数据旧了才自己刷新", "\(decisions)")
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = NSRect(x: 1000, y: 100, width: 26, height: 26)
        let above = AnchoredCard.frame(for: NSSize(width: 340, height: 120), anchor: anchor, gap: 8, screen: screen)
        check(above.maxX == anchor.maxX && above.minY == anchor.maxY + 8, "卡片右沿对齐按钮、浮在它上方 8 点", "\(above)")
        let high = NSRect(x: 1000, y: 820, width: 26, height: 26)
        let below = AnchoredCard.frame(for: NSSize(width: 340, height: 120), anchor: high, gap: 8, screen: screen)
        check(below.maxY == high.minY - 8, "按钮上面放不下时卡片翻到下面", "\(below)")
        let edge = AnchoredCard.frame(for: NSSize(width: 340, height: 120), anchor: NSRect(x: 20, y: 100, width: 26, height: 26),
                                      gap: 8, screen: screen)
        check(edge.minX == 8, "左边放不下时卡片贴着屏幕留 8 点", "\(edge)")
        check(Popover.ring(fraction: 0.44).size == NSSize(width: 16, height: 16), "输入框那颗圆环是 16 点的图")
        return ok
    }
}
