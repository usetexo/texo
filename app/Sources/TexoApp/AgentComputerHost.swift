import AppKit
import ApplicationServices
import TexoCore
import ScreenCaptureKit

@MainActor
protocol AgentComputerHosting: AnyObject {
    var hostID: String { get set }
    var reply: (([String: Any]) -> Void)? { get set }
    func receive(_ event: [String: Any])
    func cancel()
    func dispose()
}

/// Desktop IO belongs to the session's native service, never the chat ViewModel.
@MainActor
final class AgentComputerHost: AgentComputerHosting {
    var hostID = ""
    var reply: (([String: Any]) -> Void)?
    // The desktop is shared across sessions. Never interleave two owners' input.
    private static weak var owner: AgentComputerHost?
    private static var desktopEpoch: UInt64 = 0
    private var observationEpoch: UInt64 = 0
    private var observedWindows: NSArray = []
    private static let inputTag: Int64 = 0x435458434f4d50
    private var task: Task<Void, Never>?
    private var requestID: String?
    private var handled: [String: Double] = [:]
    private var observationExpiry: Task<Void,Never>?
    private var observation: AgentComputerObservation?
    private var monitorHealthy = false
    private var pendingWaitID: UUID?
    private var cancelPendingWait: (() -> Void)?
    private var eventTap: CFMachPort?
    private var eventSource: CFRunLoopSource?
    private var heldKeys: [CGKeyCode: CGEventFlags] = [:]
    private var heldButton: CGMouseButton?
    private var pointer = CGPoint.zero
    private var interrupted = false
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.cancel() } })
        }
    }

    func receive(_ event: [String: Any]) {
        guard event["host_id"] as? String == hostID,
              let id = event["request_id"] as? String else { return }
        if event["type"] as? String == "computer_finished" {
            if requestID == id { cancel() }
            return
        }
        guard event["type"] as? String == "computer_requested" else { return }
        let now = Date().timeIntervalSince1970 * 1000
        handled = handled.filter { $0.value > now }
        guard let deadline = event["expires_ms"] as? Double, deadline > now, deadline <= now + 31_000,
              handled[id] == nil, let arguments = event["arguments"] as? [String: Any] else { return }
        handled[id] = deadline
        let host = hostID
        func respond(_ result: [String: Any]) {
            reply?(["type":"computer_result", "host_id":host, "request_id":id, "result":result])
        }
        guard task == nil, Self.owner == nil else {
            respond(["ok":false,"error_code":"computer_busy","error":"另一个桌面操作正在运行，请等待后重新观察"])
            return
        }
        let command: AgentComputerCommand
        do { command = try AgentComputerCommand.decode(JSONSerialization.data(withJSONObject: arguments)) }
        catch { respond(["ok":false,"error_code":"invalid_computer_arguments","error":error.localizedDescription]); return }
        Self.owner = self
        interrupted = false
        requestID = id
        task = Task { [weak self] in
            guard let self else { return }
            let watchdog = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(max(0, deadline - Date().timeIntervalSince1970 * 1000)))
                if !Task.isCancelled { self?.cancel() }
            }
            let result: [String: Any]
            do { result = try await perform(command) }
            catch {
                result = ["ok":false, "error_code":interrupted ? "computer_interrupted" : "computer_failed",
                          "error":interrupted ? "本次桌面操作已停止。请重新观察当前状态，再决定下一步。" : error.localizedDescription,
                          "execution_state":"may_have_executed", "recovery":"observe; never replay uncertain input"]
            }
            watchdog.cancel()
            releaseInputs()
            if observation == nil { removeMonitor() }
            if Self.owner === self { Self.owner = nil }
            task = nil
            requestID = nil
            // A disconnect changes the host nonce; stale results cannot attach to its successor.
            reply?(["type":"computer_result", "host_id":host, "request_id":id, "result":result])
        }
    }

    #if compiler(>=6.2)
    isolated deinit {
        dispose()
    }
    #else
    deinit {
        MainActor.assumeIsolated { dispose() }
    }
    #endif

    func cancel() {
        interruptPending()
        removeMonitor()
    }
    private func interruptPending() {
        interrupted = true
        observationExpiry?.cancel()
        observationExpiry = nil
        observation = nil
        task?.cancel()
        let waiting = cancelPendingWait
        cancelPendingWait = nil
        pendingWaitID = nil
        waiting?()
        releaseInputs()
    }

    func dispose() {
        cancel()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        reply = nil
    }

    private func failure(_ text: String) -> Error { AgentComputerCommand.CommandError.invalid(text) }
    private func check(_ pid: Int32? = nil) throws {
        try Task.checkCancellation()
        guard !interrupted else { throw CancellationError() }
        if let pid {
            guard AXIsProcessTrusted(), monitorHealthy, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw failure("目标应用已切换或辅助功能权限不可用。请重新观察，不能继续输入。")
            }
        }
    }
    private func permissions() -> [String: Any] {
        ["screen_recording":CGPreflightScreenCaptureAccess(), "accessibility":AXIsProcessTrusted(),
         "input_monitoring":CGPreflightListenEventAccess(),
         "guidance":"在系统设置 → 隐私与安全性中为当前 texo 应用开启屏幕录制、辅助功能；若无法监听人工接手，再开启输入监控。授权后可能需要重新打开应用。"]
    }
    private func requireCapture() throws {
        guard CGPreflightScreenCaptureAccess() else { throw failure("无法截图：请在系统设置 → 隐私与安全性 → 屏幕录制中允许当前 texo 应用，然后重试。") }
    }
    private func requireInput() throws {
        guard AXIsProcessTrusted() else { throw failure("无法操作桌面：请在系统设置 → 隐私与安全性 → 辅助功能中允许当前 texo 应用，然后重试。") }
    }
    private func displays() throws -> [[String: Any]] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { throw failure("无法读取显示器列表") }
        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            return ["id":id, "x":bounds.minX, "y":bounds.minY, "width":bounds.width, "height":bounds.height]
        }
    }
    private func windows() -> [[String: Any]] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }.prefix(100).map { row in
            ["window_id":row[kCGWindowNumber as String] ?? 0, "pid":row[kCGWindowOwnerPID as String] ?? 0,
             "app":row[kCGWindowOwnerName as String] ?? "", "title":row[kCGWindowName as String] ?? "",
             "bounds":row[kCGWindowBounds as String] ?? [:]]
        }
    }
    private func perform(_ command: AgentComputerCommand) async throws -> [String: Any] {
        try check()
        switch command.action {
        case "status": return ["ok":true,"permissions":permissions(),"frontmost_pid":NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]
        case "windows": return ["ok":true,"windows":windows(),"displays":try displays(),"permissions":permissions()]
        case "observe":
            if let pid = command.pid {
                try requireInput()
                try installMonitor()
                try await activate(pid)
            }
            return try await capture(command.display_id ?? CGMainDisplayID())
        case "activate":
            try requireInput()
            try installMonitor()
            observation = nil
            Self.desktopEpoch &+= 1
            let pid = command.pid!
            try await activate(pid)
            return ["ok":true,"frontmost_pid":pid,"next_action":"observe"]
        case "act":
            try requireCapture()
            try requireInput()
            guard let snapshot = observation, let pid = command.pid, let token = command.observation_id,
                  snapshot.matches(id: token, pid: pid, now: Date(), displayBounds: CGDisplayBounds(snapshot.displayID)),
                  CGDisplayIsActive(snapshot.displayID) != 0, observationEpoch == Self.desktopEpoch,
                  observedWindows == targetWindows(pid) else {
                throw failure("截图已过期、目标应用不符或显示器已变化，请重新 observe")
            }
            // Prevalidate every coordinate before any irreversible key or click.
            for step in command.steps ?? [] {
                if let x = step.x, let y = step.y { _ = try snapshot.point(x:x, y:y) }
                if let x = step.to_x, let y = step.to_y { _ = try snapshot.point(x:x, y:y) }
            }
            try installMonitor()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(), pid != getpid() {
                // Clicking ctx's approval card can bring ctx forward. Only restore the
                // explicitly observed target, whose window layout and input remained unchanged.
                try await activate(pid)
            }
            try check(pid)
            observation = nil
            Self.desktopEpoch &+= 1
            var completed = 0
            for step in command.steps ?? [] {
                try check(pid)
                try await input(step, snapshot: snapshot, pid: pid)
                completed += 1
                // Yield so physical input and cancellation can interrupt the next step.
                try await Task.sleep(for: .milliseconds(20))
            }
            try check(pid)
            return ["ok":true,"completed_steps":completed,"frontmost_pid":pid,"next_action":"observe"]
        default: throw failure("未知桌面操作")
        }
    }

    private func capture(_ id: CGDirectDisplayID) async throws -> [String: Any] {
        observationExpiry?.cancel()
        observationExpiry = nil
        observation = nil
        try requireCapture()
        let content = try await shareableContent()
        try check()
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw failure("显示器不可用，请重新列出 displays") }
        let bounds = CGDisplayBounds(id)
        let scale = min(1, 2048 / max(bounds.width, bounds.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(bounds.width * scale))
        configuration.height = max(1, Int(bounds.height * scale))
        configuration.showsCursor = true
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let stamp = inputStamp()
        let epoch = Self.desktopEpoch
        let image = try await screenshot(SCContentFilter(display:display, excludingWindows:[]), configuration)
        try check()
        guard CGDisplayBounds(id) == bounds, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              stamp == inputStamp(), epoch == Self.desktopEpoch else {
            throw failure("截图期间应用或显示器发生变化，请重新观察")
        }
        let data = NSBitmapImageRep(cgImage:image).representation(using:.png, properties:[:])
        guard let data, data.count <= 6 * 1024 * 1024 else { throw failure("桌面截图超过 6 MiB，请降低显示分辨率后重试") }
        let token = UUID().uuidString
        // Keep a passive monitor while the model thinks/texo shows approval.
        // Screenshot-only use remains available when input permissions are missing.
        let controlReady = AXIsProcessTrusted() && (try? installMonitor()) != nil
        observationEpoch = epoch
        observedWindows = targetWindows(pid)
        observation = AgentComputerObservation(id:token, displayID:id, bounds:bounds, pixelWidth:image.width,
                                               pixelHeight:image.height, pid:pid, captured:Date())
        if !controlReady { observation = nil }
        else {
            observationExpiry = Task { [weak self] in
                try? await Task.sleep(for:.seconds(60))
                guard !Task.isCancelled, let self, self.observation?.id == token else { return }
                self.observation = nil
                if self.task == nil { self.removeMonitor() }
            }
        }
        return ["ok":true,"control_ready":controlReady,"permissions":permissions(),"observation_id":token,"frontmost_pid":pid,"windows":windows(),
                "display":["id":id,"x":bounds.minX,"y":bounds.minY,"width":bounds.width,"height":bounds.height,
                           "pixel_width":image.width,"pixel_height":image.height],
                "coordinate_space":"screenshot pixels, top-left origin; act maps these to global Quartz points",
                "attachments":[["name":"computer.png","mime":"image/png","base64":data.base64EncodedString()]]]
    }

    // The SDK exposes these snapshot properties as readonly but does not mark
    // SCShareableContent Sendable. Bridge only this immutable snapshot; callback
    // code never mutates it, and all subsequent access stays on the main actor.
    private struct ShareableContentSnapshot: @unchecked Sendable {
        let content: SCShareableContent
    }

    private func shareableContent() async throws -> SCShareableContent {
        let snapshot: ShareableContentSnapshot = try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            pendingWaitID = id
            cancelPendingWait = { continuation.resume(throwing:CancellationError()) }
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly:true) { [weak self] content, error in
                let snapshot = content.map { ShareableContentSnapshot(content: $0) }
                Task { @MainActor in
                    guard let self, self.pendingWaitID == id else { return }
                    self.pendingWaitID = nil
                    self.cancelPendingWait = nil
                    if let snapshot { continuation.resume(returning:snapshot) }
                    else { continuation.resume(throwing:error ?? self.failure("无法读取可截图的显示器")) }
                }
            }
        }
        return snapshot.content
    }
    private func screenshot(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            pendingWaitID = id
            cancelPendingWait = { continuation.resume(throwing:CancellationError()) }
            SCScreenshotManager.captureImage(contentFilter:filter, configuration:configuration) { [weak self] image, error in
                Task { @MainActor in
                    guard let self, self.pendingWaitID == id else { return }
                    self.pendingWaitID = nil
                    self.cancelPendingWait = nil
                    if let image { continuation.resume(returning:image) }
                    else { continuation.resume(throwing:error ?? self.failure("无法捕获桌面截图")) }
                }
            }
        }
    }
    private func activate(_ pid: Int32) async throws {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { Self.desktopEpoch &+= 1 }
        guard let app = NSRunningApplication(processIdentifier:pid), !app.isTerminated,
              app.activationPolicy == .regular, app.activate(options:[]) else { throw failure("无法激活目标应用") }
        for _ in 0..<40 {
            try check()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
            try await Task.sleep(for:.milliseconds(25))
        }
        try check(pid)
    }
    private func targetWindows(_ pid: Int32) -> NSArray {
        windows().filter { ($0["pid"] as? Int32) == pid }.map { row in
            ["window_id":row["window_id"] ?? 0,"bounds":row["bounds"] ?? [:]]
        } as NSArray
    }
    private func approvalInteraction(_ type: CGEventType, _ event: CGEvent) -> Bool {
        // Pointer movement alone does not consume an idle observation. During an
        // active batch every physical event cancels, including pointer movement.
        if type == .mouseMoved { return true }
        if [.keyDown,.keyUp,.flagsChanged].contains(type) {
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
        }
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
        for row in rows {
            guard let dictionary = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation:dictionary), rect.contains(event.location),
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            return (row[kCGWindowOwnerPID as String] as? Int32) == getpid()
        }
        return false
    }
    private func inputStamp() -> [UInt32] {
        let types: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.leftMouseDown,.leftMouseUp,.rightMouseDown,
            .rightMouseUp,.otherMouseDown,.otherMouseUp,.mouseMoved,.leftMouseDragged,.rightMouseDragged,.scrollWheel]
        return types.map { CGEventSource.counterForEventType(.combinedSessionState, eventType:$0) }
    }
    private func installMonitor() throws {
        if eventTap != nil && monitorHealthy { return }
        removeMonitor()
        let types: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.leftMouseDown,.leftMouseUp,.rightMouseDown,
            .rightMouseUp,.otherMouseDown,.otherMouseUp,.mouseMoved,.leftMouseDragged,.rightMouseDragged,.scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap:.cgSessionEventTap, place:.headInsertEventTap, options:.listenOnly,
            eventsOfInterest:mask, callback:{ _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                MainActor.assumeIsolated {
                    let host = Unmanaged<AgentComputerHost>.fromOpaque(context).takeUnretainedValue()
                    let own = event.getIntegerValueField(.eventSourceUserData) == AgentComputerHost.inputTag
                        && event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { host.monitorHealthy = false }
                    if !own || type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        if host.task == nil && type != .tapDisabledByTimeout && type != .tapDisabledByUserInput,
                           host.approvalInteraction(type, event) { return }
                        // Do not remove a tap from inside its callback; the task cleans it up.
                        host.interruptPending()
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo:context), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            throw failure("无法监听人工接手，本次未输入。请为当前 texo 应用开启输入监控与辅助功能权限后重试。")
        }
        monitorHealthy = true
        eventTap = tap
        eventSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap:tap, enable:true)
    }
    private func removeMonitor() {
        monitorHealthy = false
        if let tap = eventTap { CGEvent.tapEnable(tap:tap, enable:false); CFMachPortInvalidate(tap) }
        if let source = eventSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        eventTap = nil
        eventSource = nil
    }
    private func post(_ event: CGEvent?) throws {
        guard let event else { throw failure("无法创建系统输入事件") }
        event.setIntegerValueField(.eventSourceUserData, value:Self.inputTag)
        event.post(tap:.cghidEventTap)
    }
    private func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left) throws {
        pointer = point
        try post(CGEvent(mouseEventSource:nil, mouseType:type, mouseCursorPosition:point, mouseButton:button))
    }
    private func releaseInputs() {
        for (key, flags) in heldKeys {
            let event = CGEvent(keyboardEventSource:nil, virtualKey:key, keyDown:false)
            event?.flags = flags
            try? post(event)
        }
        heldKeys.removeAll()
        if let button = heldButton {
            try? mouse(button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp, pointer, button)
            heldButton = nil
        }
    }
    private func input(_ step: AgentComputerCommand.Step, snapshot: AgentComputerObservation, pid: Int32) async throws {
        let point = try step.x.flatMap { x in try step.y.map { try snapshot.point(x:x, y:$0) } }
        let button: CGMouseButton = step.button == "right" ? .right : step.button == "middle" ? .center : .left
        switch step.type {
        case "move": try mouse(.mouseMoved, point!)
        case "click", "drag":
            try mouse(.mouseMoved, point!)
            heldButton = button
            try mouse(button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown, point!, button)
            if step.type == "drag" {
                let end = try snapshot.point(x:step.to_x!, y:step.to_y!)
                let duration = step.ms ?? 300
                let count = max(1, duration / 20)
                for index in 1...count {
                    try await Task.sleep(for: .milliseconds(Double(duration) / Double(count)))
                    try check(pid)
                    let fraction = Double(index) / Double(count)
                    let next = CGPoint(x:point!.x + (end.x - point!.x) * fraction, y:point!.y + (end.y - point!.y) * fraction)
                    try mouse(button == .left ? .leftMouseDragged : button == .right ? .rightMouseDragged : .otherMouseDragged, next, button)
                }
            } else { try await Task.sleep(for:.milliseconds(30)); try check(pid) }
            try mouse(button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp, pointer, button)
            heldButton = nil
        case "scroll":
            try mouse(.mouseMoved, point!)
            let event = CGEvent(scrollWheelEvent2Source:nil, units:.pixel, wheelCount:2,
                                wheel1:step.dy ?? 0, wheel2:step.dx ?? 0, wheel3:0)
            event?.location = point!
            try post(event)
        case "key":
            let key = AgentComputerCommand.keyCodes[step.key!.lowercased()]!
            let flags = (step.modifiers ?? []).reduce(CGEventFlags()) { value, modifier in
                value.union(["command":.maskCommand,"control":.maskControl,"option":.maskAlternate,"shift":.maskShift][modifier]!)
            }
            heldKeys[key] = flags
            let down = CGEvent(keyboardEventSource:nil, virtualKey:key, keyDown:true)
            down?.flags = flags
            try post(down)
            try await Task.sleep(for:.milliseconds(20))
            try check(pid)
            let up = CGEvent(keyboardEventSource:nil, virtualKey:key, keyDown:false)
            up?.flags = flags
            try post(up)
            heldKeys.removeValue(forKey:key)
        case "text":
            let units = Array(step.text!.utf16)
            var index = 0
            while index < units.count {
                try check(pid)
                var end = min(index + 20, units.count)
                if end < units.count && (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
                let chunk = Array(units[index..<end])
                for isDown in [true, false] {
                    let event = CGEvent(keyboardEventSource:nil, virtualKey:0, keyDown:isDown)
                    chunk.withUnsafeBufferPointer { event?.keyboardSetUnicodeString(stringLength:chunk.count, unicodeString:$0.baseAddress) }
                    try post(event)
                }
                index = end
                try await Task.sleep(for:.milliseconds(5))
            }
        case "wait": try await Task.sleep(for:.milliseconds(step.ms ?? 0))
        default: throw failure("未知输入步骤")
        }
    }
}
