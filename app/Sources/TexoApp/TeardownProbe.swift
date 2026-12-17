import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=teardown app/.build/debug/Context
/// ```
///
///
///
///
///
///
///
///
///
///
///
enum TeardownProbe {
    private static let windowSize = NSSize(width: 900, height: 600)

    ///
    private static let budget: TimeInterval = 1.0

    private static let floodBytes = 64 << 20
    private static let chunkBytes = 16 << 10

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-teardown-probe-\(ProcessInfo.processInfo.processIdentifier)")
        setenv("TEXO_HOME", home.path, 1)
        defer { try? FileManager.default.removeItem(at: home) }
        MainThreadStallMonitor.shared.noteContext("action:teardown-probe")
        MainThreadStallMonitor.shared.start()

        let slow = Tally()
        let teardowns = Tally()
        TerminalDebugLog.categories = [.output, .lifecycle]
        TerminalDebugLog.sink = { message in
            if message.contains("surface write slow") { slow.bump() }
            if message.contains("tear down surface") { teardowns.bump() }
        }
        TerminalDebugLog.isEnabled = true
        defer { TerminalDebugLog.isEnabled = false }

        let beat = Heartbeat()
        beat.start()
        defer { beat.stop() }

        var gaps: [Round: TimeInterval] = [:]
        for round in Round.allCases {
            teardowns.reset()
            slow.reset()
            guard let gap = measure(round, beat: beat) else {
                print("✗ \(round.label)：这一趟没搭起来")
                return false
            }
            gaps[round] = gap
            check(teardowns.count > 0, "\(round.label)：面板真的离场了（surface 拆掉了）",
                  "包里一次 tear down surface 都没打")
            print(String(
                format: "· %@：主线程最多被按住 %.0f ms，libghostty 报了 %d 次「写得慢」",
                round.label, gap * 1000, slow.count
            ))
        }

        let quiet = gaps[.quiet] ?? 0
        check(gaps[.visibleFlood] ?? 0 < budget,
              "可见时猛喂，离场没有按住主线程",
              String(format: "被按住 %.0f ms", (gaps[.visibleFlood] ?? 0) * 1000))
        check(gaps[.hiddenFlood] ?? 0 < budget,
              "藏起来猛喂，离场也没有按住主线程",
              String(format: "被按住 %.0f ms，对照组只要 %.0f ms；栈见 %@",
                     (gaps[.hiddenFlood] ?? 0) * 1000, quiet * 1000, Paths.logDir()))

        return ok
    }


    private enum Round: CaseIterable {
        case quiet
        case visibleFlood
        case hiddenFlood

        var label: String {
            switch self {
            case .quiet: "对照（可见、不喂）"
            case .visibleFlood: "可见时猛喂"
            case .hiddenFlood: "藏起来猛喂"
            }
        }

        var hidden: Bool { self == .hiddenFlood }
        var flood: Bool { self != .quiet }
    }

    ///
    @MainActor
    private static func measure(_ round: Round, beat: Heartbeat) -> TimeInterval? {
        let state = TerminalViewState(terminalConfiguration: TerminalPane.appearance)
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        state.configuration = TerminalSurfaceOptions(backend: .inMemory(session))

        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: TerminalSurfaceView(context: state))
        window.makeKeyAndOrderFront(nil)
        guard ProbeSupport.waitFor(timeout: 5, { state.surface != nil }),
              let view = window.contentView.flatMap(terminalView(in:))
        else { return nil }

        if round.hidden {
            view.setSurfaceVisible(false)
            ProbeSupport.settle(0.2)
        }
        if round.flood {
            feed(session)
            let seen = session.readViewportText() ?? ""
            let xs = seen.filter { $0 == "x" }.count
            print("  · \(round.label)：喂完 \(floodBytes >> 20) MB，"
                + "屏幕上读到 \(xs) 个 x（\(seen.count) 字）")
        }

        window.makeFirstResponder(nil)
        beat.reset()
        var doomed: NSView? = window.contentView
        window.contentView = NSView()
        autoreleasepool { doomed = nil }
        _ = doomed
        ProbeSupport.settle(3.0)
        return beat.worst
    }

    ///
    @MainActor
    private static func feed(_ session: InMemoryTerminalSession) {
        var line = Data(repeating: UInt8(ascii: "x"), count: 78)
        line.append(contentsOf: [0x0D, 0x0A])
        var chunk = Data()
        while chunk.count < chunkBytes { chunk.append(line) }

        var sent = 0
        while sent < floodBytes {
            for _ in 0 ..< 16 {
                session.receive(chunk)
                sent += chunk.count
            }
            RunLoop.main.run(mode: .default, before: Date())
        }
    }

    @MainActor
    private static func terminalView(in view: NSView) -> TerminalView? {
        if let found = view as? TerminalView { return found }
        for child in view.subviews {
            if let found = terminalView(in: child) { return found }
        }
        return nil
    }
}

///
private final class Heartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(
        label: "com.usetexo.app.probe-heartbeat", qos: .utility
    )
    private var timer: DispatchSourceTimer?
    private var sentAt: TimeInterval?
    private var worstSoFar: TimeInterval = 0

    func start() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
        timer = source
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func reset() {
        lock.lock()
        worstSoFar = 0
        sentAt = nil
        lock.unlock()
    }

    var worst: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return worstSoFar
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let pending = sentAt {
            worstSoFar = max(worstSoFar, now - pending)
            lock.unlock()
            return
        }
        sentAt = now
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let back = ProcessInfo.processInfo.systemUptime
            lock.lock()
            worstSoFar = max(worstSoFar, back - now)
            sentAt = nil
            lock.unlock()
        }
    }
}

private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0

    func bump() {
        lock.lock()
        seen += 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        seen = 0
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}
