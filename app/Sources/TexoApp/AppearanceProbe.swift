import AppKit
import Foundation
import GhosttyKit
import GhosttyTerminal

///
/// ```sh
/// TEXO_PROBE=appearance app/.build/debug/Context
/// ```
///
///
enum AppearanceProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        check(resolvedByGhostty("background = 181A1E\nbackground = 212121\n") == "#212121",
              "同一个键写两遍，libghostty 取的是最后那遍")

        let state = TerminalViewState(
            theme: TerminalPane.theme,
            terminalConfiguration: TerminalPane.appearance
        )
        state.adopt(colorScheme: .dark)
        let effective = lastWins(state.renderedConfig)

        for (key, want, what) in [
            ("background", TerminalPalette.hex(TerminalPalette.dark.background), "终端底色是我们配的那个（= 内容区底色），没被主题盖掉"),
            ("foreground", TerminalPalette.hex(TerminalPalette.dark.foreground), "终端前景和对话正文同一档"),
            ("cursor-color", TerminalPalette.hex(TerminalPalette.dark.cursor), "光标是主色"),
            ("selection-background", TerminalPalette.hex(TerminalPalette.dark.selection), "选区底色真的生效了（这条以前一直被盖掉）"),
            ("selection-foreground", "F2F2F2", "选区前景真的生效了"),
            ("font-size", "12.5", "字号是 12.5，盖得住基础模板里的 14"),
            ("adjust-cell-height", TerminalFont.cellHeightAdjust, "行高 15 点（加 5%）"),
            ("font-thicken", "true", "轻度加粗开着"),
            ("font-thicken-strength", String(TerminalFont.thickenStrength), "加粗强度是 64，不是最强"),
        ] {
            check(effective[key]?.caseInsensitiveCompare(want) == .orderedSame, what,
                  "实际是 \(effective[key] ?? "没有这一行")")
        }

        let families = state.renderedConfig.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == "font-family" ? parts[1] : nil
        }
        check(families == [TerminalFont.family, TerminalFont.fallbackFamily],
              "终端字族是系统等宽（\(TerminalFont.family)），Menlo 垫底", families.joined(separator: ", "))
        let pane = AgentPaneStyle.current
        let paneCode = pane.typeface.codeBlockFont(size: pane.bodySize)
        check(paneCode.familyName == TerminalFont.family && abs(paneCode.pointSize - TerminalFont.size) < 0.01
                && abs(pane.monoSize - TerminalFont.size) < 0.01,
              "终端和对话面板的代码、命令同一只字、同一个字号",
              "面板 \(paneCode.familyName ?? "?") \(paneCode.pointSize) / monoSize \(pane.monoSize)，终端 \(TerminalFont.family) \(TerminalFont.size)")

        let manager = NSFontManager.shared
        check(manager.weight(of: paneCode) > manager.weight(of: TerminalFont.nsFont())
                && manager.weight(of: AgentTypeface.system.monoBlock(size: TerminalFont.size)) == manager.weight(of: paneCode),
              "面板代码块和命令用稍重的字重（和终端轻度加粗一样粗）",
              "代码块 \(paneCode.fontName)，命令 \(AgentTypeface.system.monoBlock(size: TerminalFont.size).fontName)")

        let wanted = TerminalPalette.dark.ansi.map { "#" + TerminalPalette.hex($0) }
        let actual = (0..<16).map { effective["palette \($0)"] ?? "没有" }
        check(actual.map { $0.uppercased() } == wanted, "深色 16 色全是 TerminalPalette 的",
              zip(actual, wanted).enumerated().filter { $0.element.0.uppercased() != $0.element.1 }
                  .map { "\($0.offset): \($0.element.0) ≠ \($0.element.1)" }.joined(separator: ", "))
        check(effective["palette 1"]?.uppercased() == "#" + TerminalPalette.hex(AppTheme.statusRGB(.blocked).dark),
              "ANSI red 就是状态色「失败」",
              effective["palette 1"] ?? "没有")

        let light = TerminalViewState(
            theme: TerminalPane.theme,
            terminalConfiguration: TerminalPane.appearance
        )
        light.adopt(colorScheme: .light)
        let lightEffective = lastWins(light.renderedConfig)
        check(lightEffective["background"]?.caseInsensitiveCompare(TerminalPalette.hex(TerminalPalette.light.background)) == .orderedSame,
              "系统是浅色时终端跟着用浅色底",
              lightEffective["background"] ?? "没有")
        let lightWanted = TerminalPalette.light.ansi.map { "#" + TerminalPalette.hex($0) }
        check((0..<16).map { (lightEffective["palette \($0)"] ?? "没有").uppercased() } == lightWanted,
              "浅色 16 色全是 TerminalPalette 的",
              (0..<16).map { lightEffective["palette \($0)"] ?? "没有" }.joined(separator: " "))

        return ok
    }

    private static func lastWins(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2 else { continue }
            if parts[0] == "palette" {
                let entry = parts[1].split(separator: "=", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard entry.count == 2 else { continue }
                result["palette \(entry[0])"] = entry[1]
            } else {
                result[parts[0]] = parts[1]
            }
        }
        return result
    }

    private static func resolvedByGhostty(_ text: String) -> String {
        ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-appearance-\(UUID().uuidString).conf")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let cfg = ghostty_config_new() else { return "建不出配置" }
        defer { ghostty_config_free(cfg) }
        ghostty_config_load_file(cfg, url.path)
        ghostty_config_finalize(cfg)
        var color = ghostty_config_color_s()
        let key = "background"
        let got = withUnsafeMutablePointer(to: &color) { p in
            key.withCString {
                ghostty_config_get(cfg, UnsafeMutableRawPointer(p), $0, UInt(key.utf8.count))
            }
        }
        guard got else { return "读不到" }
        return String(format: "#%02X%02X%02X", color.r, color.g, color.b)
    }
}
