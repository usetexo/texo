import AppKit
import TexoCore
import CryptoKit
import Foundation

/// Opt-in observation of the unchanged tool component in NativeVisualProbe's
/// actual RootView. No substitute text view, application activation, or window
/// ordering is permitted. A model string/AX value alone is not selection proof.
enum NativeToolExpansionProbe {
    @MainActor
    static func run(host: NSView, window: NSWindow, stream: AgentStreamModel,
                    expected: [String: Any], output: String,
                    sourceIsCurrent: () -> Bool) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        var result: [String: Any] = ["kind": "production-native-root-tool-expansion",
            "ok": false, "completeComparisonEligible": false, "physicalPaintMeasured": false,
            "systemClipboardUsed": false, "substituteTextViewCreated": false]
        var checks: [String] = []
        func elapsed(_ start: Double) -> Double { (ProcessInfo.processInfo.systemUptime - start) * 1000 }
        func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        func require(_ value: Bool, _ name: String) throws {
            guard value else { throw NSError(domain: "NativeToolExpansionProbe", code: 1,
                                             userInfo: [NSLocalizedDescriptionKey: name]) }
            checks.append(name)
        }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func safe() -> Bool {
            sourceIsCurrent() && !window.isVisible && !window.isKeyWindow && !window.isMainWindow
                && NSApplication.shared.keyWindow == nil && NSApplication.shared.mainWindow == nil
                && NSApplication.shared.windows.allSatisfy { !$0.isVisible && !$0.isKeyWindow && !$0.isMainWindow }
                && NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }
        }
        func transcript() -> TranscriptTableScrollView? {
            views(host).compactMap { $0 as? TranscriptTableScrollView }
                .first { $0.transcript?.isBound(to: stream) == true }
        }
        func save(_ error: String? = nil) -> Bool {
            result["error"] = error.map { $0 as Any } ?? NSNull()
            result["checks"] = checks
            result["elapsedMS"] = elapsed(started)
            result["window"] = ["frame": NSStringFromRect(window.frame), "hostBounds": NSStringFromRect(host.bounds),
                "visible": window.isVisible, "key": window.isKeyWindow, "main": window.isMainWindow]
            do {
                try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                    .write(to: URL(fileURLWithPath: output + "/native-tool-expansion.json"), options: .atomic)
            } catch { print("FAIL native tool expansion receipt: \(error)"); return false }
            return result["ok"] as? Bool == true
        }
        do {
            try require(ProcessInfo.processInfo.environment["TEXO_PROBE"] == "nativevisual"
                && ProcessInfo.processInfo.environment["TEXO_VISUAL_TOOL_PROFILE"] == "1", "explicit nativevisual tool profile")
            try require(Paths.root() == output + "/.texo-probe-home" && safe(), "original hidden root and source identity")
            let calls = stream.snapshots.flatMap { row -> [(UInt64, TranscriptRowSnapshot.ToolCall)] in
                guard case .tools(let group) = row.kind else { return [] }
                return group.entries.compactMap { if case .call(let call) = $0 { return (row.id, call) }; return nil }
            }
            try require(calls.count == 1, "one original fixture tool")
            let (groupID, call) = calls[0]
            try require(hash(call.output) == expected["bodySHA256"] as? String
                && call.output.utf8.count == expected["bodyBytes"] as? Int
                && hash(call.detail) == expected["detailSHA256"] as? String,
                "canonical summary separator output matches independent fixture")
            let detail = call.detail
            let font = AgentPaneStyle.current.typeface.inlineCode(size: AgentPaneStyle.current.monoSize, weight: .regular)
            result["canonical"] = ["bodyBytes": call.output.utf8.count, "bodySHA256": hash(call.output),
                "detailBytes": detail.utf8.count, "detailUTF16": (detail as NSString).length, "detailSHA256": hash(detail)]
            result["sourceFont"] = ["name": font.fontName, "size": font.pointSize,
                "source": "AgentPaneStyle.current.typeface.inlineCode(monoSize)"]
            try require(stream.expandedGroups[groupID] != true && stream.expandedTools[call.id] != true,
                        "original tool starts collapsed")
            guard let scroll = transcript(), let coordinator = scroll.transcript else {
                throw NSError(domain: "NativeToolExpansionProbe", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "original transcript is not realized"])
            }
            let initialAnchor = coordinator.captureAnchor()
            func settle(after configuration: Int, measurement: Int) throws {
                let deadline = ProcessInfo.processInfo.systemUptime + 30
                repeat {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
                    guard safe() else { throw NSError(domain: "NativeToolExpansionProbe", code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "original hidden source changed during layout"]) }
                    if coordinator.configurationCount > configuration,
                       coordinator.measurementCount > measurement,
                       !coordinator.hasPendingLayout, coordinator.hasCoherentRowGeometry { return }
                } while ProcessInfo.processInfo.systemUptime < deadline
                throw NSError(domain: "NativeToolExpansionProbe", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "bounded original layout did not settle"])
            }
            var count = coordinator.configurationCount, measurements = coordinator.measurementCount
            var mark = ProcessInfo.processInfo.systemUptime
            stream.toggleGroup(groupID)
            let groupMutation = elapsed(mark)
            try settle(after: count, measurement: measurements)
            result["group"] = ["mutationMS": groupMutation, "settledLayoutMS": elapsed(mark)]
            count = coordinator.configurationCount; measurements = coordinator.measurementCount
            mark = ProcessInfo.processInfo.systemUptime
            print("TRACE native tool expansion begins")
            stream.toggleTool(call.id)
            let mutation = elapsed(mark)
            try settle(after: count, measurement: measurements)
            result["expand"] = ["mutationMS": mutation, "observedSettledLayoutMS": elapsed(mark),
                "configurations": coordinator.configurationCount - count,
                "measurements": coordinator.measurementCount - measurements,
                "documentHeight": scroll.documentView?.bounds.height ?? 0,
                "viewport": NSStringFromRect(scroll.contentView.bounds)]
            // Read only actual original view/AX nodes. AX text is a body-read
            // result; it never qualifies as a native selected range or copy.
            mark = ProcessInfo.processInfo.systemUptime
            let children = views(host)
            var text = children.compactMap { $0 as? NSTextView }.first { $0.string == detail }
            let field = children.compactMap { $0 as? NSTextField }.first { $0.stringValue == detail }
            var axBody: (any NSAccessibilityProtocol)?
            var axText: String?
            if text == nil && field == nil {
                var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
                while !pending.isEmpty && seen.count < 4096 {
                    let object = pending.removeLast()
                    guard seen.insert(ObjectIdentifier(object)).inserted,
                          let node = object as? any NSAccessibilityProtocol else { continue }
                    let value = node.accessibilityValue() as? String
                    let label = node.accessibilityLabel()
                    if value == detail || label == detail { axBody = node; axText = value == detail ? value : label; break }
                    pending.append(contentsOf: (node.accessibilityChildren() ?? []).map { $0 as AnyObject })
                }
            }
            let read = text?.string ?? field?.stringValue ?? axText
            result["bodyRead"] = ["milliseconds": elapsed(mark), "fullOriginalValue": read == detail,
                "via": text != nil ? "original NSTextView" : field != nil ? "original NSTextField" : axBody != nil ? "original accessibility value" : "unavailable",
                "sha256": read.map { hash($0) as Any } ?? NSNull()]
            try require(read == detail, "original rendered body exposes complete detail")
            if let view = text as NSView? ?? field {
                result["bodyGeometry"] = ["bounds": NSStringFromRect(view.bounds), "class": String(describing: type(of: view))]
            } else if let axBody { result["bodyGeometry"] = ["accessibilityFrame": NSStringFromRect(axBody.accessibilityFrame())] }
            mark = ProcessInfo.processInfo.systemUptime
            if text == nil, let field {
                field.selectText(nil)
                text = field.currentEditor() as? NSTextView
            }
            guard let text, text.string == detail else {
                result["selection"] = ["status": "selection_unavailable", "milliseconds": elapsed(mark),
                    "reason": "Original SwiftUI Text did not expose an exact native text view or field editor; no substitute was created."]
                _ = save("selection_unavailable; complete Native/Web comparison not established")
                return false
            }
            result["actualTextFont"] = ["name": text.font?.fontName ?? "unknown", "size": text.font?.pointSize ?? 0]
            if let manager = text.textLayoutManager, let range = manager.textContentManager?.documentRange {
                manager.ensureLayout(for: range)
            } else if let manager = text.layoutManager, let container = text.textContainer {
                manager.ensureLayout(for: container)
            }
            result["fullTextLayoutMS"] = elapsed(mark)
            text.setSelectedRange(NSRange(location: 0, length: (detail as NSString).length))
            let selected = (text.string as NSString).substring(with: text.selectedRange())
            try require(text.selectedRange().length == (detail as NSString).length && selected == detail,
                        "actual native full selected range preserves exact detail")
            let selectedAt = elapsed(mark)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.declareTypes([.string], owner: nil)
            let copied = text.writeSelection(to: pasteboard, types: [.string])
            let copy = pasteboard.string(forType: .string)
            try require(copied && copy == detail, "actual native selection writes exact detail to private pasteboard")
            result["selection"] = ["status": "verified", "layoutAndSelectionMS": selectedAt,
                "layoutSelectionAndPrivateCopyMS": elapsed(mark), "utf16Length": text.selectedRange().length,
                "copiedSHA256": copy.map { hash($0) as Any } ?? NSNull()]
            text.setSelectedRange(NSRange(location: 0, length: 0))
            count = coordinator.configurationCount; measurements = coordinator.measurementCount
            stream.toggleTool(call.id)
            try settle(after: count, measurement: measurements)
            let anchor = coordinator.captureAnchor()
            let beforeID: String = initialAnchor.map { String($0.id) } ?? "none"
            let afterID: String = anchor.map { String($0.id) } ?? "none"
            let beforeOffset: CGFloat = initialAnchor?.offset ?? 0
            let afterOffset: CGFloat = anchor?.offset ?? 0
            result["anchor"] = ["beforeID": beforeID, "afterID": afterID,
                "beforeOffset": beforeOffset, "afterOffset": afterOffset]
            if initialAnchor != nil && anchor != nil {
                try require(beforeID == afterID && abs(beforeOffset - afterOffset) <= 1,
                            "original reading anchor survives expand selection and collapse")
            } else { result["anchorProof"] = "unavailable" }
            try require(stream.expandedTools[call.id] == false && safe(), "original toggle collapses without key main visible window")
            result["ok"] = true
            // Geometry/font equivalence and visible tail remain separate from
            // full-string selection. The Web side must match these measured inputs.
            result["completeComparisonEligible"] = false
            result["comparisonLimit"] = "Exact native view selection/copy verified; font/width equivalence and actual tail visibility require separate verification."
            return save()
        } catch { return save(String(describing: error)) }
    }
}
