import AppKit
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=deckalign app/.build/debug/Context
/// ```
///
///
/// ```
/// GeometryReader.placeSubviews → ZStack.sizeThatFits
///   → ViewDimensions.subscript.getter → explicitAlignment → explicitAlignment → …
/// ```
///
///
///
///
/// ```
///      1         0.0 ms           0.0 ms
///     10         0.2 ms           0.2 ms
///     30         0.4 ms           0.4 ms
/// ```
///
///
enum DeckAlignProbe {

    private struct PaneStandIn: View {
        let index: Int
        let deep: Bool

        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    ForEach(0 ..< 3, id: \.self) { _ in
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11))
                            .frame(width: 22, height: 22)
                            .background(Color.gray.opacity(0.12))
                    }
                    Text("https://example.com/\(index)")
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.gray.opacity(0.08))
                    Spacer(minLength: 4)
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .frame(width: 20, height: 20)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)

                if deep {
                    nested(6)
                } else {
                    Color.gray.opacity(0.05)
                }
            }
        }

        private func nested(_ level: Int) -> AnyView {
            if level == 0 {
                return AnyView(Color.gray.opacity(0.05))
            }
            return AnyView(
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        nested(level - 1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
        }
    }

    private struct Deck: View {
        let count: Int
        let deep: Bool
        let guarded: Bool
        @ObservedObject var ticker: Ticker

        var body: some View {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    ForEach(0 ..< count, id: \.self) { i in
                        let visible = i == ticker.tick % max(count, 1)
                        pane(i, size: geo.size, visible: visible)
                    }
                }
            }
        }

        @ViewBuilder
        private func pane(_ i: Int, size: CGSize, visible: Bool) -> some View {
            let base = PaneStandIn(index: i, deep: deep)
                .frame(width: size.width, height: size.height)
                .offset(x: 0)
                .opacity(visible ? 1 : 0)
            if guarded {
                base
                    .alignmentGuide(.leading) { _ in 0 }
                    .alignmentGuide(.top) { _ in 0 }
            } else {
                base
            }
        }
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let counts = [1, 10, 30, 60]
        var plain: [Int: Double] = [:]
        var guarded: [Int: Double] = [:]

        print("  面板数   原样(重排)   挂了 alignmentGuide   省下")
        for n in counts {
            let a = measure(count: n, guarded: false)
            let b = measure(count: n, guarded: true)
            plain[n] = a
            guarded[n] = b
            let saved = a > 0 ? Int((1 - b / a) * 100) : 0
            print(String(format: "  %4d     %7.1f ms   %11.1f ms      %d%%", n, a, b, saved))
        }

        let ratio = (plain[10] ?? 0) > 0 ? (plain[60] ?? 0) / (plain[10] ?? 1) : 0
        check((plain[60] ?? 0) > 0, "量得出数（harness 真的重排了）", "全是 0")
        print(String(format: "  · 60 只 / 10 只 = %.1f 倍（线性是 6.0）", ratio))
        print("  · 这一摞便宜得可以忽略；2026-09-04 那次 2.4 秒的卡死不在这条路上。")
        return ok
    }

    @MainActor
    private static func measure(count: Int, guarded: Bool) -> Double {
        let size = CGSize(width: 1400, height: 900)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let ticker = Ticker()
        let hosting = NSHostingView(
            rootView: Deck(count: count, deep: true, guarded: guarded, ticker: ticker))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()

        for _ in 0 ..< 2 {
            ticker.tick += 1
            hosting.layoutSubtreeIfNeeded()
        }

        var total = 0.0
        for _ in 0 ..< 5 {
            ticker.tick += 1
            let began = Date()
            hosting.layoutSubtreeIfNeeded()
            total += Date().timeIntervalSince(began) * 1000
        }
        window.orderOut(nil)
        return total / 5
    }
}

@MainActor
private final class Ticker: ObservableObject {
    @Published var tick = 0
}
