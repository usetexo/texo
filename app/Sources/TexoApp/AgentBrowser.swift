import AppKit
import CEFBridge
import TexoCore
import SwiftUI

@MainActor
final class AgentBrowserTab: ObservableObject, Identifiable {
  let id = UUID().uuidString
  let pane: WebPane
  @Published var title = ""
  var installedObserver = false
  var viewportConfiguration: [String: Any]?
  init(pane: WebPane) { self.pane = pane }
}

/// Retained tabs belong to the session; WebPeek borrows the selected page.
@MainActor
final class AgentBrowser: ObservableObject {
  let session: String
  @Published private(set) var isOperating = false
  @Published private(set) var status = "Chromium · Agent 浏览器"
  @Published private(set) var tabs: [AgentBrowserTab] = []
  @Published private(set) var selectedTabID: String?
  var selectedTab: AgentBrowserTab? { tabs.first { $0.id == selectedTabID } }
  var pane: WebPane? { selectedTab?.pane }
  // Owned by the session so closing/reopening the floating window preserves placement.
  var windowFrame: NSRect?
  var present: ((AgentBrowser) -> Bool)?
  var reply: (([String: Any]) -> Void)?
  var dismiss: (() -> Void)?
  var hostID = ""
  @TaskLocal private static var operationToken: UUID?
  private var operationID: UUID?
  private var interruptedOperation: UUID?
  private var pendingCDP: [UUID: (Result<Data, Error>) -> Void] = [:]
  private var task: Task<Void, Never>?
  private var requestID: String?
  private var handled: [String: Double] = [:]
  private var heldKeys: [String: [String: Any]] = [:]
  private var heldButtons = Set<String>()
  private var heldTouches: [Int: [String: Any]] = [:]
  private var point = NSPoint.zero
  private var monitor: Any?
  private var backgroundWindow: NSWindow?
  private let profile = UUID().uuidString

  init(session: String) { self.session = session }
  func receive(_ event: [String: Any]) {
    guard event["host_id"] as? String == hostID,
      let id = event["request_id"] as? String
    else { return }
    if event["type"] as? String == "browser_finished" {
      if requestID == id { cancel() }
      return
    }
    let now = Date().timeIntervalSince1970 * 1000
    handled = handled.filter { $0.value > now }
    guard let deadline = event["expires_ms"] as? Double, deadline > now, deadline <= now + 31_000,
      handled[id] == nil, let arguments = event["arguments"] as? [String: Any]
    else { return }
    handled[id] = deadline
    guard task == nil else {
      reply?([
        "type": "browser_result", "host_id": hostID, "request_id": id,
        "result": ["ok": false, "error": "Another browser operation is running"],
      ])
      return
    }
    let host = hostID
    requestID = id
    task = Task { [weak self] in
      guard let self else { return }
      let watchdog = Task { [weak self] in
        try? await Task.sleep(
          for: .milliseconds(max(0, deadline - Date().timeIntervalSince1970 * 1000)))
        guard !Task.isCancelled, let self, requestID == id else { return }
        cancel()
      }
      defer { watchdog.cancel() }
      let result: [String: Any]
      do { result = try await perform(arguments) } catch {
        result = [
          "ok": false, "error": error.localizedDescription, "partial": true,
          "tabs": tabInfo(), "tab_id": selectedTabID ?? "",
        ]
      }
      releaseInputs()
      if requestID == id {
        task = nil
        requestID = nil
      }
      reply?(["type": "browser_result", "host_id": host, "request_id": id, "result": result])
    }
  }
  func cancel() {
    interruptedOperation = operationID
    task?.cancel()
    let pending = pendingCDP.values.map { $0 }
    pendingCDP.removeAll()
    pending.forEach { $0(.failure(CancellationError())) }
    releaseInputs()
  }
  func interrupt(_ reason: String = "已停止本次操作") {
    status = reason
    cancel()
  }
  func show() { _ = present?(self) }
  func dispose() {
    interrupt("浏览器已关闭")
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    tabs.forEach { $0.pane.discard() }
    tabs = []
    backgroundWindow?.contentView = nil
    backgroundWindow = nil
    selectedTabID = nil
  }
  private func checkOperation() throws {
    try Task.checkCancellation()
    guard let token = Self.operationToken, token == operationID, token != interruptedOperation else {
      throw failure("本次浏览器操作已被打断，请先观察当前页面再继续")
    }
  }
  private func check() throws {
    try checkOperation()
    guard pane?.chromiumView != nil else { throw failure("Chromium 页面不可用") }
  }
  /// Keep a real, sized native surface for CDP while the session is not presented.
  /// It never becomes key or visible. WebPeek can borrow the same view later.
  private func prepareBackgroundSurface() throws {
    guard let view = pane?.hostedView else { throw failure("尚未打开网页") }
    guard view.window == nil else { return }
    if backgroundWindow == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
                            styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.ignoresMouseEvents = true
      backgroundWindow = window
    }
    let size = view.bounds.width > 1 && view.bounds.height > 1 ? view.bounds.size : NSSize(width: 1024, height: 768)
    backgroundWindow?.setContentSize(size)
    view.removeFromSuperview()
    backgroundWindow?.contentView = view
    view.frame = NSRect(origin: .zero, size: size)
    view.layoutSubtreeIfNeeded()
  }
  var capabilities: [String: Any] {
    ["connected": !hostID.isEmpty, "executable": pane?.chromiumView?.hasBrowser == true,
     "displayable": present != nil, "displayed": pane?.hostedView?.window?.isVisible == true,
     "background_execution": true, "origin_guard": true, "state_sampling": true]
  }

  static func connectionMessage(hostID: String, supportedCapabilities: [String]) -> [String: Any] {
    var message: [String: Any] = ["type": "browser_host", "host_id": hostID, "enabled": true]
    var capabilities: [String: Any] = [:]
    if supportedCapabilities.contains("browser_background_v1") {
      capabilities = ["executable": true, "displayable": true, "background_execution": true]
    }
    if supportedCapabilities.contains("browser_origin_guard_v1") { capabilities["origin_guard"] = true }
    if !capabilities.isEmpty { message["capabilities"] = capabilities }
    return message
  }

  private func failure(_ message: String) -> NSError {
    NSError(domain: "AgentBrowser", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
  func tabInfo() -> [[String: Any]] {
    tabs.map { ["id": $0.id, "title": $0.title, "url": $0.pane.currentURL,
                "active": $0.id == selectedTabID] }
  }
  private func pageURL(_ raw: String) throws -> URL {
    guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          url.host != nil, url.user == nil, url.password == nil else {
      throw failure("请使用不含凭据的 HTTP(S) 页面地址；本机项目先启动开发服务器")
    }
    return url
  }
  @discardableResult private func createTab() throws -> AgentBrowserTab {
    guard WebEngine.ensureAgentChromium() else {
      throw failure("当前桌面包没有可用的 Chromium，请安装包含 Chromium 的 texo 版本")
    }
    let page = WebPane(sessionID: "agent-browser-\(session)-\(UUID().uuidString)",
                       url: WebAddress.blank, profile: profile, engine: WebEngine.automationEngine)
    let tab = AgentBrowserTab(pane: page)
    page.onTitle = { [weak tab] title in tab?.title = title ?? "" }
    page.onOpenNewWindow = { [weak self] url in self?.newTab(url: url) }
    tabs.append(tab)
    if monitor == nil {
      monitor = NSEvent.addLocalMonitorForEvents(matching: [
        .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel,
      ]) { [weak self] event in
        MainActor.assumeIsolated {
          if let self, self.isPageInteraction(event) { self.interrupt("已由你操作，当前动作已停止") }
        }
        return event
      }
    }
    return tab
  }
  func selectTab(_ id: String) {
    guard tabs.contains(where: { $0.id == id }) else { return }
    if selectedTabID != id { interrupt("已切换标签") }
    select(id)
    show()
  }
  private func select(_ id: String) {
    guard selectedTabID != id else { return }
    releaseInputs()
    selectedTabID = id
    point = .zero
  }
  func newTab(url: String? = nil) {
    do {
      if let url { _ = try pageURL(url) }
      interrupt("已新建标签")
      let tab = try createTab()
      select(tab.id)
      show()
      if let url { tab.pane.load(url) }
    } catch { status = error.localizedDescription }
  }
  func closeTab(_ id: String) {
    guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
    if selectedTabID == id { interrupt("已关闭标签") }
    removeTab(at: index)
  }
  private func removeTab(at index: Int) {
    let tab = tabs[index]
    let active = tab.id == selectedTabID
    if active { releaseInputs() }
    tabs.remove(at: index)
    if active {
      selectedTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
      point = .zero
      if tabs.isEmpty { dismiss?() } else { show() }
    }
    tab.pane.discard()
  }
  func isPageInteraction(_ event: NSEvent) -> Bool {
    guard let view = pane?.hostedView, let window = view.window, event.window === window else { return false }
    if event.type == .keyDown {
      guard let responder = window.firstResponder as? NSView else { return false }
      return responder === view || responder.isDescendant(of: view)
    }
    return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
  }
  private func ready() async throws {
    let deadline = Date().addingTimeInterval(12)
    while pane?.chromiumView?.hasBrowser != true || pane?.chromiumView?.isLoading == true {
      try check()
      if Date() > deadline { throw failure("页面加载超时，请检查当前页面，不要自动重放操作") }
      try await Task.sleep(for: .milliseconds(25))
    }
    try check()
  }
  private func cdp(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
    try checkOperation()
    guard let view = pane?.chromiumView, view.hasBrowser else { throw failure("Chromium 页面不可用") }
    let result: Data = try await withCheckedThrowingContinuation { continuation in
      let id = UUID()
      pendingCDP[id] = { continuation.resume(with: $0) }
      view.executeDevToolsMethod(method, params: params) { [weak self] value, error in
        guard let complete = self?.pendingCDP.removeValue(forKey: id) else { return }
        if let error {
          complete(.failure(error))
        } else {
          complete(
            Result { try JSONSerialization.data(withJSONObject: value as? [String: Any] ?? [:]) })
        }
      }
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(5))
        guard let self, let complete = pendingCDP.removeValue(forKey: id) else { return }
        releaseInputs()
        complete(.failure(failure("Chromium 响应超时，操作可能已部分执行，请先观察当前状态")))
      }
    }
    try checkOperation()
    return (try JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
  }
  private func evaluate(_ expression: String) async throws -> Any {
    let response = try await cdp(
      "Runtime.evaluate", ["expression": expression, "returnByValue": true, "awaitPromise": true])
    if let error = response["exceptionDetails"] { throw failure("JavaScript 执行失败：\(error)") }
    return (response["result"] as? [String: Any])?["value"] ?? NSNull()
  }
  private func observation(_ options: [String: Any]) async throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: options, options: [.sortedKeys])
    let value = try await evaluate("(\(BrowserObservation.script))(\(String(decoding: data, as: UTF8.self)))")
    guard let result = value as? [String: Any] else { throw failure("截图几何信息不可用") }
    return result
  }
  private func capture(_ index: Int, options: [String: Any]) async throws -> ([String: Any], [String: Any]) {
    try check()
    var metadata = try await observation(options)
    let scope = options["scope"] as? String ?? "viewport"
    guard ["viewport", "page", "element"].contains(scope),
          let clip = metadata["capture_rect"] as? [String: Double],
          let width = clip["width"], let height = clip["height"],
          let viewport = metadata["viewport"] as? [String: Any],
          let dpr = (viewport["dpr"] as? NSNumber)?.doubleValue,
          width > 0, height > 0, width <= 8192, height <= 8192,
          width * height * dpr * dpr <= 33_554_432 else {
      throw failure("截图范围过大或无效；请指定元素或分段观察，不会自动裁切或缩小")
    }
    var parameters: [String: Any] = ["format": "png", "captureBeyondViewport": scope != "viewport"]
    if scope != "viewport" { parameters["clip"] = clip.merging(["scale": 1]) { _, new in new } }
    metadata["capture_start_ms"] = Date().timeIntervalSince1970 * 1000
    let value = try await cdp(
      "Page.captureScreenshot", parameters)
    metadata["capture_end_ms"] = Date().timeIntervalSince1970 * 1000
    let after = try await observation(options)
    metadata["geometry_changed"] = !NSDictionary(dictionary: metadata["viewport"] as? [String: Any] ?? [:])
      .isEqual(to: after["viewport"] as? [String: Any] ?? [:]) ||
      !NSArray(array: metadata["targets"] as? [Any] ?? [])
        .isEqual(to: after["targets"] as? [Any] ?? []) ||
      !NSDictionary(dictionary: metadata["capture_rect"] as? [String: Any] ?? [:])
        .isEqual(to: after["capture_rect"] as? [String: Any] ?? [:]) ||
      metadata["url"] as? String != after["url"] as? String
    guard let data = value["data"] as? String, data.utf8.count <= 8 * 1024 * 1024 else {
      throw failure("截图超过 6 MiB，请指定较小元素或分段观察")
    }
    return (["name": "browser-\(index).png", "mime": "image/png", "base64": data], metadata)
  }
  private func configureViewport(_ value: [String: Any]) async throws {
    releaseInputs()
    if value["reset"] as? Bool == true {
      _ = try await cdp("Emulation.clearDeviceMetricsOverride")
      _ = try await cdp("Emulation.resetPageScaleFactor")
      _ = try await cdp("Emulation.setTouchEmulationEnabled", ["enabled": false])
      selectedTab?.viewportConfiguration = nil
      return
    }
    guard let width = value["width"] as? Int, let height = value["height"] as? Int,
          (320...4096).contains(width), (240...4096).contains(height) else { throw failure("视口需要合法 width/height") }
    let dpr = (value["dpr"] as? NSNumber)?.doubleValue ?? 1
    guard dpr.isFinite, (0.5...3).contains(dpr) else { throw failure("无效 DPR") }
    let pageScale = (value["page_scale"] as? NSNumber)?.doubleValue ?? 1
    guard pageScale.isFinite, (0.25...4).contains(pageScale) else { throw failure("无效页面缩放") }
    let touch = value["touch"] as? Bool ?? false
    _ = try await cdp("Emulation.setDeviceMetricsOverride", ["width": width, "height": height,
      "deviceScaleFactor": dpr, "mobile": value["mobile"] as? Bool ?? false,
      "screenWidth": width, "screenHeight": height, "scale": 1])
    _ = try await cdp("Emulation.resetPageScaleFactor")
    _ = try await cdp("Emulation.setTouchEmulationEnabled", ["enabled": touch, "maxTouchPoints": 10])
    selectedTab?.viewportConfiguration = value
    _ = try await evaluate("new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(true))))")
    // Reset-to-initial alone can retain a previous desktop fit scale in mobile mode.
    _ = try await cdp("Emulation.setPageScaleFactor", ["pageScaleFactor": pageScale])
    _ = try await evaluate("new Promise(r=>requestAnimationFrame(()=>r(true)))")
  }
  private func info() async throws -> [String: Any] {
    let value = try await evaluate(
      "({url:location.href,title:document.title,viewport:{width:innerWidth,height:innerHeight,dpr:devicePixelRatio},text:(document.body?.innerText||'').slice(0,6000),errors:(window.__ctxBrowserObservation?.errors||[]).slice(-20)})"
    )
    return value as? [String: Any] ?? [:]
  }
  func perform(_ args: [String: Any]) async throws -> [String: Any] {
    try Task.checkCancellation()
    guard operationID == nil else { throw failure("另一个浏览器操作正在结束，请稍后观察当前状态") }
    let token = UUID()
    operationID = token
    interruptedOperation = nil
    isOperating = true
    status = "Agent 正在操作"
    defer {
      releaseInputs()
      operationID = nil
      isOperating = false
      if interruptedOperation != token { status = "Chromium · Agent 浏览器" }
    }
    return try await Self.$operationToken.withValue(token) {
      var result = try await execute(args)
      if let expected = args["expected_origin"] as? String {
        guard try await evaluate("location.origin") as? String == expected else { throw failure("页面来源已改变，请重新观察标签") }
      }
      result["capabilities"] = capabilities
      result["tabs"] = tabInfo()
      result["tab_id"] = selectedTabID ?? ""
      return result
    }
  }
  private func execute(_ args: [String: Any]) async throws -> [String: Any] {
    let action = args["action"] as? String ?? ""
    guard ["open", "new_tab", "tabs", "select_tab", "close_tab", "observe", "act", "evaluate", "configure", "close"].contains(action) else {
      throw failure("未知浏览器动作")
    }
    if action == "tabs" { return ["ok": true] }
    if action == "close" {
      dismiss?()
      return ["ok": true, "hidden": true]
    }
    let raw = args["url"] as? String
    if action == "open" || action == "new_tab", let raw { _ = try pageURL(raw) }
    if action == "open", raw == nil { throw failure("open 需要页面地址") }
    if let id = args["tab_id"] as? String {
      guard tabs.contains(where: { $0.id == id }) else { throw failure("标签已关闭或不存在，请先用 tabs 查看当前标签") }
      if action == "new_tab" { throw failure("new_tab 不接受 tab_id") }
      if action != "close_tab" { select(id) }
    } else if action == "select_tab" { throw failure("select_tab 需要 tab_id") }
    if action == "close_tab" {
      guard let id = args["tab_id"] as? String ?? selectedTabID,
            let index = tabs.firstIndex(where: { $0.id == id }) else { throw failure("没有可关闭的标签") }
      removeTab(at: index)
      return ["ok": true]
    }
    if action == "new_tab" || (action == "open" && pane == nil) {
      let tab = try createTab()
      select(tab.id)
    }
    if action == "open" || action == "new_tab" || action == "select_tab" || args["tab_id"] != nil {
      guard pane != nil else { throw failure("尚未打开网页") }
      _ = present?(self)
      try await Task.sleep(for: .milliseconds(100))
    }
    // A tab selected by the UI is attached by SwiftUI on the next layout turn.
    // Give that pending attachment the same settling time as a tool-selected tab.
    if pane?.hostedView?.window == nil { try await Task.sleep(for: .milliseconds(100)) }
    try prepareBackgroundSurface()
    try await ready()
    if let expected = args["expected_origin"] as? String {
      guard try await evaluate("location.origin") as? String == expected else { throw failure("页面来源已改变，请重新观察标签") }
    }
    // Each Chromium page owns its own document observer.
    if let tab = selectedTab, !tab.installedObserver {
      _ = try await cdp("Page.addScriptToEvaluateOnNewDocument", ["source": Self.observer])
      _ = try await evaluate(Self.observer)
      tab.installedObserver = true
    }
    if (action == "open" || action == "new_tab"), let raw {
      let marker = UUID().uuidString
      _ = try await evaluate("window.__ctxNavigationMarker='\(marker)'")
      let navigation = try await cdp("Page.navigate", ["url": raw])
      if let error = navigation["errorText"] as? String { throw failure(error) }
      let deadline = Date().addingTimeInterval(12)
      while true {
        try check()
        let loaded = try? await evaluate(
          "document.readyState==='complete' && (\(navigation["loaderId"] == nil ? "true" : "window.__ctxNavigationMarker!=='\(marker)'") )"
        )
        if loaded as? Bool == true { break }
        if Date() > deadline { throw failure("页面加载超时，请观察当前页面") }
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    if action == "configure" {
      guard let viewport = args["viewport"] as? [String: Any] else { throw failure("configure 需要 viewport") }
      try await configureViewport(viewport)
    }
    if action == "evaluate" {
      guard let expression = args["expression"] as? String, expression.utf8.count <= 16000 else {
        throw failure("缺少有界 JavaScript 表达式")
      }
      let value = try await evaluate(expression)
      guard
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]).count < 127
          * 1024
      else {
        throw failure("页面状态超过 127 KiB，请返回更小的摘要")
      }
      return ["ok": true, "value": value, "scope": "current live page"]
    }
    var frames: [[String: Any]] = []
    var observations: [[String: Any]] = []
    let screenshot = args["screenshot"] as? [String: Any] ?? [:]
    var frameTimes: [Double] = []
    var stepTimes: [[String: Any]] = []
    var stateSamples: [[String: Any]] = []
    var needsFinalCapture = true
    let started = ProcessInfo.processInfo.systemUptime
    if action == "act" {
      let steps = try validateSteps(args["steps"])
      let tracePage = pane?.chromiumView
      _ = try await evaluate(
        "(()=>{if(window.__ctxBrowserFrameTrace)window.__ctxBrowserFrameTrace.active=false;const o=window.__ctxBrowserFrameTrace={times:[],start:performance.now(),active:true};requestAnimationFrame(function sample(t){if(o.active&&o.times.length<1000){o.times.push(t);requestAnimationFrame(sample)}})})()"
      )
      defer {
        releaseInputs()
        tracePage?.executeDevToolsMethod(
          "Runtime.evaluate",
          params: [
            "expression":
              "if(window.__ctxBrowserFrameTrace)window.__ctxBrowserFrameTrace.active=false"
          ], completion: nil)
      }
      for step in steps {
        try check()
        let start = (ProcessInfo.processInfo.systemUptime - started) * 1000
        switch step["type"] as? String {
        case "text": _ = try await cdp("Input.insertText", ["text": step["text"] as! String])
        case "wait": try await Task.sleep(for: .milliseconds(step["ms"] as? Int ?? 0))
        case "sample":
          let read = step["expression"] as! String
          let until = step["until"] as? String ?? "true"
          let options = String(data: try JSONSerialization.data(withJSONObject: step), encoding: .utf8)!
          let sampled = try await evaluate("(\(Self.sampling))(async()=>(\(read)),async()=>(\(until)),\(options))")
          stateSamples.append(["step_index": stepTimes.count, "start_ms": start, "result": sampled])
        case "capture":
          let (image, metadata) = try await capture(frames.count, options: screenshot)
          frames.append(image)
          observations.append(metadata)
          frameTimes.append(Date().timeIntervalSince1970 * 1000)
        case "down", "up", "press":
          let key = step["key"] as! String
          if step["type"] as? String == "up" {
            try await keyEvent(key, down: false)
          } else {
            try await keyEvent(key, down: true)
            if step["type"] as? String == "press" { try await keyEvent(key, down: false) }
          }
        case "move", "mouse_down", "mouse_up", "wheel": try await mouseEvent(step)
        case "touch_start", "touch_move", "touch_end": try await touchEvent(step)
        default: throw failure("未知操作")
        }
        stepTimes.append([
          "type": step["type"] ?? "", "start_ms": start,
          "end_ms": (ProcessInfo.processInfo.systemUptime - started) * 1000,
        ])
      }
      // Reuse an explicit final observation. Releasing held input can change
      // the page after that observation, so preserve the post-release capture.
      needsFinalCapture = steps.last?["type"] as? String != "capture"
        || !heldKeys.isEmpty || !heldButtons.isEmpty || !heldTouches.isEmpty
      releaseInputs()
    } else if !["open", "new_tab", "select_tab", "observe", "configure"].contains(action) {
      throw failure("未知浏览器动作")
    }
    if needsFinalCapture && frames.count < 4 {
      let (image, metadata) = try await capture(frames.count, options: screenshot)
      frames.append(image)
      observations.append(metadata)
      frameTimes.append(Date().timeIntervalSince1970 * 1000)
    }
    var result = try await info()
    if action == "act" {
      result["step_times_ms"] = stepTimes
      result["frame_timing"] = try await evaluate(
        "(()=>{const o=window.__ctxBrowserFrameTrace;if(!o)return null;o.active=false;const d=o.times.slice(1).map((t,i)=>t-o.times[i]);const s=[...d].sort((a,b)=>a-b);return {clock:'requestAnimationFrame',count:d.length,intervals_ms:d,max_ms:s.at(-1)||0,p95_ms:s[Math.floor(s.length*.95)]||0}})()"
      )
    }
    result["ok"] = true
    result["engine"] = "chromium"
    guard
      frames.reduce(0, { $0 + (($1["base64"] as? String)?.utf8.count ?? 0) }) <= 16 * 1024 * 1024
    else {
      throw failure("截图总量超过 12 MiB；操作可能已执行，请减少截图或缩小窗口后观察，不要重放输入")
    }
    result["attachments"] = frames
    result["capture_times_ms"] = frameTimes
    result["frame_observations"] = observations
    result["state_samples"] = stateSamples
    result["viewport_configuration"] = selectedTab?.viewportConfiguration ?? [:]
    result["input_source"] = "cdp; evaluate expressions may dispatch synthetic events; emulation is not a physical device"
    return result
  }
  private func validateSteps(_ value: Any?) throws -> [[String: Any]] {
    guard let steps = value as? [[String: Any]], !steps.isEmpty, steps.count <= 40 else {
      throw failure("act 需要 1–40 个步骤")
    }
    var wait = 0
    var captures = 0
    for step in steps {
      switch step["type"] as? String {
      case "down", "up", "press":
        guard let key = step["key"] as? String, Self.key(key) != nil else {
          throw failure("不支持的按键")
        }
      case "text":
        guard let text = step["text"] as? String, text.utf8.count <= 8000 else {
          throw failure("文本过长")
        }
      case "wait":
        guard let ms = step["ms"] as? Int, ms >= 0, ms <= 10000 else { throw failure("无效等待时间") }
        wait += ms
      case "sample":
        guard let expression = step["expression"] as? String, !expression.isEmpty, expression.utf8.count <= 4000,
              step["until"] == nil || ((step["until"] as? String).map { !$0.isEmpty && $0.utf8.count <= 4000 } ?? false),
              (0...5000).contains(step["deadline_ms"] as? Int ?? (step["until"] == nil ? 0 : 1000)),
              (16...500).contains(step["interval_ms"] as? Int ?? 50),
              (1...64).contains(step["max_samples"] as? Int ?? 32) else { throw failure("无效状态采样参数") }
        wait += step["deadline_ms"] as? Int ?? (step["until"] == nil ? 0 : 1000)
      case "capture": captures += 1
      case "touch_start", "touch_move", "touch_end":
        guard let x = (step["x"] as? NSNumber)?.doubleValue,
              let y = (step["y"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, x >= 0, y >= 0, x < 10000, y < 10000,
              (0...9).contains(step["touch_id"] as? Int ?? 0) else { throw failure("无效触摸坐标或编号") }
      case "move", "wheel":
        guard let x = (step["x"] as? NSNumber)?.doubleValue,
          let y = (step["y"] as? NSNumber)?.doubleValue, x.isFinite, y.isFinite, abs(x) < 10000,
          abs(y) < 10000
        else { throw failure("无效坐标") }
      case "mouse_down", "mouse_up":
        guard ["left", "right", "middle"].contains(step["button"] as? String ?? "left") else {
          throw failure("无效鼠标键")
        }
        if step["x"] != nil || step["y"] != nil {
          guard let x = (step["x"] as? NSNumber)?.doubleValue,
            let y = (step["y"] as? NSNumber)?.doubleValue, x.isFinite, y.isFinite, abs(x) < 10000,
            abs(y) < 10000
          else { throw failure("无效坐标") }
        }
      default: throw failure("未知输入步骤")
      }
    }
    guard wait <= 10000, captures <= 4 else { throw failure("一次操作最多等待 10 秒、截取 4 帧") }
    return steps
  }
  static func key(_ raw: String) -> [String: Any]? {
    let special: [String: (String, Int)] = [
      "ArrowLeft": ("ArrowLeft", 37), "ArrowUp": ("ArrowUp", 38), "ArrowRight": ("ArrowRight", 39),
      "ArrowDown": ("ArrowDown", 40), "Enter": ("Enter", 13), "Space": (" ", 32),
      "Escape": ("Escape", 27), "Tab": ("Tab", 9), "Backspace": ("Backspace", 8),
      "Shift": ("Shift", 16), "Control": ("Control", 17), "Alt": ("Alt", 18), "Meta": ("Meta", 91),
    ]
    if let (key, code) = special[raw] {
      let physical =
        ["Shift": "ShiftLeft", "Control": "ControlLeft", "Alt": "AltLeft", "Meta": "MetaLeft"][raw]
        ?? raw
      return ["key": key, "code": physical, "windowsVirtualKeyCode": code]
    }
    guard raw.utf8.count == 1, let scalar = raw.uppercased().unicodeScalars.first, scalar.isASCII,
      CharacterSet.alphanumerics.contains(scalar)
    else { return nil }
    return [
      "key": raw, "code": (scalar.value >= 65 ? "Key" : "Digit") + raw.uppercased(),
      "windowsVirtualKeyCode": Int(scalar.value),
    ]
  }
  private func keyEvent(_ key: String, down: Bool) async throws {
    guard var params = Self.key(key) else { throw failure("不支持的按键") }
    params["type"] = down ? "keyDown" : "keyUp"
    params["autoRepeat"] = down && heldKeys[key] != nil
    if down { heldKeys[key] = params }
    let flags = modifierFlags(excluding: down ? nil : key)
    params["modifiers"] = flags
    if down, flags & 7 == 0 {
      if key.count == 1 {
        params["text"] = flags & 8 != 0 ? key.uppercased() : key
      } else if key == "Space" {
        params["text"] = " "
      } else if key == "Enter" {
        params["text"] = "\r"
      }
    }
    _ = try await cdp("Input.dispatchKeyEvent", params)
    if !down { heldKeys.removeValue(forKey: key) }
  }
  private var modifiers: Int { modifierFlags(excluding: nil) }
  private func modifierFlags(excluding key: String?) -> Int {
    [("Alt", 1), ("Control", 2), ("Meta", 4), ("Shift", 8)].reduce(0) {
      $0 | (heldKeys[$1.0] != nil && $1.0 != key ? $1.1 : 0)
    }
  }
  private func mouseEvent(_ step: [String: Any]) async throws {
    let type = step["type"] as! String
    if let x = (step["x"] as? NSNumber)?.doubleValue, let y = (step["y"] as? NSNumber)?.doubleValue,
      type != "wheel"
    {
      point = NSPoint(x: x, y: y)
    }
    let button = step["button"] as? String ?? "left"
    var params: [String: Any] = ["x": point.x, "y": point.y, "modifiers": modifiers]
    switch type {
    case "move":
      params["type"] = "mouseMoved"
      params["button"] = heldButtons.sorted().first ?? "none"
    case "wheel":
      params["type"] = "mouseWheel"
      params["deltaX"] = step["x"]
      params["deltaY"] = step["y"]
    case "mouse_down":
      params["type"] = "mousePressed"
      params["button"] = button
      params["clickCount"] = 1
      heldButtons.insert(button)
    default:
      params["type"] = "mouseReleased"
      params["button"] = button
      params["clickCount"] = 1
    }
    let active = type == "mouse_up" ? heldButtons.subtracting([button]) : heldButtons
    params["buttons"] = [("left", 1), ("right", 2), ("middle", 4)].reduce(0) {
      $0 | (active.contains($1.0) ? $1.1 : 0)
    }
    _ = try await cdp("Input.dispatchMouseEvent", params)
    if type == "mouse_up" { heldButtons.remove(button) }
  }
  private func releaseInputs() {
    guard let view = pane?.chromiumView else {
      heldKeys = [:]
      heldButtons = []
      heldTouches = [:]
      return
    }
    for var params in heldKeys.values {
      params["type"] = "keyUp"
      view.executeDevToolsMethod("Input.dispatchKeyEvent", params: params, completion: nil)
    }
    for button in heldButtons {
      view.executeDevToolsMethod(
        "Input.dispatchMouseEvent",
        params: [
          "type": "mouseReleased", "x": point.x, "y": point.y, "button": button, "clickCount": 1,
        ], completion: nil)
    }
    if !heldTouches.isEmpty {
      view.executeDevToolsMethod("Input.dispatchTouchEvent", params: ["type": "touchCancel", "touchPoints": []], completion: nil)
    }
    heldTouches = [:]
    heldKeys = [:]
    heldButtons = []
  }
  private func touchEvent(_ step: [String: Any]) async throws {
    guard selectedTab?.viewportConfiguration?["touch"] as? Bool == true else { throw failure("请先 configure touch=true") }
    let id = step["touch_id"] as? Int ?? 0
    let kind = step["type"] as? String ?? ""
    if kind == "touch_start" {
      guard heldTouches[id] == nil else { throw failure("触摸编号已按下") }
    } else if heldTouches[id] == nil { throw failure("触摸编号尚未按下") }
    if kind == "touch_end" { heldTouches.removeValue(forKey: id) }
    else { heldTouches[id] = ["id": id, "x": step["x"]!, "y": step["y"]!] }
    _ = try await cdp("Input.dispatchTouchEvent", [
      "type": kind == "touch_start" ? "touchStart" : kind == "touch_move" ? "touchMove" : "touchEnd",
      "touchPoints": heldTouches.keys.sorted().compactMap { heldTouches[$0] }])
  }
  private static let sampling = #"""
async (read, until, options) => {
  const begin=performance.now(), samples=[];let bytes=0;
  const deadline=options.deadline_ms??(options.until?1000:0), interval=options.interval_ms??50, max=options.max_samples??32;
  for(let i=0;i<max;i++) {
    let timer;
    let observation;
    try {
      observation=await Promise.race([
        Promise.resolve().then(async()=>({value:await read(),met:options.until?!!(await until()):true})),
        new Promise(resolve=>{timer=setTimeout(()=>resolve({expired:true}),Math.max(0,(deadline||1000)-(performance.now()-begin)))})
      ]);
    } catch(error) {
      return {samples,termination:'probe_error',condition_met:false,error:String(error).slice(0,200),clock:'performance.now',source:'page_javascript'};
    } finally {clearTimeout(timer);}
    if(observation.expired) return {samples,termination:'deadline',condition_met:false,late_probe_possible:true,clock:'performance.now',source:'page_javascript'};
    const {value,met}=observation,time=performance.now()-begin;
    const encoded=JSON.stringify(value??null);
    if(encoded.length>2048 || bytes+encoded.length>8192) return {samples,termination:'size_limit',condition_met:false,clock:'performance.now',source:'page_javascript'};
    bytes+=encoded.length;samples.push({elapsed_ms:time,value:value??null});
    if(met) return {samples,termination:options.until?'condition':'sampled',condition_met:true,clock:'performance.now',source:'page_javascript'};
    if(time>=deadline) return {samples,termination:'deadline',condition_met:false,clock:'performance.now',source:'page_javascript'};
    await new Promise(r=>setTimeout(r,Math.min(interval,Math.max(0,deadline-time))));
  }
  return {samples,termination:'sample_limit',condition_met:false,clock:'performance.now',source:'page_javascript'};
}
"""#
  private static let observer = """
    (()=>{if(window.__ctxBrowserObservation)return;const o=window.__ctxBrowserObservation={errors:[]};const record=m=>{o.errors.push({t:performance.now(),message:String(m).slice(0,1500)});if(o.errors.length>30)o.errors.shift()};addEventListener('error',e=>record(e.message||('resource failed: '+(e.target.src||e.target.href||e.target.tagName))),true);addEventListener('unhandledrejection',e=>record(e.reason));const old=console.error;console.error=function(...a){record(a.join(' '));return old.apply(this,a)}})();
    """
}

struct AgentBrowserControls: View {
  @ObservedObject var browser: AgentBrowser
  @ObservedObject var pane: WebPane
  var onExpand: () -> Void
  var onCopy: () -> Void
  var onClose: () -> Void
  var body: some View {
    VStack(spacing: DesignTokens.Space.tight) {
      HStack(spacing: DesignTokens.Space.small) {
        FloatingWindowDragHandle().frame(width: 18, height: 24)
          .overlay(Image(systemName: "line.3.horizontal").font(.caption).allowsHitTesting(false))
          .help("Drag Window")
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 4) {
            ForEach(browser.tabs) { tab in
              AgentBrowserTabButton(tab: tab, browser: browser)
            }
          }
        }
        Button { browser.newTab() } label: { Image(systemName: "plus") }.help(L10n.tr("New tab"))
        Button { browser.interrupt() } label: { Image(systemName: "stop.fill") }
          .disabled(!browser.isOperating).help(L10n.tr("Stop this operation"))
        Button(action: onExpand) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
          .help("Zoom or Restore Window")
        Button(action: onClose) { Image(systemName: "xmark") }.help(L10n.tr("Hide browser"))
      }
      .buttonStyle(.plain)
      HStack(spacing: DesignTokens.Space.small) {
        TextField("Enter URL", text: $pane.address)
          .textFieldStyle(.plain).font(.caption)
          .onSubmit {
            browser.interrupt(L10n.tr("Opened URL"))
            pane.load(pane.address)
          }
        Button(action: onCopy) { Image(systemName: "link") }.buttonStyle(.plain).help("Copy Link")
      }
    }
    .padding(.horizontal, DesignTokens.Space.treeIndent).padding(.vertical, DesignTokens.Space.tight)
    .background(AppTheme.canvas)
  }
}

private struct AgentBrowserTabButton: View {
  @ObservedObject var tab: AgentBrowserTab
  @ObservedObject var browser: AgentBrowser
  @ObservedObject var pane: WebPane
  init(tab: AgentBrowserTab, browser: AgentBrowser) {
    self.tab = tab
    self.browser = browser
    self.pane = tab.pane
  }
  var body: some View {
    HStack(spacing: DesignTokens.Space.tight) {
      Button { browser.selectTab(tab.id) } label: {
        Text(L10n.tr(tab.title.isEmpty ? (URL(string: pane.currentURL)?.host ?? "New Tag") : tab.title))
          .lineLimit(1).frame(minWidth: 40, maxWidth: 120, alignment: .leading)
      }
      Button { browser.closeTab(tab.id) } label: {
        Image(systemName: "xmark").font(.system(size: MacIcon.small))
      }.help(L10n.tr("Close tab"))
    }
    .font(.caption).padding(.horizontal, DesignTokens.Space.small).padding(.vertical, DesignTokens.Space.tight)
    .background(browser.selectedTabID == tab.id ? AppTheme.chip : .clear,
                in: RoundedRectangle(cornerRadius: MacRadius.small))
  }
}

/// A dedicated drag area keeps native window dragging out of the webpage's input stream.
struct FloatingWindowDragHandle: NSViewRepresentable {
  final class Handle: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
  }
  func makeNSView(context: NSViewRepresentableContext<Self>) -> Handle { Handle() }
  func updateNSView(_ nsView: Handle, context: NSViewRepresentableContext<Self>) {}
}
