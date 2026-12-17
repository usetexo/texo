import AppKit
import TexoCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

///
/// ```sh
/// TEXO_PROBE=drag app/.build/debug/Context
/// ```
///
///
///
enum DragProbe {
    @MainActor
    private static let size = NSSize(width: 250, height: RowView.rowHeight)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }


        //
        if let stage = Stage(model: twoFolders(), rowAt: 0) {
            let operation = stage.target.draggingEntered(
                stage.drag(.folder("aaa"), atHeightFraction: 0.5)
            )
            check(operation != [], "拖一串字过来，这一行当场表示收", "回了 \(operation)")
            stage.dismiss()
        } else {
            check(false, "拖一串字过来，这一行当场表示收", "连落点都没找到")
        }


        let swap = twoFolders()
        check(order(swap) == ["aaa", "bbb"], "两个分组初始顺序是甲、乙", "\(order(swap))")
        let swapped = drop(
            .folder("aaa"), onRowAt: 1, of: swap,
            atHeightFraction: 0.9, expect: { order(swap) == ["bbb", "aaa"] }
        )
        check(swapped, "拖到下边缘 → 换到那一行后面", "落成 \(order(swap))")

        let up = twoFolders()
        let raised = drop(
            .folder("bbb"), onRowAt: 0, of: up,
            atHeightFraction: 0.1, expect: { order(up) == ["bbb", "aaa"] }
        )
        check(raised, "拖到上边缘 → 换到那一行前面", "落成 \(order(up))")

        let nest = twoFolders()
        let nested = drop(
            .folder("aaa"), onRowAt: 1, of: nest,
            atHeightFraction: 0.5,
            expect: { order(nest) == ["bbb"] && order(nest, in: "bbb") == ["aaa"] }
        )
        check(nested, "拖到中间 → 还是移进那个分组里", "落成 \(order(nest)) / \(order(nest, in: "bbb"))")


        let hoverModel = twoFolders()
        guard let before = hover(.folder("aaa"), onRowAt: 1, of: hoverModel, atHeightFraction: 0.1),
              let into = hover(.folder("aaa"), onRowAt: 1, of: hoverModel, atHeightFraction: 0.5),
              let after = hover(.folder("aaa"), onRowAt: 1, of: hoverModel, atHeightFraction: 0.9)
        else {
            print("✗ 悬停时这一行画不出来")
            return false
        }

        check(
            before.near != before.far, "插到前面时只有一条边亮起来",
            "两条边 \(before.near) / \(before.far)"
        )
        check(
            after.near != after.far, "插到后面时只有一条边亮起来",
            "两条边 \(after.near) / \(after.far)"
        )
        check(
            before.near != after.near, "前后两档画在不同的边上，不是同一条线",
            "前 \(before) / 后 \(after)"
        )
        check(
            into.near && into.far, "落进分组时是整块高亮，不是一条线",
            "两条边 \(into.near) / \(into.far)"
        )


        //
        let strip = twoFolders()
        if let stage = StripStage(model: strip) {
            defer { stage.dismiss() }
            let rows = strip.rows.map(\.id)

            stage.indicator.show(.after, on: rows[0])
            stage.settle()
            if let shot = stage.shot() {
                check(
                    hasLine(shot, rows: stage.pixels(ofRow: 0, in: shot)),
                    "点亮第一行，它就有线"
                )
            } else {
                check(false, "这一列画得出来")
            }

            stage.indicator.show(.before, on: rows[1])
            stage.settle()
            if let shot = stage.shot() {
                check(
                    !hasLine(shot, rows: stage.pixels(ofRow: 0, in: shot)),
                    "点亮下一行，上一行的线自己就没了（不靠 exit 回调）"
                )
                check(
                    hasLine(shot, rows: stage.pixels(ofRow: 1, in: shot)),
                    "而新的那一行亮着"
                )
            } else {
                check(false, "换一行之后这一列画得出来")
            }

            stage.indicator.clear(row: rows[0])
            stage.settle()
            if let shot = stage.shot() {
                check(
                    hasLine(shot, rows: stage.pixels(ofRow: 1, in: shot)),
                    "上一行迟到的 exit 抹不掉新那一行的线"
                )
            } else {
                check(false, "迟到的 exit 之后这一列画得出来")
            }

            stage.indicator.clear()
            stage.settle()
            if let shot = stage.shot() {
                check(!hasLine(shot, rows: 0..<shot.height), "熄灭之后一条线都不剩")
            } else {
                check(false, "熄灭之后这一列画得出来")
            }
        } else {
            check(false, "两行的那一列摆得出来")
        }


        let stray = twoFolders()
        if let stage = StripStage(model: stray, heartbeat: 0.1) {
            defer { stage.dismiss() }
            stage.indicator.show(.after, on: stray.rows[0].id)
            check(stage.indicator.marker != nil, "刚点亮时线是在的")
            stage.settle(0.5)
            check(
                stage.indicator.marker == nil,
                "没有任何回调来收尾，线也会自己熄（鼠标键没按着就不可能还在拖）"
            )
            if let shot = stage.shot() {
                check(!hasLine(shot, rows: 0..<shot.height), "而且画面上真的没有线了")
            } else {
                check(false, "自己熄掉之后这一列画得出来")
            }
        } else {
            check(false, "两行的那一列摆得出来（看门狗那一遍）")
        }

        return ok
    }

    ///
    ///
    @MainActor
    private static func accentAsDrawn() -> NSColor {
        if let cached = drawnAccent { return cached }
        let side: CGFloat = 8
        let hosting = NSHostingView(rootView: Rectangle().fill(AppTheme.accent))
        hosting.frame = NSRect(x: 0, y: 0, width: side, height: side)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let bitmap = Bitmap(view: hosting) else { return NSColor(AppTheme.accent) }
        let color = bitmap.pixel(x: bitmap.width / 2, y: bitmap.height / 2)
        drawnAccent = color
        return color
    }

    @MainActor
    private static var drawnAccent: NSColor?

    ///
    ///
    @MainActor
    private static func hasLine(_ bitmap: Bitmap, rows: Range<Int>) -> Bool {
        let accent = accentAsDrawn()
        let sampled = bitmap.width / 2
        let needed = Int(Double(sampled) * 0.6)
        for y in rows where y >= 0 && y < bitmap.height {
            var run = 0
            for x in stride(from: 0, to: bitmap.width, by: 2) {
                let pixel = bitmap.pixel(x: x, y: y)
                let delta = abs(pixel.redComponent - accent.redComponent)
                    + abs(pixel.greenComponent - accent.greenComponent)
                    + abs(pixel.blueComponent - accent.blueComponent)
                if delta < 0.12 {
                    run += 1
                    if run >= needed { return true }
                } else {
                    run = 0
                }
            }
        }
        return false
    }


    @MainActor
    private static func twoFolders() -> WorkspaceModel {
        let model = WorkspaceModel()
        //
        //
        var layout = SidebarLayout()
        layout.addFolder(name: "甲", id: "aaa")
        layout.addFolder(name: "乙", id: "bbb")
        model.layout = layout
        return model
    }

    @MainActor
    private static func order(_ model: WorkspaceModel, in parent: String? = nil) -> [String] {
        model.layout.children(of: parent).map(\.id)
    }


    @MainActor
    private static func drop(
        _ payload: DragPayload,
        onRowAt index: Int,
        of model: WorkspaceModel,
        atHeightFraction fraction: CGFloat,
        expect: () -> Bool
    ) -> Bool {
        guard let stage = Stage(model: model, rowAt: index) else { return false }
        defer { stage.dismiss() }

        let info = stage.drag(payload, atHeightFraction: fraction)
        _ = stage.target.draggingEntered(info)
        _ = stage.target.draggingUpdated(info)
        _ = stage.target.prepareForDragOperation(info)
        guard stage.target.performDragOperation(info) else {
            print("  （performDragOperation 返回 false —— 落点根本没收下这次拖拽）")
            return false
        }

        return ProbeSupport.waitFor(timeout: 2) { expect() }
    }

    ///
    @MainActor
    private static func hover(
        _ payload: DragPayload,
        onRowAt index: Int,
        of model: WorkspaceModel,
        atHeightFraction fraction: CGFloat
    ) -> (near: Bool, far: Bool)? {
        guard let stage = Stage(model: model, rowAt: index) else { return nil }
        defer { stage.dismiss() }

        guard let idle = Bitmap(view: stage.hosting) else { return nil }
        let info = stage.drag(payload, atHeightFraction: fraction)
        _ = stage.target.draggingEntered(info)
        _ = stage.target.draggingUpdated(info)
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        stage.hosting.layoutSubtreeIfNeeded()
        guard let hovered = Bitmap(view: stage.hosting) else { return nil }
        stage.target.draggingExited(info)

        let band = max(Int(3 * idle.scale), 2)
        return (
            near: differs(idle, hovered, rows: 0..<band),
            far: differs(idle, hovered, rows: (hovered.height - band)..<hovered.height)
        )
    }

    @MainActor
    private static func differs(_ before: Bitmap, _ after: Bitmap, rows: Range<Int>) -> Bool {
        guard before.width == after.width, before.height == after.height else { return true }
        for y in rows where y >= 0 && y < after.height {
            for x in stride(from: 0, to: after.width, by: 4) {
                let (old, new) = (before.pixel(x: x, y: y), after.pixel(x: x, y: y))
                let delta = abs(old.redComponent - new.redComponent)
                    + abs(old.greenComponent - new.greenComponent)
                    + abs(old.blueComponent - new.blueComponent)
                if delta > 0.05 { return true }
            }
        }
        return false
    }


    @MainActor
    private struct Stage {
        let window: NSWindow
        let hosting: NSHostingView<RowView>
        let target: NSView
        let indicator: DropIndicator

        init?(model: WorkspaceModel, rowAt index: Int, heartbeat: TimeInterval = 60) {
            let rows = model.rows
            guard rows.indices.contains(index) else {
                print("  （第 \(index) 行不存在，只有 \(rows.count) 行）")
                return nil
            }

            let indicator = DropIndicator(heartbeat: heartbeat)
            self.indicator = indicator
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            hosting = NSHostingView(
                rootView: RowView(snap: model.rowSnapshot(rows[index], in: model.activeWindow), model: model, indicator: indicator)
            )
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))

            guard let found = Self.dropTarget(in: hosting) else {
                print("  （这一行没注册任何拖放类型 —— onDrop 根本没挂上）")
                return nil
            }
            target = found
        }

        func drag(_ payload: DragPayload, atHeightFraction fraction: CGFloat) -> FakeDrag {
            let pasteboard = NSPasteboard(name: .drag)
            pasteboard.clearContents()
            pasteboard.setString(payload.text, forType: .string)
            let inRow = NSPoint(x: size.width / 2, y: size.height * fraction)
            return FakeDrag(
                pasteboard: pasteboard, location: hosting.convert(inRow, to: nil), window: window
            )
        }

        func dismiss() { window.orderOut(nil) }

        private static func dropTarget(in view: NSView) -> NSView? {
            if !view.registeredDraggedTypes.isEmpty { return view }
            for subview in view.subviews {
                if let found = dropTarget(in: subview) { return found }
            }
            return nil
        }
    }

    @MainActor
    private final class StripStage {
        let window: NSWindow
        let hosting: NSHostingView<RowStrip>
        let indicator: DropIndicator

        init?(model: WorkspaceModel, heartbeat: TimeInterval = 60) {
            let rows = model.rows.count
            guard rows >= 2 else {
                print("  （只有 \(rows) 行，摆不出两行）")
                return nil
            }
            let indicator = DropIndicator(heartbeat: heartbeat)
            self.indicator = indicator
            let height = CGFloat(rows) * RowView.rowHeight
                + CGFloat(rows - 1) * RowStripMetrics.spacing
            let size = NSSize(width: 250, height: height)
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            hosting = NSHostingView(rootView: RowStrip(model: model, indicator: indicator))
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        }

        func shot() -> Bitmap? {
            hosting.layoutSubtreeIfNeeded()
            return Bitmap(view: hosting)
        }

        func pixels(ofRow row: Int, in bitmap: Bitmap) -> Range<Int> {
            let top = CGFloat(row) * (RowView.rowHeight + RowStripMetrics.spacing)
            return Int(top * bitmap.scale)..<Int((top + RowView.rowHeight) * bitmap.scale)
        }

        ///
        func settle(_ seconds: TimeInterval = 0.25) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.02)))
            }
        }

        func dismiss() { window.orderOut(nil) }
    }
}

///
private struct RowStrip: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var indicator: DropIndicator

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RowStripMetrics.spacing) {
            ForEach(model.rows) { row in
                RowView(snap: model.rowSnapshot(row, in: model.activeWindow), model: model, indicator: indicator)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AppTheme.sidebar)
    }
}

private enum RowStripMetrics {
    static let spacing: CGFloat = 1
}

@MainActor
private final class FakeDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingLocation: NSPoint
    var draggingDestinationWindow: NSWindow?

    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow) {
        draggingPasteboard = pasteboard
        draggingLocation = location
        draggingDestinationWindow = window
    }

    var draggingSourceOperationMask: NSDragOperation = [.move, .copy]
    var draggingSequenceNumber = 1
    var draggingSource: Any?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }

    func resetSpringLoading() {}
    func slideDraggedImage(to _: NSPoint) {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions,
        for _: NSView?,
        classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using _: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
