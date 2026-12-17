import AppKit
import Foundation
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct SidebarSplitWidthTests {
    private final class WeakBox<T: AnyObject> {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    private static func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "com.usetexo.tests.sidebar-width.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func makeSplitWindow(
        store: SidebarWidthStore,
        width: CGFloat = 1280,
        height: CGFloat = 820,
        initialDivider: CGFloat? = nil
    ) -> (
        window: NSWindow,
        split: NSSplitView,
        left: NSView,
        right: NSView,
        controller: SidebarSplitWidthController,
        probe: SidebarSplitWidth.Probe
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: -12000, y: -12000, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let split = NSSplitView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        split.isVertical = true
        split.dividerStyle = .thin

        let left = NSView()
        left.translatesAutoresizingMaskIntoConstraints = false
        let right = NSView()
        right.translatesAutoresizingMaskIntoConstraints = false

        split.addArrangedSubview(left)
        split.addArrangedSubview(right)

        NSLayoutConstraint.activate([
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: SidebarSplitWidth.minimum),
            left.widthAnchor.constraint(lessThanOrEqualToConstant: SidebarSplitWidth.maximum),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),
        ])

        let controller = SidebarSplitWidthController(store: store)
        let probe = SidebarSplitWidth.Probe(controller: controller)
        probe.frame = .zero
        left.addSubview(probe)

        window.contentView = split
        if let initialDivider {
            split.setPosition(initialDivider, ofDividerAt: 0)
        }
        split.layoutSubtreeIfNeeded()
        return (window, split, left, right, controller, probe)
    }

    private static func makeHostedSplitWindow(
        store: SidebarWidthStore,
        width: CGFloat = 1280,
        height: CGFloat = 820
    ) -> (
        window: NSWindow,
        container: NSView,
        split: NSSplitView,
        left: NSView,
        right: NSView,
        controller: SidebarSplitWidthController,
        probe: SidebarSplitWidth.Probe
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: -12000, y: -12000, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let split = NSSplitView(frame: container.bounds)
        split.autoresizingMask = [.width, .height]
        split.isVertical = true
        split.dividerStyle = .thin

        let left = NSView()
        left.translatesAutoresizingMaskIntoConstraints = false
        let right = NSView()
        right.translatesAutoresizingMaskIntoConstraints = false

        split.addArrangedSubview(left)
        split.addArrangedSubview(right)

        NSLayoutConstraint.activate([
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: SidebarSplitWidth.minimum),
            left.widthAnchor.constraint(lessThanOrEqualToConstant: SidebarSplitWidth.maximum),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),
        ])

        let controller = SidebarSplitWidthController(store: store)
        let probe = SidebarSplitWidth.Probe(controller: controller)
        probe.frame = .zero
        left.addSubview(probe)

        container.addSubview(split)
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        return (window, container, split, left, right, controller, probe)
    }

    private static func makeMouseEvent(
        _ type: NSEvent.EventType,
        window: NSWindow,
        x: CGFloat,
        y: CGFloat = 400
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: NSPoint(x: x, y: y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private static func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("首次启动无保存记录时恢复默认 264pt 且不误写入偏好")
    func firstLaunchRestoresDefaultWithoutWriting() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0.05)
        let setup = Self.makeSplitWindow(store: store, initialDivider: 350)
        defer {
            setup.window.close()
            setup.window.contentView = nil
        }

        let settled = try await Self.waitUntil {
            setup.split.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(settled, "初始宽度应覆盖预设的 350 并落到 264，实际为 \(setup.left.frame.width)")

        try await Task.sleep(for: .milliseconds(120))
        #expect(defaults.object(forKey: SidebarWidthStore.defaultKey) == nil)
    }

    @Test("拖动分隔条立即更新内存偏好并在防抖后落盘，重启重建窗口恢复该宽度")
    func dragPersistsAndRestoresAcrossRestart() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = SidebarWidthStore(defaults: defaults, debounce: 0.05)
        let first = Self.makeSplitWindow(store: firstStore)
        let initialSettled = try await Self.waitUntil {
            first.split.layoutSubtreeIfNeeded()
            return abs(first.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(initialSettled)

        first.split.setPosition(360, ofDividerAt: 0)
        first.split.layoutSubtreeIfNeeded()
        #expect(abs(first.left.frame.width - 360) < 1)
        #expect(firstStore.preferredWidth == 360)

        let persisted = try await Self.waitUntil {
            defaults.object(forKey: SidebarWidthStore.defaultKey) != nil
        }
        #expect(persisted)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 360)

        first.window.close()
        first.window.contentView = nil

        // Simulate app restart with a fresh SidebarWidthStore backed by the same defaults suite.
        let restartedStore = SidebarWidthStore(defaults: defaults, debounce: 0.05)
        let second = Self.makeSplitWindow(store: restartedStore)
        defer {
            second.window.close()
            second.window.contentView = nil
        }
        let restored = try await Self.waitUntil {
            second.split.layoutSubtreeIfNeeded()
            return abs(second.left.frame.width - 360) < 1
        }
        #expect(restored, "重启后应恢复侧栏宽度 360，实际为 \(second.left.frame.width)")
    }

    @Test("防抖未到之前新开窗口即可读到最新偏好")
    func newWindowReadsPendingWidthBeforeDebounceFlushes() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 60)
        let first = Self.makeSplitWindow(store: store)
        defer {
            first.window.close()
            first.window.contentView = nil
        }
        let initialSettled = try await Self.waitUntil {
            first.split.layoutSubtreeIfNeeded()
            return abs(first.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(initialSettled)

        first.split.setPosition(344, ofDividerAt: 0)
        first.split.layoutSubtreeIfNeeded()
        #expect(defaults.object(forKey: SidebarWidthStore.defaultKey) == nil)
        #expect(store.preferredWidth == 344)

        let second = Self.makeSplitWindow(store: store)
        defer {
            second.window.close()
            second.window.contentView = nil
        }
        let restored = try await Self.waitUntil {
            second.split.layoutSubtreeIfNeeded()
            return abs(second.left.frame.width - 344) < 1
        }
        #expect(restored)
    }

    @Test("亚像素 Retina 慢拖不丢步进且落盘取整到整点")
    func subPointDragsAccumulateAndRoundToWholePoints() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        let setup = Self.makeSplitWindow(store: store)
        defer {
            setup.window.close()
            setup.window.contentView = nil
        }
        let initialSettled = try await Self.waitUntil {
            setup.split.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(initialSettled)

        setup.split.setPosition(300, ofDividerAt: 0)
        setup.split.layoutSubtreeIfNeeded()
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 300)

        for step: CGFloat in [300.25, 300.5, 300.75, 301.0] {
            setup.split.setPosition(step, ofDividerAt: 0)
            setup.split.layoutSubtreeIfNeeded()
        }
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 301)

        // Verify store rounding directly for fractional points.
        store.recordLiveWidth(312.25)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 312)
        store.recordLiveWidth(312.6)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 313)
    }

    @Test("窗口缩窄挤小侧栏时不覆盖已保存宽度，恢复宽窗后再拖分隔条正常记录")
    func windowResizeDoesNotOverwriteSavedWidth() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(400.0, forKey: SidebarWidthStore.defaultKey)

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        let setup = Self.makeSplitWindow(store: store, width: 1280)
        defer {
            setup.window.close()
            setup.window.contentView = nil
        }
        let initialSettled = try await Self.waitUntil {
            setup.split.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - 400) < 1
        }
        #expect(initialSettled)

        // Shrink window to 900pt: detail minWidth 560 forces sidebar to ~339pt.
        setup.window.setContentSize(NSSize(width: 900, height: 820))
        setup.split.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.left.frame.width < 345)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 400)

        // Restore wide window, then explicitly move divider to 350pt.
        setup.window.setContentSize(NSSize(width: 1280, height: 820))
        setup.split.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 400)

        setup.split.setPosition(350, ofDividerAt: 0)
        setup.split.layoutSubtreeIfNeeded()
        #expect(abs(setup.left.frame.width - 350) < 1)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 350)
    }

    @Test("窄窗启动夹紧侧栏时不覆盖更大的已保存宽度")
    func narrowWindowInitialRestoreDoesNotOverwriteSavedWidth() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(400.0, forKey: SidebarWidthStore.defaultKey)

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        let setup = Self.makeSplitWindow(store: store, width: 900)
        defer {
            setup.window.close()
            setup.window.contentView = nil
        }
        let settled = try await Self.waitUntil {
            setup.split.layoutSubtreeIfNeeded()
            return setup.left.frame.width > 0 && setup.left.frame.width <= 345
        }
        #expect(settled, "900pt 窄窗应将侧栏视觉夹紧至 <= 345，实际为 \(setup.left.frame.width)")
        try await Task.sleep(for: .milliseconds(80))
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 400)
    }

    @Test("关窗和应用退出通知会立即把防抖中的宽度刷盘")
    func windowCloseAndAppTerminationFlushPendingWidth() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Window close flushes pending width immediately.
        let store1 = SidebarWidthStore(defaults: defaults, debounce: 60)
        let first = Self.makeSplitWindow(store: store1)
        let settled1 = try await Self.waitUntil {
            first.split.layoutSubtreeIfNeeded()
            return abs(first.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(settled1)

        first.split.setPosition(332, ofDividerAt: 0)
        first.split.layoutSubtreeIfNeeded()
        #expect(defaults.object(forKey: SidebarWidthStore.defaultKey) == nil)
        first.window.close()
        first.window.contentView = nil
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 332)

        // 2. Application willTerminate notification flushes pending width immediately.
        let store2 = SidebarWidthStore(defaults: defaults, debounce: 60)
        let second = Self.makeSplitWindow(store: store2)
        defer {
            second.window.close()
            second.window.contentView = nil
        }
        let settled2 = try await Self.waitUntil {
            second.split.layoutSubtreeIfNeeded()
            return abs(second.left.frame.width - 332) < 1
        }
        #expect(settled2)

        second.split.setPosition(388, ofDividerAt: 0)
        second.split.layoutSubtreeIfNeeded()
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 332)

        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 388)
    }

    @Test("损坏值、越界值、折叠与隐藏状态均被安全拦截或夹取")
    func corruptOutOfRangeAndHiddenSafeguards() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        for bad in [0.0, -50.0, Double.nan, Double.infinity] as [Any] {
            defaults.set(bad, forKey: SidebarWidthStore.defaultKey)
            #expect(store.preferredWidth == SidebarSplitWidth.initial)
        }
        defaults.set("abc", forKey: SidebarWidthStore.defaultKey)
        #expect(store.preferredWidth == SidebarSplitWidth.initial)
        defaults.set(true, forKey: SidebarWidthStore.defaultKey)
        #expect(store.preferredWidth == SidebarSplitWidth.initial)

        defaults.set(180.0, forKey: SidebarWidthStore.defaultKey)
        #expect(store.preferredWidth == SidebarSplitWidth.minimum)
        defaults.set(600.0, forKey: SidebarWidthStore.defaultKey)
        #expect(store.preferredWidth == 600)
        defaults.set(Double(SidebarSplitWidth.maximum + 200), forKey: SidebarWidthStore.defaultKey)
        #expect(store.preferredWidth == SidebarSplitWidth.maximum)

        #expect(SidebarSplitWidthMetrics.normalizeLive(0) == nil)
        #expect(SidebarSplitWidthMetrics.normalizeLive(1280) == nil)

        // Hidden sidebar pane must not overwrite persisted width on split resize notifications.
        defaults.set(320.0, forKey: SidebarWidthStore.defaultKey)
        let setup = Self.makeSplitWindow(store: store)
        defer {
            setup.window.close()
            setup.window.contentView = nil
        }
        let settled = try await Self.waitUntil {
            setup.split.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - 320) < 1
        }
        #expect(settled)

        setup.left.isHidden = true
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: setup.split)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 320)
    }

    @Test("TEXO_PROBE 与 TEXO_SMOKE 环境下禁用偏好读写")
    func probeAndSmokeEnvironmentsDisablePersistence() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(380.0, forKey: SidebarWidthStore.defaultKey)

        for env in [["TEXO_PROBE": "layout"], ["TEXO_SMOKE": "multiwindow"]] {
            let store = SidebarWidthStore.makeShared(environment: env, standard: { defaults })
            #expect(store.preferredWidth == SidebarSplitWidth.initial)
            store.recordLiveWidth(310)
            store.flush()
            #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 380)
        }
    }

    @Test("关窗并清空内容视图后 Probe 与 Controller 可正常释放")
    func windowCloseReleasesProbeAndController() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0.05)
        let refs: (window: NSWindow, probe: WeakBox<SidebarSplitWidth.Probe>, controller: WeakBox<SidebarSplitWidthController>) = autoreleasepool {
            let setup = Self.makeSplitWindow(store: store)
            return (setup.window, WeakBox(setup.probe), WeakBox(setup.controller))
        }

        let settled = try await Self.waitUntil {
            autoreleasepool {
                refs.window.contentView?.layoutSubtreeIfNeeded()
                guard let split = refs.window.contentView as? NSSplitView,
                      let left = split.arrangedSubviews.first else { return false }
                return abs(left.frame.width - SidebarSplitWidth.initial) < 1
            }
        }
        #expect(settled)

        autoreleasepool {
            refs.window.close()
            refs.window.contentView = nil
        }

        #expect(refs.probe.value == nil)
        #expect(refs.controller.value == nil)
    }

    @Test("放宽上限到 640pt 内容宽后可拖动持久化并跨重启恢复")
    func expandedMaximumWidthPersistsAndRestores() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = SidebarWidthStore(defaults: defaults, debounce: 0)
        let first = Self.makeSplitWindow(store: firstStore, width: 1280)
        let initialSettled = try await Self.waitUntil {
            first.split.layoutSubtreeIfNeeded()
            return abs(first.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(initialSettled)

        first.split.setPosition(580, ofDividerAt: 0)
        first.split.layoutSubtreeIfNeeded()
        #expect(abs(first.left.frame.width - 580) < 1)
        #expect(firstStore.preferredWidth == 580)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 580)

        first.split.setPosition(SidebarSplitWidth.maximum, ofDividerAt: 0)
        first.split.layoutSubtreeIfNeeded()
        #expect(abs(first.left.frame.width - SidebarSplitWidth.maximum) < 1)
        #expect(firstStore.preferredWidth == SidebarSplitWidth.maximum)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == Double(SidebarSplitWidth.maximum))

        first.window.close()
        first.window.contentView = nil

        let restartedStore = SidebarWidthStore(defaults: defaults, debounce: 0)
        let second = Self.makeSplitWindow(store: restartedStore, width: 1280)
        defer {
            second.window.close()
            second.window.contentView = nil
        }
        let restored = try await Self.waitUntil {
            second.split.layoutSubtreeIfNeeded()
            return abs(second.left.frame.width - SidebarSplitWidth.maximum) < 1
        }
        #expect(restored)
    }

    @Test("浮动侧栏卡片右边缘命中拖动手柄并保持 1:1 拖动与范围夹取")
    func floatingModeHandleAlignsWithCardBorderAndDrags() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        let setup = Self.makeHostedSplitWindow(store: store, width: 1280)
        let divider = SidebarDividerLine(inset: 8)
        defer {
            divider.detach()
            setup.window.close()
            setup.window.contentView = nil
        }
        divider.attach(to: setup.window)

        let settled = try await Self.waitUntil {
            setup.container.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(settled)

        setup.split.setPosition(300, ofDividerAt: 0)
        setup.split.layoutSubtreeIfNeeded()
        divider.sync()

        #expect(SidebarDividerLine.resizeHandleRect(
            paneFrame: NSRect(x: 0, y: 0, width: 300, height: 820),
            detailFrame: NSRect(x: 301, y: 0, width: 979, height: 820),
            splitBounds: NSRect(x: 0, y: 0, width: 1280, height: 820),
            inset: 8
        ) == NSRect(x: 288, y: 0, width: 15, height: 820))
        #expect(divider.handle.superview === setup.container)
        let hitAt: (CGFloat) -> NSView? = { x in
            let point = setup.container.convert(NSPoint(x: x, y: 400), to: setup.container.superview)
            return setup.container.hitTest(point)
        }
        for x: CGFloat in [288, 289, 292, 296, 300, 302] {
            #expect(hitAt(x) === divider.handle, "x=\(x) 应命中侧栏拖动把手")
        }
        #expect(hitAt(280) === setup.left)
        #expect(hitAt(310) === setup.right)

        // Start dragging directly on the visible card right border (x = 292) by +200pt.
        divider.handle.mouseDown(with: try Self.makeMouseEvent(.leftMouseDown, window: setup.window, x: 292))
        divider.handle.mouseDragged(with: try Self.makeMouseEvent(.leftMouseDragged, window: setup.window, x: 492))
        divider.handle.mouseUp(with: try Self.makeMouseEvent(.leftMouseUp, window: setup.window, x: 492))

        #expect(abs(setup.left.frame.width - 500) < 1)
        #expect(store.preferredWidth == 500)
        #expect(defaults.double(forKey: SidebarWidthStore.defaultKey) == 500)
        #expect(hitAt(492) === divider.handle)
        #expect(hitAt(488) === divider.handle)
        #expect(hitAt(502) === divider.handle)

        // Drag past maximum clamps to SidebarSplitWidth.maximum.
        divider.handle.mouseDown(with: try Self.makeMouseEvent(.leftMouseDown, window: setup.window, x: 492))
        divider.handle.mouseDragged(with: try Self.makeMouseEvent(.leftMouseDragged, window: setup.window, x: 900))
        divider.handle.mouseUp(with: try Self.makeMouseEvent(.leftMouseUp, window: setup.window, x: 900))
        #expect(abs(setup.left.frame.width - SidebarSplitWidth.maximum) < 1)

        // Drag below minimum clamps to SidebarSplitWidth.minimum.
        let maxEdge = setup.left.frame.maxX - 8
        divider.handle.mouseDown(with: try Self.makeMouseEvent(.leftMouseDown, window: setup.window, x: maxEdge))
        divider.handle.mouseDragged(with: try Self.makeMouseEvent(.leftMouseDragged, window: setup.window, x: 50))
        divider.handle.mouseUp(with: try Self.makeMouseEvent(.leftMouseUp, window: setup.window, x: 50))
        #expect(abs(setup.left.frame.width - SidebarSplitWidth.minimum) < 1)
    }

    @Test("侧栏隐藏和分离时清理拖动手柄，恢复显示后重新挂回")
    func hiddenAndDetachedCleanupRemovesHandle() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SidebarWidthStore(defaults: defaults, debounce: 0)
        let setup = Self.makeHostedSplitWindow(store: store, width: 1280)
        let divider = SidebarDividerLine(inset: 8)
        defer {
            divider.detach()
            setup.window.close()
            setup.window.contentView = nil
        }
        divider.attach(to: setup.window)

        let settled = try await Self.waitUntil {
            setup.container.layoutSubtreeIfNeeded()
            return abs(setup.left.frame.width - SidebarSplitWidth.initial) < 1
        }
        #expect(settled)
        divider.sync()
        #expect(divider.handle.superview === setup.container)

        setup.left.isHidden = true
        divider.sync()
        #expect(divider.handle.superview == nil)

        setup.left.isHidden = false
        setup.split.layoutSubtreeIfNeeded()
        divider.sync()
        #expect(divider.handle.superview === setup.container)

        divider.detach()
        #expect(divider.handle.superview == nil)
    }
}
