import AppKit
import TexoCore
import Foundation

///
enum ProbeSupport {
    /// AppKit otherwise constrains a negative initial frame onto a display.
    /// Callers provide screen-external coordinates before ordering the window.
    class OffscreenWindow: NSWindow {
        override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
                      backing: NSWindow.BackingStoreType, defer flag: Bool) {
            super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
            setFrameOrigin(contentRect.origin)
        }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// Measure rendered content, never LazyVStack/TextKit's estimated extent.
    @MainActor
    static func transcriptEndY(in scroll: NSScrollView, edge: TranscriptBottomEdge) -> CGFloat? {
        guard let text = scroll.documentView as? NSTextView else { return edge.endY(in: scroll) }
        guard let length = text.textContentStorage?.textStorage?.length, length > 0,
              let layout = text.textLayoutManager, let content = layout.textContentManager,
              let location = content.location(content.documentRange.location, offsetBy: length - 1),
              let range = NSTextRange(location: location, end: location) else { return nil }
        layout.ensureLayout(for: range)
        return layout.textLayoutFragment(for: location).map { // Measure the entire TextKit document, including both vertical insets.
            $0.layoutFragmentFrame.maxY + 2 * text.textContainerInset.height }
    }

    struct SessionHost {
        let process: Process
        let socket: String
        let pid: UInt32
    }

    ///
    @MainActor
    static func spawnSession(
        binary: String,
        root: URL,
        id: String,
        cols: Int,
        rows: Int,
        script: String,
        ready: String
    ) -> SessionHost? {
        let socket = root.appendingPathComponent("run/s-\(id).sock").path
        try? FileManager.default.createDirectory(
            at: root.appendingPathComponent("run"), withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(atPath: socket)
        try? FileManager.default.removeItem(atPath: ready)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "--id", id, "--cols", "\(cols)", "--rows", "\(rows)", "--cwd", root.path,
            "--", "/bin/sh", "-c", script,
        ]
        process.environment = ["TEXO_HOME": root.path, "TERM": "xterm-256color"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: ready),
               let probe = try? SessionConnection(
                   socketPath: socket, onOutput: { _, _ in }, onExit: { _ in }
               ) {
                probe.detach()
                return SessionHost(
                    process: process, socket: socket, pid: UInt32(process.processIdentifier)
                )
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        process.terminate()
        return nil
    }

    enum FakeKind {
        case terminal
        case claude
        case codex
        case web
        case webPage(String)
        case file
        case fileAt(String)
        case agentStream(command: [String] = ["texo", "claude-app"], cwd: String = "/tmp")

        fileprivate var fields: String {
            switch self {
            case .terminal: return #""kind":"terminal","command":[],"cwd":"/tmp""#
            case .claude: return #""kind":"terminal","command":["claude"],"cwd":"/tmp""#
            case .codex: return #""kind":"terminal","command":["codex"],"cwd":"/tmp""#
            case .web: return #""kind":"web","url":"https://example.com/probe""#
            case let .webPage(url): return #""kind":"web","url":"\#(url)""#
            case .file: return #""kind":"file","path":"/tmp/probe.txt""#
            case let .fileAt(path): return #""kind":"file","path":"\#(path)""#
            case let .agentStream(command, cwd):
                let argv = command.map { "\"\($0)\"" }.joined(separator: ",")
                return #""kind":"agent_stream","command":[\#(argv)],"cwd":"\#(cwd)""#
            }
        }
    }

    static func fakeSession(
        id: String, socket: String, pid: UInt32,
        kind: FakeKind = .terminal, title: String = "probe", state: String = "idle",
        createdAt: UInt64 = 0, why: String? = nil, code: Int32? = nil, handoff: String? = nil,
        agent: (tool: String, cwd: String)? = nil, parent: String? = nil
    ) -> Session? {
        var extra = ""
        if let why {
            let escaped = why.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            extra += ",\"why\":\"\(escaped)\""
        }
        if let code { extra += ",\"code\":\(code)" }
        if let parent { extra += ",\"parent\":\"\(parent)\"" }
        if let agent {
            extra += #","agent":{"tool":"\#(agent.tool)","id":"probe-agent","cwd":"\#(agent.cwd)"}"#
        }
        if let handoff {
            let escaped = handoff.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            extra += ",\"handoff\":\"\(escaped)\""
        }
        let line = """
        {"seq":1,"res":"session","session":{"id":"\(id)",\(kind.fields),\
        "title":"\(title)","state":"\(state)"\(extra),"liveness":"hosted",\
        "socket":"\(socket)","pid":\(pid),"created_at":\(createdAt)}}
        """
        guard case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
        else { return nil }
        return session
    }

    ///
    static func ttySize(_ path: String) -> (cols: UInt16, rows: UInt16)? {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var ws = winsize()
        guard ioctl(fd, TIOCGWINSZ, &ws) == 0 else { return nil }
        return (ws.ws_col, ws.ws_row)
    }

    @MainActor
    static func waitFor(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    /// Observe durable completion, including UI receipt and follow-up sync work.
    /// Production callers await the same method without pumping the run loop.
    @MainActor
    static func flushWorkspaceWrites(_ model: WorkspaceModel, timeout: TimeInterval = 5) -> Bool {
        var result: Bool?
        let task = Task { result = await model.flushWorkspaceWrites() }
        let completed = waitFor(timeout: timeout) { result != nil }
        if !completed { task.cancel() }
        return completed && result == true
    }

    // A model created while its predecessor owns the lease stays read-only.
    // Let cancelled tasks and accepted connections finish before reopening.
    @MainActor
    static func retireWorkspaceWriter(_ model: inout WorkspaceModel?, at root: URL) -> Bool {
        guard Paths.root() == root.path, model?.layoutReliabilityOwnsReplica == true else {
            print("✗ workspace writer missing or probe root changed")
            return false
        }
        model?.stop()
        model = nil
        guard WorkspacePersistence.waitForPendingIO(timeout: 5),
              waitFor({ (try? WorkspaceCommandLease(root: root.path)) != nil }) else {
            print("✗ previous workspace writer still owns the probe root")
            return false
        }
        return true
    }

    @MainActor
    static func settle(_ seconds: TimeInterval) {
        _ = waitFor(timeout: seconds) { false }
    }

    ///
    @MainActor
    static func settledViewport(
        _ pane: TerminalPane, stableRounds: Int = 4, timeout: TimeInterval = 6
    ) -> (cols: UInt16, rows: UInt16) {
        var last = pane.measuredViewport ?? (cols: 0, rows: 0)
        var same = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, same < stableRounds {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            let now = pane.measuredViewport ?? (cols: 0, rows: 0)
            if now == last { same += 1 } else { same = 0; last = now }
        }
        return last
    }

    ///
    ///
    static func linkToolsNextToExecutable(from source: URL) {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else { return }
        for name in ["texo", "texo-agent"] {
            let target = dir.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try? FileManager.default.createSymbolicLink(
                at: target, withDestinationURL: source.appendingPathComponent(name)
            )
        }
    }


    ///
    ///
    ///
    ///
    ///
    static func probeRoot(_ slot: String = "") -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(slot.isEmpty ? ".texo-probe" : ".texo-probe-\(slot)")
    }

    ///
    static func probeScratch(_ name: String) -> URL {
        probeRoot("scratch").appendingPathComponent(name)
    }

    /// Web panes require the same live owner leases as the normal GUI.
    @MainActor static func prepareBrowserProbeHost() -> Bool {
        guard let root = ProcessInfo.processInfo.environment["TEXO_HOME"], !root.isEmpty else {
            print("✗ browser probe requires an explicit TEXO_HOME")
            return false
        }
        do {
            try NativeBusinessHost.prepare(headless: false)
            return true
        } catch {
            print("✗ browser probe owner: \(error)")
            return false
        }
    }

    ///
    ///
    /// ```swift
    /// let root = ProbeSupport.claimProbeRoot()
    /// defer { ProbeSupport.releaseProbeRoot(root) }
    /// ```
    ///
    static func claimProbeRoot(_ slot: String = "", setEnv: Bool = true) -> URL {
        acquireProbeLock()
        let root = probeRoot(slot)
        reapProbeRoot(root)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if setEnv {
            setenv("TEXO_HOME", root.path, 1)
            envStack.append(root)
        }
        return root
    }

    ///
    static func releaseProbeRoot(_ root: URL) {
        precondition(WorkspacePersistence.waitForPendingIO(timeout: 10), "pending persistence at probe cleanup")
        reapProbeRoot(root)
        try? FileManager.default.removeItem(at: root)
        if let index = envStack.lastIndex(of: root) {
            envStack.remove(at: index)
            if let outer = envStack.last {
                setenv("TEXO_HOME", outer.path, 1)
            } else {
                unsetenv("TEXO_HOME")
            }
        }
        releaseProbeLock()
    }

    ///
    ///
    private static func reapProbeRoot(_ root: URL) {
        let run = root.appendingPathComponent("run")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: run.path) else {
            return
        }
        var pids: Set<pid_t> = []
        for name in names where name.hasSuffix(".sock") {
            let path = run.appendingPathComponent(name).path
            guard let socket = try? UnixSocket(path: path, label: "probe.reap") else { continue }
            // layout.sock is hosted by this App, unlike broker/session children.
            if let pid = socket.peerPID(), pid != getpid() { pids.insert(pid) }
            socket.close()
        }
        guard !pids.isEmpty else { return }

        for pid in pids { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
            usleep(50_000)
        }
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }


    ///
    ///
    private static func acquireProbeLock() {
        lockDepth += 1
        guard lockDepth == 1 else { return }  // Count nested claims only once.

        let lock = probeRoot().appendingPathExtension("lock")
        let owner = lock.appendingPathComponent("pid")
        let deadline = Date().addingTimeInterval(120)
        while true {
            if (try? FileManager.default.createDirectory(
                at: lock, withIntermediateDirectories: false
            )) != nil {
                try? "\(getpid())".write(to: owner, atomically: true, encoding: .utf8)
                return
            }
            let holder = (try? String(contentsOf: owner, encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let holder, kill(holder, 0) != 0 {
                print("  ! 上一次自检（pid \(holder)）没解锁就没了，接管")
                try? FileManager.default.removeItem(at: lock)
                continue
            }
            if Date() > deadline {
                print("  ! 等自检锁等了两分钟（pid \(holder.map(String.init) ?? "?") 占着），不等了")
                return
            }
            usleep(200_000)
        }
    }

    private static func releaseProbeLock() {
        lockDepth -= 1
        guard lockDepth == 0 else { return }
        try? FileManager.default.removeItem(at: probeRoot().appendingPathExtension("lock"))
    }

    nonisolated(unsafe) private static var envStack: [URL] = []
    nonisolated(unsafe) private static var lockDepth = 0

    static func locate(_ name: String) -> String? {
        var candidates: [String] = []
        if let dir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(dir.appendingPathComponent(name).path)
        }
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append("\(cwd)/target/debug/\(name)")
        candidates.append("\(cwd)/../target/debug/\(name)")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
