import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=remotepage app/.build/debug/Context
/// ```
///
///
///
///
enum SettingsReactProbe {
    private static let name = "box"
    private static let socket = "/tmp/texo-probe-not-real.sock"

    @MainActor
    static func run() -> Bool {
        var ledger = Ledger()
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            ledger.check(passed, what, detail())
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        let hosting = NSHostingView(rootView: SettingsView(model: model, page: .remotes))
        hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 660)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 660),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.5)

        let empty = capture(hosting)
        dump(empty, "0-empty")
        check(model.remotes.isEmpty, "探针 root 上一台远端都没有", "\(model.remotes.count) 台")
        check(empty != nil, "这一页拍得下来", "")

        let down = SettingsBodyCounter.remotes
        push(model, .remoteChanged(remote(state: .down)))
        let withRow = capture(hosting)
        dump(withRow, "1-down")
        check(model.remotes.map(\.name) == [name], "清单里有了这一台", model.remotes.map(\.name).description)
        let rowPixels = changed(empty, withRow)
        check(
            rowPixels > visible,
            "那一行当场画出来了（\(rowPixels) 个像素和空清单时不同）",
            "和空清单时那张图一模一样"
        )
        check(
            SettingsBodyCounter.remotes > down,
            "推送之后「远端机器」那一节的 body 真的跑了一趟",
            "没跑（\(down) → \(SettingsBodyCounter.remotes)）"
        )

        push(model, .remoteChanged(remote(state: .up(build: "abc1234", home: "/home/box", machine: "m1"))))
        let up = capture(hosting)
        dump(up, "2-up")
        check(
            model.remotes.first?.state.isUp == true,
            "清单里那一台已经是连上的",
            "\(String(describing: model.remotes.first?.state))"
        )
        let statePixels = changed(withRow, up)
        check(
            statePixels > stateVisible,
            "「未连接」换成「连上了 · core abc1234」当场看得见（\(statePixels) 个像素变了）",
            "两次截图一模一样 —— 那一行没重画"
        )

        let beforeRemove = SettingsBodyCounter.remotes
        push(model, .remoteRemoved(name))
        let removed = capture(hosting)
        dump(removed, "3-removed")
        check(model.remotes.isEmpty, "清单里没有它了", "\(model.remotes.count) 台")
        let gonePixels = changed(withRow, removed)
        check(
            gonePixels > visible,
            "移除之后那一行当场消失（\(gonePixels) 个像素变了）",
            "还没消失 —— 屏幕上还是那台机器"
        )
        let backPixels = changed(empty, removed)
        check(
            backPixels == 0,
            "移除之后这一页回到一开始的样子（那一行、那条回落说明都没了）",
            "和一开始那张图还有 \(backPixels) 个像素不一样"
        )
        check(
            SettingsBodyCounter.remotes > beforeRemove,
            "移除的推送也叫醒了那一节",
            "没跑（\(beforeRemove) → \(SettingsBodyCounter.remotes)）"
        )

        check(
            SettingsBodyCounter.page > 3,
            "整页的 body 一直在跟着推（根上那个订阅是活的）",
            "只跑了 \(SettingsBodyCounter.page) 趟"
        )

        window.orderOut(nil)
        return ledger.ok
    }


    @MainActor
    private static func push(_ model: WorkspaceModel, _ event: BrokerEvent) {
        model.enqueueForProbe(event, from: nil)
        model.flushEventsForProbe()
        ProbeSupport.settle(0.5)
    }

    private static func remote(state: Remote.State) -> Remote {
        Remote(name: name, host: "box.invalid", state: state, socket: socket)
    }


    @MainActor
    private static func capture(_ view: NSView) -> Data? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    private static func dump(_ data: Data?, _ name: String) {
        guard let data else { return }
        try? data.write(to: URL(fileURLWithPath: "/tmp/texo-remotepage-\(name).png"))
    }

    private static let visible = 200
    private static let stateVisible = 500

    ///
    ///
    @MainActor
    private static func changed(_ a: Data?, _ b: Data?) -> Int {
        guard let a, let b else { return -1 }
        guard let x = NSBitmapImageRep(data: a), let y = NSBitmapImageRep(data: b) else { return -1 }
        guard x.pixelsWide == y.pixelsWide, x.pixelsHigh == y.pixelsHigh,
              let px = x.bitmapData, let py = y.bitmapData
        else { return -1 }
        let width = x.pixelsWide
        let bytes = x.bitsPerPixel / 8
        guard bytes > 0 else { return -1 }
        var differing = 0
        for row in 0 ..< x.pixelsHigh {
            let base = row * x.bytesPerRow
            for column in 0 ..< width {
                let i = base + column * bytes
                for byte in 0 ..< bytes where px[i + byte] != py[i + byte] {
                    differing += 1
                    break
                }
            }
        }
        return differing
    }

    private struct Ledger {
        var ok = true

        mutating func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String
        ) {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
    }
}
