import AppKit
import Combine
import SwiftUI
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct ConfirmSheetTests {
    private final class DerivedState: ObservableObject {
        @Published var pending: String?
        var confirmed: [String] = []

        func confirm() {
            guard let item = pending else { return }
            pending = nil
            confirmed.append(item)
        }
    }

    private struct DerivedHostView: View {
        @ObservedObject var state: DerivedState

        private var shown: Binding<Bool> {
            Binding(
                get: { state.pending != nil },
                set: { if !$0 { state.pending = nil } }
            )
        }

        var body: some View {
            Color.clear
                .frame(width: 320, height: 200)
                .confirmSheet(
                    isPresented: shown,
                    title: "归档「\(state.pending ?? "")」？",
                    message: "确认后应先执行回调再关闭。",
                    action: "归档"
                ) {
                    state.confirm()
                }
        }
    }

    private final class PlainBoolState: ObservableObject {
        @Published var showing = false
        var confirmed = 0
    }

    private struct PlainBoolHostView: View {
        @ObservedObject var state: PlainBoolState

        var body: some View {
            Color.clear
                .frame(width: 320, height: 200)
                .confirmSheet(
                    isPresented: $state.showing,
                    title: "删除这条归档？",
                    message: "只测试纯布尔绑定。",
                    action: "删除"
                ) {
                    state.confirmed += 1
                }
        }
    }

    private func makeWindow<V: View>(rootView: V) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 420, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: rootView)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    @Test func derivedBindingRunsPerformBeforeClearingPendingState() throws {
        let state = DerivedState()
        let window = makeWindow(rootView: DerivedHostView(state: state))
        defer { window.orderOut(nil) }

        state.pending = "weekye"
        #expect(waitUntil { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        #expect(waitUntil { ConfirmSheetProbe.pressButton("confirm-sheet-action", in: sheet) })
        #expect(waitUntil { window.attachedSheet == nil })
        #expect(state.confirmed == ["weekye"])
        #expect(state.pending == nil)
    }

    @Test func derivedBindingCancelClearsPendingWithoutPerforming() throws {
        let state = DerivedState()
        let window = makeWindow(rootView: DerivedHostView(state: state))
        defer { window.orderOut(nil) }

        state.pending = "weekye"
        #expect(waitUntil { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        #expect(waitUntil { ConfirmSheetProbe.pressButton("confirm-sheet-cancel", in: sheet) })
        #expect(waitUntil { window.attachedSheet == nil })
        #expect(state.confirmed.isEmpty)
        #expect(state.pending == nil)
    }

    @Test func plainBoolBindingStillDismissesAfterPerform() throws {
        let state = PlainBoolState()
        let window = makeWindow(rootView: PlainBoolHostView(state: state))
        defer { window.orderOut(nil) }

        state.showing = true
        #expect(waitUntil { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        #expect(waitUntil { ConfirmSheetProbe.pressButton("confirm-sheet-action", in: sheet) })
        #expect(waitUntil { window.attachedSheet == nil })
        #expect(state.confirmed == 1)
        #expect(!state.showing)
    }
}
