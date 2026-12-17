import AppKit
import TexoCore
import SwiftUI

/// Real CEF + the production floating window. Uses an isolated TEXO_HOME and a
/// caller-owned loopback HTTP fixture (TEXO_PROBE_BROWSER_URL).
enum AgentBrowserProbe {
  @MainActor static func stream() -> Bool {
    let home = ProbeSupport.claimProbeRoot()
    defer { ProbeSupport.releaseProbeRoot(home) }
    guard ProbeSupport.prepareBrowserProbeHost() else { return false }
    guard let socket = ProcessInfo.processInfo.environment["TEXO_PROBE_BROWSER_SOCKET"] else {
      return false
    }
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.contentView = NSHostingView(rootView: Color.black)
    window.makeKeyAndOrderFront(nil)
    let peek = WebPeek()
    let browserHost = AgentBrowserHost(session: "browserprobe") { value in
      peek.present(agent: value, origin: .init(owner: "browserprobe"))
      return true
    }
    let model = AgentStreamModel(
      sessionID: "browserprobe", hostIdentity: "browserprobe", target: .direct(socket: socket), browserHost: browserHost)
    window.contentView = NSHostingView(rootView: AgentStreamView(model: model))
    defer {
      model.detach()
      peek.close()
      window.orderOut(nil)
    }
    let ready = ProbeSupport.waitFor(timeout: 10) {
      model.configurationReady && model.supportsBrowser
    }
    guard ready else {
      print("✗ browser host negotiation: \(model.error ?? "not ready")")
      return false
    }
    let env = ProcessInfo.processInfo.environment
    let prompt = env["TEXO_PROBE_BROWSER_PROMPT"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
    let marker = prompt == nil ? "browser-e2e-done" : "BROWSER_ACCEPTANCE_DONE"
    model.send(prompt ?? "Run browser fixture")
    let completed = ProbeSupport.waitFor(timeout: prompt == nil ? 40 : 300) {
      if let approval = model.pendingApproval {
        model.decide(prompt == nil || approval.name == "browser" ? "allow_once" : "deny")
      }
      return !model.busy && model.messages.contains { $0.role == .assistant && $0.text.contains(marker) }
    }
    print(
      completed
        ? "✓ model → texo-agent → stream host → native panel → Chromium → multimodal model"
        : "✗ browser stream: \(model.error ?? "incomplete")")
    if prompt != nil {
      for message in model.messages where message.role == .assistant || message.role == .error {
        print("[\(message.role)] \(message.text)")
      }
      if let output = env["TEXO_PROBE_BROWSER_OUTPUT"],
        let data = try? JSONEncoder().encode(model.messages) {
        try? data.write(to: URL(fileURLWithPath: output).appendingPathComponent("transcript.json"))
      }
      if let hold = env["TEXO_PROBE_BROWSER_HOLD"].flatMap(Double.init) {
        ProbeSupport.settle(min(hold, 600))
      }
    }
    return completed
  }
  @MainActor static func run() -> Bool {
    let home = ProbeSupport.claimProbeRoot()
    defer { ProbeSupport.releaseProbeRoot(home) }
    guard ProbeSupport.prepareBrowserProbeHost() else { return false }
    guard let url = ProcessInfo.processInfo.environment["TEXO_PROBE_BROWSER_URL"] else {
      return false
    }
    let output = ProcessInfo.processInfo.environment["TEXO_PROBE_BROWSER_OUTPUT"] ?? home.path
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    let sessionInput = NSTextView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760))
    sessionInput.string = "Session input"
    window.contentView = sessionInput
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(sessionInput)
    let peek = WebPeek()
    let browser = AgentBrowser(session: "probe")
    browser.hostID = String(repeating: "a", count: 32)
    browser.present = { value in
      peek.present(agent: value, origin: .init(owner: "probe"))
      return true
    }
    var done = false
    var ok = true
    func check(_ condition: Bool, _ label: String) {
      print("\(condition ? "✓" : "✗") \(label)")
      ok = ok && condition
    }
    Task { @MainActor in
      defer {
        browser.dispose()
        peek.close()
        window.orderOut(nil)
        done = true
      }
      do {
        let previous = WebEngine.current
        let keyBeforeOpening = NSApp.keyWindow
        check(window.firstResponder === sessionInput, "session input is the first responder before opening")
        let opened = try await browser.perform(["action": "open", "url": url])
        check(
          opened["engine"] as? String == "chromium"
            && browser.pane?.chromiumView?.hasBrowser == true,
          "real Chromium opened through WebPeek")
        check(WebEngine.current == previous, "ordinary page engine unchanged")
        check(peek.backdropWindow == nil, "agent window does not cover the session with a backdrop")
        // Probes run before app activation, so the key window may initially be nil.
        // Compare the actual focus before/after instead of assuming an active app.
        check(NSApp.keyWindow === keyBeforeOpening && window.firstResponder === sessionInput
                && peek.window?.isKeyWindow == false,
              "opening agent browser preserves session keyboard focus")
        if let panel = peek.window, let pageView = browser.pane?.hostedView {
          check(panel.isMovable && panel.styleMask.contains(.resizable), "agent window can move and resize")
          check(panel.frame.width <= 560 && panel.frame.height <= 450,
                "agent browser opens as a small window")
          check(panel.standardWindowButton(.closeButton)?.isHidden == true
                  && panel.titleVisibility == .hidden && panel.titlebarAppearsTransparent
                  && panel.styleMask.contains(.fullSizeContentView),
                "mini-player style hides native title bar and traffic lights")
          let movedFrame = panel.frame.offsetBy(dx: -70, dy: -35)
          panel.setFrame(movedFrame, display: true)
          peek.noteArea(window.frame)
          check(panel.frame == movedFrame, "session layout does not undo a moved browser window")
          let resized = NSRect(origin: panel.frame.origin, size: NSSize(width: 510, height: 380))
          panel.setFrame(resized, display: true)
          peek.noteArea(window.frame)
          check(panel.frame == resized, "session layout preserves user resizing")
          @MainActor func mouse(_ point: NSPoint, in target: NSWindow) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                              timestamp: 0, windowNumber: target.windowNumber, context: nil,
                              eventNumber: 0, clickCount: 1, pressure: 1)!
          }
          let pagePoint = pageView.convert(NSPoint(x: pageView.bounds.midX, y: pageView.bounds.midY), to: nil)
          check(browser.isPageInteraction(mouse(pagePoint, in: panel)), "page clicks are recognized for interrupting the current operation")
          let titlePoint = NSPoint(x: panel.frame.width / 2, y: panel.frame.height - 5)
          check(!browser.isPageInteraction(mouse(titlePoint, in: panel)), "toolbar dragging does not interrupt page input")
          check(!browser.isPageInteraction(mouse(.zero, in: window)), "session input does not take over the browser")
          let clamped = WebPeek.constrainAgentFrame(NSRect(x: 9000, y: -9000, width: 500, height: 400),
                                                   to: NSRect(x: 0, y: 0, width: 1200, height: 800))
          check(NSRect(x: 0, y: 0, width: 1200, height: 800).contains(clamped),
                "a removed display cannot strand the browser off screen")
        }
        if ProcessInfo.processInfo.environment["TEXO_PROBE_BROWSER_SCREENSHOT"] == "1",
          let panel = peek.window
        {
          try await Task.sleep(for: .milliseconds(400))
          let screenshot = Process()
          screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
          screenshot.arguments = ["-x", "-l", String(panel.windowNumber), "\(output)/window.png"]
          try screenshot.run()
          while screenshot.isRunning { try await Task.sleep(for: .milliseconds(50)) }
          check(screenshot.terminationStatus == 0, "native window screenshot captured")
        }
        let page = browser.pane
        let moved = try await browser.perform([
          "action": "act",
          "steps": [
            ["type": "capture"], ["type": "down", "key": "ArrowRight"],
            ["type": "wait", "ms": 220],
            ["type": "capture"], ["type": "up", "key": "ArrowRight"], ["type": "wait", "ms": 100],
            ["type": "capture"],
          ],
        ])
        let state = try await browser.perform([
          "action": "evaluate", "expression": "({x,held:[...held],events})",
        ])
        let values = state["value"] as? [String: Any] ?? [:]
        check(
          (values["x"] as? Double ?? 0) > 0 && (values["held"] as? [String]) == [],
          "key hold moves; release stops")
        let events = values["events"] as? [[String: Any]] ?? []
        check(
          events.count >= 2 && events.allSatisfy { $0["trusted"] as? Bool == true },
          "input reaches DOM as trusted Chromium input")
        check(
          (moved["frame_timing"] as? [String: Any])?["count"] as? Int ?? 0 > 5,
          "real RAF intervals captured")
        let pictures = moved["attachments"] as? [[String: Any]] ?? []
        check(pictures.count == 3, "explicit final capture avoids a redundant trailing frame")
        check((moved["frame_observations"] as? [[String: Any]])?.count == pictures.count,
              "retained captures keep matching geometry observations")
        for (index, picture) in pictures.enumerated() {
          if let raw = picture["base64"] as? String, let data = Data(base64Encoded: raw) {
            try data.write(to: URL(fileURLWithPath: "\(output)/frame-\(index).png"))
          }
        }
        let releasedCapture = try await browser.perform([
          "action":"act", "steps":[["type":"down","key":"ArrowRight"],["type":"capture"]]])
        check((releasedCapture["attachments"] as? [[String:Any]])?.count == 2,
              "held-input release still receives a final observation")
        let afterReleaseCapture = try await browser.perform(["action":"evaluate","expression":"[...held]"])
        check((afterReleaseCapture["value"] as? [String]) == [], "post-capture held key is released")
        let afterCaptureWait = try await browser.perform([
          "action":"act", "steps":[["type":"capture"],["type":"wait","ms":30]]])
        check((afterCaptureWait["attachments"] as? [[String:Any]])?.count == 2,
              "a later step retains its own final observation")
        let legacyConnection = AgentBrowser.connectionMessage(
          hostID: browser.hostID, supportedCapabilities: ["browser_background_v1"])
        let guardedConnection = AgentBrowser.connectionMessage(
          hostID: browser.hostID, supportedCapabilities: ["browser_background_v1", "browser_origin_guard_v1"])
        check((legacyConnection["capabilities"] as? [String: Any])?["origin_guard"] == nil,
              "legacy runtime handshake omits unknown origin-guard capability")
        check((guardedConnection["capabilities"] as? [String: Any])?["origin_guard"] as? Bool == true,
              "current runtime negotiates origin guard")
        let sampleStartObservation = try await browser.perform(["action":"evaluate","expression":"x"])
        let sampleStart = sampleStartObservation["value"] as? Double ?? 0
        let sampled = try await browser.perform([
          "action": "act", "steps": [
            ["type": "down", "key": "ArrowRight"],
            ["type": "sample", "expression": "({x,held:[...held]})",
             "until": "x >= \(sampleStart + 20)", "deadline_ms": 1200, "interval_ms": 20],
            ["type": "up", "key": "ArrowRight"], ["type": "capture"],
          ],
        ])
        let sampledResult = (sampled["state_samples"] as? [[String: Any]])?.first?["result"] as? [String: Any] ?? [:]
        let sampledRows = sampledResult["samples"] as? [[String: Any]] ?? []
        let sampledValue = sampledRows.last?["value"] as? [String: Any] ?? [:]
        check(sampledResult["condition_met"] as? Bool == true
                && (sampledValue["x"] as? Double ?? 0) >= sampleStart + 20,
              "same native call samples held input until the declared condition")
        check((sampled["attachments"] as? [[String: Any]])?.isEmpty == false
                && sampled["step_times_ms"] is [[String: Any]],
              "native samples share an operation timeline with captures")
        let releasedAfterSample = try await browser.perform(["action": "evaluate", "expression": "[...held]"])
        check((releasedAfterSample["value"] as? [String]) == [], "sampling operation releases held input")
        let sampleDeadline = try await browser.perform([
          "action": "act", "steps": [
            ["type": "sample", "expression": "x", "until": "false", "deadline_ms": 50],
          ],
        ])
        let deadlineResult = (sampleDeadline["state_samples"] as? [[String: Any]])?.first?["result"] as? [String: Any] ?? [:]
        check(deadlineResult["termination"] as? String == "deadline"
                && deadlineResult["condition_met"] as? Bool == false,
              "native unmet sample condition retains the deadline nonpass")
        let stalledSample = try await browser.perform([
          "action": "act", "steps": [
            ["type": "sample", "expression": "new Promise(()=>{})", "until": "true", "deadline_ms": 50],
          ],
        ])
        let stalledResult = (stalledSample["state_samples"] as? [[String: Any]])?.first?["result"] as? [String: Any] ?? [:]
        check(stalledResult["termination"] as? String == "deadline"
                && stalledResult["late_probe_possible"] as? Bool == true,
              "native async sample cannot hide an expired observation")
        do {
          _ = try await browser.perform(["action": "observe", "expected_origin": "https://other.invalid"])
          check(false, "mismatched preview origin is refused")
        } catch {
          check(true, "mismatched preview origin is refused")
        }
        peek.promote()
        check(browser.pane === page && peek.pane === page, "expand retains same page")
        let afterExpand = try await browser.perform(["action": "evaluate", "expression": "x"])
        check((afterExpand["value"] as? Double ?? 0) > 0, "expand retains game state")
        peek.promote()
        _ = try await browser.perform([
          "action": "evaluate", "expression": "document.querySelector('input').focus()",
        ])
        _ = try await browser.perform([
          "action": "act", "steps": [["type": "text", "text": "测试 Chromium"]],
        ])
        let typed = try await browser.perform([
          "action": "evaluate", "expression": "document.querySelector('input').value",
        ])
        check(typed["value"] as? String == "测试 Chromium", "Unicode text enters focused field")
        _ = try await browser.perform([
          "action": "evaluate",
          "expression":
            "window.drags=[];addEventListener('mousemove',e=>drags.push(e.buttons));window.mouse=[];addEventListener('mousedown',e=>mouse.push([e.type,e.isTrusted]));addEventListener('mouseup',e=>mouse.push([e.type,e.isTrusted]));document.activeElement.blur()",
        ])
        _ = try await browser.perform([
          "action": "act",
          "steps": [
            ["type": "move", "x": 200, "y": 120], ["type": "mouse_down"],
            ["type": "move", "x": 220, "y": 130], ["type": "mouse_up"],
          ],
        ])
        let mouse = try await browser.perform(["action": "evaluate", "expression": "mouse"])
        check((mouse["value"] as? [[Any]])?.count == 2, "real mouse down/up reaches page")
        let dragged = try await browser.perform([
          "action": "evaluate", "expression": "drags.includes(1)",
        ])
        check(dragged["value"] as? Bool == true, "mouse move preserves held button for dragging")
        _ = try await browser.perform([
          "action": "evaluate",
          "expression":
            "window.shiftRelease=null;addEventListener('keyup',e=>{if(e.key==='Shift')shiftRelease={shift:e.shiftKey,code:e.code}})",
        ])
        _ = try await browser.perform([
          "action": "act", "steps": [["type": "press", "key": "Shift"]],
        ])
        let shift = try await browser.perform(["action": "evaluate", "expression": "shiftRelease"])
        let shiftValue = shift["value"] as? [String: Any] ?? [:]
        check(
          shiftValue["shift"] as? Bool == false && shiftValue["code"] as? String == "ShiftLeft",
          "modifier release uses correct flags and physical code")
        let switchingSession = Task { @MainActor in
          let result = try await browser.perform(["action": "act", "steps": [
            ["type": "down", "key": "ArrowRight"], ["type": "wait", "ms": 250],
            ["type": "up", "key": "ArrowRight"], ["type": "capture"],
          ]])
          return result["ok"] as? Bool == true
            && (result["capabilities"] as? [String: Any])?["displayed"] as? Bool == false
        }
        try await Task.sleep(for: .milliseconds(50))
        check(browser.isOperating, "operation is active before switching chat sessions")
        peek.setOwnerShown(false)
        let hidden = try await switchingSession.value
        check(hidden,
              "switching chat sessions preserves the in-flight browser operation")
        peek.setOwnerShown(true)
        var replies: [[String: Any]] = []
        browser.reply = { replies.append($0) }
        @MainActor func request(_ id: String, _ args: [String: Any], host: String? = nil)
          -> [String: Any]
        {
          [
            "type": "browser_requested", "host_id": host ?? browser.hostID, "request_id": id,
            "expires_ms": Date().timeIntervalSince1970 * 1000 + 30000, "arguments": args,
          ]
        }
        let call = request(
          "held",
          [
            "action": "act",
            "steps": [["type": "down", "key": "ArrowLeft"], ["type": "wait", "ms": 8000]],
          ])
        browser.receive(call)
        try await Task.sleep(for: .milliseconds(180))
        let frameBeforeClosing = peek.window?.frame
        peek.close()
        try await Task.sleep(for: .milliseconds(250))
        check(
          !browser.isOperating && replies.count == 1
            && (replies.first?["result"] as? [String: Any])?["ok"] as? Bool == false,
          "closing window cancels operation immediately")
        browser.show()
        try await Task.sleep(for: .milliseconds(100))
        check(peek.window?.frame == frameBeforeClosing, "reopening preserves the floating window placement")
        let released = try await browser.perform(["action": "evaluate", "expression": "[...held]"])
        check((released["value"] as? [String]) == [], "cancel releases held key")
        browser.receive(call)  // Same request id must never run again.
        browser.receive(
          request(
            "old", ["action": "evaluate", "expression": "x=-999"],
            host: String(repeating: "b", count: 32)))
        try await Task.sleep(for: .milliseconds(100))
        check(replies.count == 1, "history duplicate and stale host ignored")
        let afterReplay = try await browser.perform(["action": "evaluate", "expression": "x"])
        check(
          (afterReplay["value"] as? Double ?? -999) != -999, "stale request has no page side effect"
        )
        // Human input cancels held input, but the very next call needs no resume approval.
        browser.receive(request("human-interrupt", ["action": "act", "steps": [
          ["type": "down", "key": "ArrowLeft"], ["type": "wait", "ms": 8000],
        ]]))
        try await Task.sleep(for: .milliseconds(180))
        if let view = browser.pane?.hostedView, let panel = view.window {
          let point = view.convert(NSPoint(x: 120, y: 100), to: nil)
          let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                        timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1)!
          NSApp.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(180))
        let afterHuman = try await browser.perform(["action": "evaluate", "expression": "[...held]"])
        check(replies.count == 2 && (replies.last?["result"] as? [String: Any])?["ok"] as? Bool == false
                && (afterHuman["value"] as? [String]) == [],
              "human click interrupts and releases keys; next call works without a resume button")

        let firstTab = browser.selectedTabID!
        _ = try await browser.perform(["action": "evaluate", "expression": "window.tabMarker='first';document.cookie='browser_probe=shared;path=/'"])
        let second = try await browser.perform(["action": "new_tab", "url": url])
        let secondTab = second["tab_id"] as! String
        let secondPage = browser.pane
        check(secondTab != firstTab && browser.tabs.count == 2 && secondPage !== page,
              "new_tab retains the old page and selects a distinct live tab")
        let secondState = try await browser.perform(["action": "evaluate", "expression": "({marker:typeof tabMarker,cookie:document.cookie})"])
        let secondValue = secondState["value"] as? [String: Any] ?? [:]
        check(secondValue["marker"] as? String == "undefined"
                && (secondValue["cookie"] as? String)?.contains("browser_probe=shared") == true,
              "tabs isolate document state while sharing this session's cookies")
        let listed = try await browser.perform(["action": "tabs"])
        check((listed["tabs"] as? [[String: Any]])?.count == 2 && listed["attachments"] == nil,
              "tabs returns stable IDs without capturing or navigating")
        let firstAgain = try await browser.perform(["action": "evaluate", "tab_id": firstTab,
                                                    "expression": "({marker:tabMarker,input:document.querySelector('input').value})"])
        let firstValue = firstAgain["value"] as? [String: Any] ?? [:]
        check(browser.pane === page && firstValue["marker"] as? String == "first"
                && firstValue["input"] as? String == "测试 Chromium",
              "targeted calls switch tabs while preserving form and JavaScript state")
        do {
          _ = try await browser.perform(["action": "evaluate", "tab_id": "missing", "expression": "tabMarker='wrong'"])
          check(false, "stale tab ID is rejected before page side effects")
        } catch {
          let marker = try await browser.perform(["action": "evaluate", "expression": "tabMarker"])
          check(browser.selectedTabID == firstTab && marker["value"] as? String == "first",
                "stale tab ID is rejected before page side effects")
        }
        browser.receive(request("switch-held", ["action": "act", "steps": [
          ["type": "down", "key": "ArrowLeft"], ["type": "wait", "ms": 8000],
          ["type": "text", "text": "must-not-cross-tabs"],
        ]]))
        try await Task.sleep(for: .milliseconds(180))
        browser.selectTab(secondTab)
        try await Task.sleep(for: .milliseconds(180))
        let unaffected = try await browser.perform(["action": "evaluate", "expression": "document.querySelector('input').value"])
        let firstReleased = try await browser.perform(["action": "evaluate", "tab_id": firstTab, "expression": "[...held]"])
        check(replies.count == 3 && (replies.last?["result"] as? [String: Any])?["ok"] as? Bool == false
                && unaffected["value"] as? String == "" && (firstReleased["value"] as? [String]) == [],
              "UI tab switch interrupts pending steps and releases keys on the original page")
        _ = try await browser.perform(["action": "close_tab", "tab_id": secondTab])
        check(browser.tabs.count == 1 && browser.pane === page && secondPage?.hostedView?.window == nil,
              "closing a background tab retains the active page")
        _ = try await browser.perform(["action": "select_tab", "tab_id": firstTab])
        check(browser.selectedTabID == firstTab && browser.pane === page,
              "select_tab explicitly displays a retained tab without navigation")
        let third = try await browser.perform(["action": "new_tab"])
        check(browser.tabs.count == 2 && third["url"] as? String == WebAddress.blank,
              "new_tab without a URL creates an editable blank tab")
        _ = try await browser.perform(["action": "close_tab"])
        check(browser.pane === page && peek.pane === page, "closing the selected tab reveals its retained neighbor")
        browser.newTab(url: url)
        let popupTab = browser.selectedTabID!
        _ = try await browser.perform(["action": "observe"])
        check(browser.tabs.count == 2 && browser.pane?.currentURL == url,
              "UI new-tab path creates a usable Chromium page")
        _ = try await browser.perform(["action": "close_tab", "tab_id": popupTab])
        browser.interrupt()
        let continued = try await browser.perform(["action": "evaluate", "expression": "2+2"])
        check(continued["value"] as? Int == 4, "stop interrupts one operation without locking future calls")

        let other = AgentBrowser(session: "second")
        other.present = browser.present
        let firstSessionFrame = peek.window?.frame
        _ = try await other.perform(["action": "open", "url": url])
        check(
          other.pane !== page && other.pane?.profile != page?.profile,
          "sessions have separate page and profile")
        check(browser.pane?.hostedView?.window == nil, "another preview detaches the old session page")
        // A detached retained session must still accept CDP input and return images.
        let backgroundState = try await browser.perform(["action": "evaluate", "expression": "events.length"])
        let beforeEvents = backgroundState["value"] as? Int ?? -1
        let background = try await browser.perform(["action": "act", "steps": [["type": "press", "key": "ArrowRight"], ["type": "capture"]]])
        check((background["capabilities"] as? [String: Any])?["displayed"] as? Bool == false
              && !(background["attachments"] as? [[String: Any]] ?? []).isEmpty,
              "detached session captures a background Chromium surface")
        if let frame = (background["attachments"] as? [[String: Any]])?.first,
           let encoded = frame["base64"] as? String, let data = Data(base64Encoded: encoded) {
          try data.write(to: URL(fileURLWithPath: "\(output)/background.png"))
        }
        let afterBackground = try await browser.perform(["action": "evaluate", "expression": "({count:events.length,trusted:events.slice(-2).every(e=>e.trusted),held:[...held]})"])
        let backgroundValue = afterBackground["value"] as? [String: Any] ?? [:]
        check((backgroundValue["count"] as? Int ?? 0) >= beforeEvents + 2
              && backgroundValue["trusted"] as? Bool == true
              && (backgroundValue["held"] as? [String])?.isEmpty == true,
              "background operation uses real input dispatch and releases held keys")
        let unseen = AgentBrowser(session: "never-presented")
        unseen.present = { _ in false }
        defer { unseen.dispose() }
        let unseenOpen = try await unseen.perform(["action": "open", "url": url])
        check(unseenOpen["ok"] as? Bool == true
              && (unseenOpen["capabilities"] as? [String: Any])?["displayed"] as? Bool == false,
              "new session opens and captures without a displayed chat")
        if let frame = (unseenOpen["attachments"] as? [[String: Any]])?.first,
           let encoded = frame["base64"] as? String, let data = Data(base64Encoded: encoded) {
          try data.write(to: URL(fileURLWithPath: "\(output)/never-presented.png"))
        }
        other.dispose()
        browser.show()
        try await Task.sleep(for: .milliseconds(100))
        check(peek.window?.frame == firstSessionFrame, "switching browsers restores the owner's window placement")
        do {
          _ = try await browser.perform(["action": "evaluate", "expression": "new Promise(()=>{})"])
          check(false, "unresolved page promise times out")
        } catch { check(true, "unresolved page promise times out") }
        let recovery = try await browser.perform(["action": "evaluate", "expression": "2+2"])
        check(recovery["value"] as? Int == 4, "operation works after timeout")
        let errors = try await browser.perform(["action": "observe"])
        check(
          (errors["errors"] as? [[String: Any]])?.contains {
            ($0["message"] as? String)?.contains("fixture error") == true
          } == true, "startup console errors captured")
        peek.present(url: url, origin: .init(owner: "regular-preview"))
        check(peek.backdropWindow?.isVisible == true && peek.window?.isMovable == false,
              "ordinary link preview retains its backdrop and fixed layout")
        browser.show()
        try await Task.sleep(for: .milliseconds(100))
        check(peek.backdropWindow == nil && peek.pane === page,
              "returning from a link preview restores the same agent page without a backdrop")
        peek.close()
        let rapidReopen = try await browser.perform(["action": "select_tab", "tab_id": firstTab])
        check(rapidReopen["ok"] as? Bool == true && peek.pane === page,
              "reopening during fade-out does not cancel the new operation")
        let coverageURL = URL(string: url)!.deletingLastPathComponent().appendingPathComponent("browser_coverage_page.html").absoluteString
        _ = try await browser.perform(["action": "open", "url": coverageURL])
        func firstObservation(_ result: [String: Any]) -> [String: Any] {
          (result["frame_observations"] as? [[String: Any]])?.first ?? [:]
        }
        func saveCoverage(_ result: [String: Any], _ name: String) throws {
          guard let image = (result["attachments"] as? [[String: Any]])?.first,
                let encoded = image["base64"] as? String, let data = Data(base64Encoded: encoded) else { return }
          try data.write(to: URL(fileURLWithPath: "\(output)/coverage-\(name).png"))
          var metadata = result
          metadata.removeValue(forKey: "attachments")
          try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: "\(output)/coverage-\(name).json"))
        }
        let viewport = try await browser.perform(["action": "configure", "viewport": ["width": 560, "height": 362, "dpr": 2],
          "screenshot": ["targets": ["#scene", "#occluded"]]])
        let viewportObservation = firstObservation(viewport)
        check((viewportObservation["viewport"] as? [String: Any])?["width"] as? Int == 560 &&
              (viewportObservation["viewport"] as? [String: Any])?["height"] as? Int == 362,
              "CDP viewport configuration reports effective CSS dimensions")
        let targets = viewportObservation["targets"] as? [[String: Any]] ?? []
        check(targets.first?["geometric_coverage"] as? String == "partial", "viewport capture reports cropped canvas")
        check(targets.last?["occlusion"] as? String == "occluded_at_samples", "capture reports sampled overlay occlusion")
        try saveCoverage(viewport, "viewport")
        let whole = try await browser.perform(["action": "observe", "screenshot": ["scope": "page", "targets": ["#scene", "#clippedChild", "#scrollChild", "#embedded"]]])
        let wholeObservation = firstObservation(whole)
        let wholeTargets = wholeObservation["targets"] as? [[String: Any]] ?? []
        check(wholeObservation["document_coverage"] as? String == "complete" && wholeTargets.first?["geometric_coverage"] as? String == "complete",
              "whole-page capture includes the entire tall and wide document")
        check(wholeTargets.count == 4 && wholeTargets[1]["geometric_coverage"] as? String == "partial" && wholeTargets[2]["geometric_coverage"] as? String == "partial",
              "whole-page capture retains overflow and nested-scroll gaps")
        check(((wholeTargets.last?["embedded"] as? [String: Any])?["document_height"] as? Int ?? 0) > 844,
              "iframe content extent remains a separate observation")
        try saveCoverage(whole, "page")
        let element = try await browser.perform(["action": "observe", "screenshot": ["scope": "element", "selector": "#scene"]])
        let elementImage = ((element["attachments"] as? [[String: Any]])?.first?["base64"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSBitmapImageRep(data: $0) }
        check(elementImage?.pixelsWide == 1024 && elementImage?.pixelsHigh == 960,
              "element capture preserves its full 512x480 CSS extent at DPR 2")
        try saveCoverage(element, "element")
        let mobile = try await browser.perform(["action": "configure", "viewport": ["width": 390, "height": 844, "dpr": 2, "mobile": true, "touch": true],
          "screenshot": ["targets": ["#scene", "#touchpad"]]])
        check((mobile["viewport"] as? [String: Any])?["width"] as? Int == 390 &&
              (mobile["viewport"] as? [String: Any])?["height"] as? Int == 844,
              "mobile emulation uses the actual page without an injected iframe")
        try saveCoverage(mobile, "mobile")
        let visualViewport = (firstObservation(mobile)["viewport"] as? [String: Any])?["visual"] as? [String: Any] ?? [:]
        check((visualViewport["width"] as? NSNumber)?.doubleValue == 390 && (visualViewport["height"] as? NSNumber)?.doubleValue == 844 &&
              (visualViewport["scale"] as? NSNumber)?.doubleValue == 1,
              "mobile visual viewport has no inherited pinch scale or clipping")
        let mobileImage = ((mobile["attachments"] as? [[String: Any]])?.first?["base64"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSBitmapImageRep(data: $0) }
        let ground = mobileImage?.colorAt(x: 60, y: 620)?.usingColorSpace(.deviceRGB)
        let outside = mobileImage?.colorAt(x: 750, y: 620)?.usingColorSpace(.deviceRGB)
        check(mobileImage?.pixelsWide == 780 && mobileImage?.pixelsHigh == 1688 &&
              (ground?.redComponent ?? 0) > 0.9 && (ground?.greenComponent ?? 0) > 0.7 &&
              (ground?.redComponent ?? 0) - (ground?.blueComponent ?? 1) > 0.25 &&
              (ground?.greenComponent ?? 0) - (ground?.blueComponent ?? 1) > 0.25 &&
              abs((outside?.redComponent ?? 0) - (outside?.blueComponent ?? 1)) < 0.02,
              "mobile PNG contains the full canvas at the requested CSS scale and DPR")
        _ = try await browser.perform(["action": "act", "steps": [
          ["type": "touch_start", "touch_id": 0, "x": 30, "y": 610],
          ["type": "touch_start", "touch_id": 1, "x": 60, "y": 620],
          ["type": "touch_end", "touch_id": 0, "x": 30, "y": 610]]])
        let touch = try await browser.perform(["action": "evaluate", "expression": "({max:maxTouches,trusted:touchLog.every(e=>e.trusted),last:touchLog.at(-1).count})"])
        let touchValue = touch["value"] as? [String: Any] ?? [:]
        check(touchValue["max"] as? Int == 2 && touchValue["trusted"] as? Bool == true && touchValue["last"] as? Int == 0,
              "real CDP multitouch reaches the page and releases all contacts")
        _ = try await browser.perform(["action": "configure", "viewport": ["reset": true]])
        _ = try await browser.perform(["action": "close_tab"])
        // Closing finishes in AppKit's animation completion callback. Wait for
        // that state, including on a busy compositor, rather than one timer tick.
        let closeDeadline = Date().addingTimeInterval(2)
        while !(browser.tabs.isEmpty && peek.window == nil) && Date() < closeDeadline {
          try await Task.sleep(for: .milliseconds(20))
        }
        if !browser.tabs.isEmpty || peek.window != nil {
          print("  final close: tabs=\(browser.tabs.count), window=\(peek.window != nil), visible=\(peek.isVisible), animations=\(peek.animationsFinished)")
        }
        check(browser.tabs.isEmpty && peek.window == nil,
              "closing the final tab clears the page and hides the window")
        let reopened = try await browser.perform(["action": "new_tab", "url": url])
        check(browser.tabs.count == 1 && reopened["tab_id"] as? String != firstTab,
              "a fresh tab can be opened after the final tab closes")
        try JSONSerialization.data(
          withJSONObject: ["state": values, "timing": moved["frame_timing"] ?? [:]],
          options: [.prettyPrinted, .sortedKeys]
        ).write(to: URL(fileURLWithPath: "\(output)/runtime.json"))
      } catch {
        print("✗ \(error)")
        ok = false
      }
    }
    let deadline = Date().addingTimeInterval(100)
    while !done && Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return done && ok
  }
}
