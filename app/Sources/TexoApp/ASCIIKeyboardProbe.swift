import AppKit
import Carbon
import Foundation

///
/// ```sh
/// TEXO_PROBE=ascii app/.build/debug/Context
/// ```
///
///
///
enum ASCIIKeyboardProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }


        guard let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue()
        else {
            check(false, "拿得到系统记着的那个 ASCII 输入源", "TIS 返回 nil")
            return false
        }
        check(
            ASCIIKeyboard.isASCIICapable(ascii),
            "要切过去的那个输入源真能敲 ASCII",
            "挑中的是 \(id(of: ascii))"
        )

        let cjk = keyboardSources().filter { languages(of: $0).contains { isCJK($0) } }
        if cjk.isEmpty {
            print("· 这台机器没装中日韩输入法，跳过「不会被当成英文」那条")
        } else {
            let misread = cjk.filter { ASCIIKeyboard.isASCIICapable($0) }
            check(
                misread.isEmpty,
                "中日韩输入法不会被当成「已经是英文」（查了 \(cjk.count) 个）",
                "被当成英文的有 \(misread.map { id(of: $0) })"
            )
        }


        let before = currentID()
        let requestsBefore = ASCIIKeyboard.requests
        ASCIIKeyboard.engage()
        check(
            ASCIIKeyboard.requests == requestsBefore + 1,
            "engage() 数得上这一次要求（挡下来的也算）",
            "计数从 \(requestsBefore) 变成了 \(ASCIIKeyboard.requests)"
        )
        check(
            !NSApp.isActive,
            "自检的 app 确实不在前台 —— 下面那条才有意义",
            "它居然是前台"
        )
        ProbeSupport.settle(0.3)
        check(
            currentID() == before,
            "app 不在前台时不碰输入源",
            "输入源从 \(before) 被换成了 \(currentID())"
        )

        return ok
    }


    @MainActor
    private static func currentID() -> String {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return "?"
        }
        return id(of: current)
    }

    private static func id(of source: TISInputSource) -> String {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return "?"
        }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private static func languages(of source: TISInputSource) -> [String] {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else {
            return []
        }
        return (Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String]) ?? []
    }

    private static func isCJK(_ language: String) -> Bool {
        let tag = language.lowercased()
        return tag.hasPrefix("zh") || tag.hasPrefix("ja") || tag.hasPrefix("ko")
    }

    private static func keyboardSources() -> [TISInputSource] {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue()
            as? [TISInputSource]
        else { return [] }
        return list.filter { source in
            guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else {
                return false
            }
            let type = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
            return type.contains("Keyboard")
        }
    }
}
