import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=note app/.build/debug/TexoApp
/// ```
///
///
enum NoteProbe {
    private static let width: CGFloat = 250
    private static let inset: CGFloat = 7
    private static let note = "Wait for CI to pass before tagging the release"

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        guard let session = ProbeSupport.fakeSession(
            id: "note-1", socket: "/tmp/note.sock", pid: 1, title: "texo release"
        ) else {
            print("✗ 造不出一条会话")
            return false
        }


        model.setNote(note, for: session.id)
        check(model.noteText(of: session.id) == note, "写得进去", model.noteText(of: session.id))
        let stamped = model.note(of: session.id)?.at
        check(
            stamped.map { abs($0 - Date().timeIntervalSince1970) < 5 } ?? false,
            "时间戳是存的时候盖的", stamped.map { "\($0)" } ?? "根本没盖"
        )

        model.setNote(note, for: session.id)
        check(model.note(of: session.id)?.at == stamped, "一个字没改就不动时间")


        func height(noting: Bool = false) -> CGFloat {
            model.notingSession = noting ? session.id : nil
            let host = hosting(session: session, model: model)
            defer { host.window?.close() }
            return host.fittingSize.height
        }

        let withNote = height()
        check(
            abs(withNote - (RowView.rowHeight + RowView.noteLineHeight)) < 0.5,
            "贴了备注的行 = 31 + 15，不是把两行挤进 31 里",
            "实测 \(withNote) 点"
        )

        model.notingSession = nil
        let host = hosting(session: session, model: model)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        if let shot = Bitmap(view: host) {
            let scale = shot.scale
            let background = shot.pixel(x: 2, y: 2)
            let top = Int((RowView.rowHeight + 2) * scale)
            let bottom = min(shot.height - 1, Int((RowView.rowHeight + RowView.noteLineHeight - 1) * scale))
            func leftmostInk(_ band: ClosedRange<Int>, from x0: Int) -> Int? {
                var best: Int?
                for y in band where y >= 0 && y < shot.height {
                    for x in max(0, x0)..<shot.width
                        where shot.differs(x: x, y: y, from: background) {
                        if best == nil || x < best! { best = x }
                        break
                    }
                }
                return best
            }

            let noteLeft = leftmostInk(top...max(top, bottom), from: 0)
            check(noteLeft != nil, "备注那一行上真有字，不是留了块空白")

            let iconRight = Int((inset + 16 + 1) * scale)
            let titleLeft = leftmostInk(Int(8 * scale)...Int(24 * scale), from: iconRight)
            if let noteLeft, let titleLeft {
                check(
                    abs(noteLeft - titleLeft) <= Int(2 * scale),
                    "备注和标题左对齐，没有多缩一格",
                    "备注 \(Int(CGFloat(noteLeft) / scale)) 点、标题 \(Int(CGFloat(titleLeft) / scale)) 点"
                )
            } else {
                check(false, "量得到标题和备注各自的左边缘", "标题 \(String(describing: titleLeft))")
            }

            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-note.png"
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                    print("· 那一行画在 \(path)")
                }
            }
        } else {
            check(false, "行画得出来")
        }
        host.window?.close()


        check(
            DropSlot.at(y: 20, height: withNote, canContain: false) == .before,
            "46 点高的行上，y=20 还在上半段（插到前面）",
            "\(DropSlot.at(y: 20, height: withNote, canContain: false))"
        )
        check(
            DropSlot.at(y: 20, height: RowView.rowHeight, canContain: false) == .after,
            "而按 31 算同一个点是 after —— 这就是不跟着改会错的那一下"
        )


        model.setNote("   ", for: session.id)
        check(model.note(of: session.id) == nil, "只剩空白就是删除，不留一条空记录")
        let bare = height()
        check(
            abs(bare - RowView.rowHeight) < 0.5,
            "删掉之后行高回到 31，不留一条空行", "实测 \(bare) 点"
        )

        let editing = height(noting: true)
        check(
            abs(editing - (RowView.rowHeight + RowView.noteLineHeight)) < 0.5,
            "还没写过就进编辑态，那一行也腾得出来", "实测 \(editing) 点"
        )
        model.notingSession = nil


        model.setNote(note, for: session.id)
        model.updateLayout { $0.forget(session: session.id) }
        check(
            model.note(of: session.id) == nil,
            "会话没了，它那条备注一起清掉，不在文件里攒垃圾"
        )

        return ok
    }

    @MainActor
    private static func hosting(session: Session, model: WorkspaceModel) -> NSHostingView<some View> {
        let row = SessionRow(
            bits: model.rowSnapshot(
                Tree.Row(node: .session(session), depth: 0), in: model.activeWindow
            ).session ?? .empty,
            session: session, machineLabel: nil, model: model, favicons: model.favicons,
            changeCount: 0, pendingCount: 0, expanded: false, showsClose: false,
            toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
        )
        .padding(.horizontal, inset)
        .frame(width: width)
        .background(AppTheme.sidebar)
        let host = NSHostingView(rootView: row)
        host.frame = NSRect(x: 0, y: 0, width: width, height: RowView.rowHeight + RowView.noteLineHeight)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(
                x: -10_000, y: -10_000,
                width: width, height: RowView.rowHeight + RowView.noteLineHeight
            ),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        return host
    }
}
