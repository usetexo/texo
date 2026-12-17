import AppKit
import SwiftUI
import TexoCore

/// `TEXO_PROBE=sidebarnative`: functional checks of the pure AppKit sidebar
/// rows in an offscreen window — real mouse events on row views, folder
/// toggling, context menus, rename / note editors, the drop marker and the
/// delayed close button.
enum SidebarNativeFunctionProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarnative")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        var sessions: [Session] = []
        for i in 0..<30 {
            let kind: ProbeSupport.FakeKind = i % 3 == 0 ? .agentStream()
                : (i % 3 == 1 ? (i == 7 ? .webPage("https://favicon-probe.example/") : .web) : .terminal)
            if let session = ProbeSupport.fakeSession(id: "fn-\(i)", socket: "/tmp/sidebar-fn-\(i)", pid: 0, kind: kind,
                                                      title: "Function \(i)", state: i == 0 ? "waiting" : i == 4 ? "busy" : "idle",
                                                      createdAt: UInt64(1_700_000_000 + i), why: i == 0 ? "需要批准" : nil) {
                sessions.append(session)
            }
        }
        let ids = sessions.map { $0.id }
        model.workspaces = Workspaces(list: [Workspace(id: "fn", name: "Fn", members: Set(ids))])
        model.ingestForProbe(sessions)
        model.updateLayout { layout in
            layout.addFolder(name: "Alpha", id: "alpha")
            for i in 0..<6 { layout.move(ids[i], kind: .session, to: "alpha", index: i, sessions: ids) }
            layout.setNote("写一句备注", for: ids[2])
            layout.setPriority(.high, for: ids[21])
            layout.setStatus(.doing, for: ids[21])
            layout.setTags(["后端", "发布", "设计"], for: ids[21])
        }
        _ = ProbeSupport.flushWorkspaceWrites(model, timeout: 10)
        let host = NSHostingView(rootView: SidebarList(model: model).preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        let window = ProbeSupport.OffscreenWindow(contentRect: host.frame.offsetBy(dx: -12000, dy: -12000),
                                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        ProbeSupport.settle(0.6)
        guard let scroll = descendants(host).compactMap({ $0 as? NSScrollView }).first(where: { $0.documentView is NSTableView }),
              let table = scroll.documentView as? NSTableView,
              let list = table.delegate as? SidebarNativeListCoordinator else {
            print("FAIL AppKit sidebar list not mounted"); return false
        }
        check(descendants(host).filter { String(describing: type(of: $0)).contains("NSHostingView") && $0.isDescendant(of: scroll) }.isEmpty,
              "the sidebar list contains no hosting views")
        func rowView(_ id: String) -> SidebarNativeRowView? {
            guard let index = list.items.firstIndex(where: { $0.id == id }) else { return nil }
            host.layoutSubtreeIfNeeded()
            return table.view(atColumn: 0, row: index, makeIfNecessary: true) as? SidebarNativeRowView
        }
        func click(_ view: SidebarNativeRowView, at point: NSPoint? = nil) {
            let local = point ?? NSPoint(x: view.bounds.midX - 40, y: 15)
            let location = view.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                    if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                }
            }
        }

        // Session click selects through the real mouse path.
        let target = "s:" + ids[10]
        if let view = rowView(target) {
            click(view)
            check(ProbeSupport.waitFor(timeout: 2) {
                if case let .row(row)? = rowView(target)?.item { return row.selected }; return false
            }, "a mouse click on a session row opens and selects it")
        } else { check(false, "session row is realized") }

        // Folder click collapses its children.
        let before = list.items.count
        if let folder = rowView("f:alpha") {
            click(folder)
            check(ProbeSupport.waitFor(timeout: 2) { list.items.count == before - 6 }, "clicking a group collapses its six rows")
            if let again = rowView("f:alpha") {
                check(again.accessibilityLabel()?.contains("1 项需要批准") == true && again.hitKinds.contains(.expandAttention),
                      "collapsed AppKit folder displays an actionable approval count")
                click(again, at: NSPoint(x: again.bounds.maxX - SidebarNativeMetrics.inset - SidebarNativeMetrics.pad - 8, y: 15))
            }
            check(ProbeSupport.waitFor(timeout: 2) { list.items.count == before }, "clicking again expands the group")
        } else { check(false, "group row is realized") }

        // Note line and its height.
        if let noted = rowView("s:" + ids[2]) {
            check(noted.frame.height == SidebarNativeMetrics.row + SidebarNativeMetrics.note,
                  "a noted session row is one note line taller")
        }

        let remoteBits = UIGallery.bits(tags: ["发布"], machine: "CI · East", model: "openai/gpt-6")
        let localBits = UIGallery.bits(model: "openai/gpt-6")
        if case let .row(remote) = UIGallery.row(UIGallery.session("meta", "远端任务", tool: "codex"), bits: remoteBits),
           case let .row(local) = UIGallery.row(UIGallery.session("local", "本机任务", tool: "codex"), bits: localBits) {
            let view = SidebarNativeRowView(frame: CGRect(x: 0, y: 0, width: 400, height: SidebarNativeMetrics.row))
            view.configure(.row(remote), extras: SidebarRowExtras())
            let machineHelp = L10n.tr("Execution machine: %@%@", "CI · East", "")
            if let marker = view.tipsForProbe.first(where: { $0.text == machineHelp }),
               let userTag = view.tipsForProbe.first(where: { $0.text == "Tags:发布" }) {
                let center = CGPoint(x: marker.rect.midX, y: marker.rect.midY)
                check(marker.rect.width >= SidebarText.width(SidebarText.make("CI · East", font: SidebarText.font(MacType.caption), color: SidebarInk.muted))
                        && marker.rect.maxX + MacSpace.x8 == userTag.rect.minX
                        && view.view(view, stringForToolTip: 0, point: center, userData: nil) == machineHelp,
                      "the full machine label and tooltip appear before the user tag")
                view.setFrameSize(NSSize(width: 520, height: SidebarNativeMetrics.row))
                view.configure(.row(remote), extras: SidebarRowExtras())
                check(view.tipsForProbe.first(where: { $0.text == machineHelp })?.rect.minX == marker.rect.minX,
                      "the machine label stays beside the title when the sidebar widens")
                check(view.accessibilityHelp()?.contains("CI · East") == true,
                      "the full machine name is also available to VoiceOver")
            } else { check(false, "the machine name and the user tag have distinct hover targets") }
            // Identical titles and equal-width host aliases must paint different text before hover.
            func pixels(machine: String, width: CGFloat) -> Data? {
                let row = UIGallery.row(UIGallery.session("host", "读取监控状态文件", "exited", code: 1),
                                        bits: UIGallery.bits(machine: machine), changes: (19, 19))
                view.setFrameSize(NSSize(width: width, height: SidebarNativeMetrics.row))
                view.configure(row, extras: SidebarRowExtras())
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
                view.cacheDisplay(in: view.bounds, to: rep)
                return rep.representation(using: .png, properties: [:])
            }
            for width: CGFloat in [420, 240] {
                let first = pixels(machine: "demo-node1", width: width)
                let second = pixels(machine: "demo-node2", width: width)
                check(first != nil && second != nil && first != second,
                      "different machine names are visible without hovering at \(width) pt")
            }
            let longName = "mac-studio-build-worker-shanghai-02"
            let first = pixels(machine: "mac-studio-build-worker-shanghai-01", width: 240)
            let second = pixels(machine: longName, width: 240)
            let fullName = L10n.tr("Execution machine: %@%@", longName, "")
            check(first != nil && second != nil && first != second,
                  "a truncated machine name keeps its distinguishing suffix")
            check(view.tipsForProbe.contains { $0.text == fullName && $0.rect.minY > 0 }
                    && view.accessibilityHelp()?.contains(longName) == true,
                  "a narrow row keeps the full machine name in its second-line tooltip and accessibility help")
            view.configure(.row(local), extras: SidebarRowExtras())
            check(!view.tipsForProbe.contains { $0.text == machineHelp }
                    && SidebarNativeMetrics.height(for: local) == SidebarNativeMetrics.row
                    && RowView.height(for: local) == RowView.rowHeight,
                  "a local model adds no sidebar label or extra row height")
            check(local.session?.runtimeMetadata?.model == "openai/gpt-6",
                  "the complete model route is still available to the inspector")
        } else { check(false, "machine metadata sample rows build") }
        let core = CGRect(x: SidebarNativeMetrics.inset, y: 0, width: 240, height: SidebarNativeMetrics.row)
        func sessionRow(_ id: String, _ title: String, documents: Int) -> SidebarNativeRowView {
            let item = UIGallery.row(UIGallery.session(id, title, tool: "codex"), documents: documents)
            let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: core.maxX + SidebarNativeMetrics.inset,
                                                          height: SidebarNativeMetrics.row))
            view.appearance = NSAppearance(named: .darkAqua)
            view.configure(item, extras: SidebarRowExtras())
            view.layoutSubtreeIfNeeded()
            return view
        }
        let parentTitle = "父会话"
        let parentRow = sessionRow("arrow-parent", parentTitle, documents: 3)
        let plainRow = sessionRow("arrow-plain", parentTitle, documents: 0)
        let titleEnd = core.minX + SidebarNativeMetrics.lead + 16 + 8
            + SidebarText.width(SidebarText.make(parentTitle, font: SidebarText.font(13), color: SidebarInk.text))
        if let slot = parentRow.disclosureSlotForProbe {
            check(abs(slot.minX - (titleEnd + 1)) < 0.5 && slot.width <= 13,
                  "a session with sub-sessions draws its arrow right after the title (\(slot.minX - titleEnd) pt after the text)")
        } else { check(false, "a session with sub-sessions draws an arrow") }
        check(plainRow.disclosureSlotForProbe == nil, "a session without sub-sessions draws no arrow")
        if let withArrow = Bitmap(view: parentRow), let without = Bitmap(view: plainRow) {
            let k = withArrow.scale
            var same = true
            for x in 0..<Int((core.minX + SidebarNativeMetrics.lead) * k) {
                for y in stride(from: 0, to: Int(SidebarNativeMetrics.row * k), by: 2)
                    where withArrow.pixel(x: x, y: y) != without.pixel(x: x, y: y) { same = false }
            }
            check(same, "nothing is drawn left of the icon any more: the left column only carries sub-session lines")
        } else { check(false, "sample rows render for the left-column check") }
        let childCore = core.offsetBy(dx: SidebarNativeMetrics.indent, dy: 0)
        let trunk = SidebarNativeRowView.guideX(depth: 0)
        check(abs(trunk - (core.minX + SidebarNativeMetrics.lead + 8)) < 0.5,
              "sub-session branch lines hang from the center of the parent's icon")
        let plain = SidebarNativeRowView.guideBranchEnd(core: childCore)
        let iconX = childCore.minX + SidebarNativeMetrics.lead
        check(plain >= iconX - 6 && plain <= iconX - 4,
              "the branch stops a few points short of the child's icon (\(iconX - plain) pt gap)")
        let childRail = SidebarNativeRowView.selectionRailRect(childCore)
        check(trunk >= childCore.minX - 0.5 && trunk < childRail.minX,
              "with the 8-point lead the branch trunk sits just left of the child's selection rail")
        func shot(_ guides: [Tree.SessionGuide], selected: Bool = false) -> Bitmap? {
            let item = UIGallery.row(UIGallery.session("guide-\(guides.count)-\(selected)", "子会话", tool: "codex"),
                                     depth: 1, selected: selected, guides: guides)
            let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: 260, height: SidebarNativeMetrics.row))
            view.appearance = NSAppearance(named: .darkAqua)
            view.configure(item, extras: SidebarRowExtras())
            return Bitmap(view: view)
        }
        if let lined = shot([Tree.SessionGuide(depth: 0, connection: .last)]), let bare = shot([]) {
            check(!lined.sameContent(as: bare), "a sub-session row draws its branch line")
        } else { check(false, "sub-session rows render for the branch line check") }
        if let lined = shot([Tree.SessionGuide(depth: 0, connection: .last)], selected: true),
           let bare = shot([], selected: true) {
            let rail = SidebarNativeRowView.selectionRailRect(childCore)
            let k = lined.scale
            let railPixel = (x: Int(rail.midX * k), y: Int(SidebarNativeMetrics.row / 2 * k))
            let aboveRail = (x: Int(trunk * k), y: Int((rail.minY - 4) * k))
            func same(_ a: NSColor, _ b: NSColor) -> Bool {
                guard let a = a.usingColorSpace(.deviceRGB), let b = b.usingColorSpace(.deviceRGB) else { return false }
                return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                    + abs(a.blueComponent - b.blueComponent) < 0.06
            }
            check(same(lined.pixel(x: railPixel.x, y: railPixel.y), bare.pixel(x: railPixel.x, y: railPixel.y)),
                  "on a selected child the selection rail stays whole over the branch line")
            check(!same(lined.pixel(x: aboveRail.x, y: aboveRail.y), bare.pixel(x: aboveRail.x, y: aboveRail.y)),
                  "on a selected child the line still shows above the rail, so it reads as passing behind it")
        } else { check(false, "selected sub-session rows render for the rail check") }

        do {
            let parent = UIGallery.session("ia", "分组里的父会话", tool: "codex")
            let child = UIGallery.session("ib", "子会话", tool: "codex")
            let inSub = UIGallery.session("ic", "子分组里的会话", tool: "codex")
            let loose = UIGallery.session("id", "不在分组里", tool: "codex")
            let tree: [TreeNode] = [
                .folder(SidebarLayout.Folder(id: "ig", name: "G"), children: [
                    .session(parent),
                    .folder(SidebarLayout.Folder(id: "is", name: "S"), children: [.session(inSub)]),
                ]),
                .session(loose),
            ]
            let rows = Tree.projectingSessionGuides(Tree.rows(tree, documents: ["ia": [child]], documentExpansion: ["ia": true]))
            func row(_ id: String) -> Tree.Row? {
                rows.first { if case let .session(session) = $0.node { return session.id == id } else { return false } }
            }
            func indent(_ id: String) -> Int? { rows.first { $0.id == id }?.indent ?? row(id)?.indent }
            let groupID = rows.first { if case .folder = $0.node { return true } else { return false } }?.id
            check(groupID.flatMap(indent) == 0 && indent("ia") == 0 && indent("id") == 0,
                  "a session in a group lines up with the group name (same indent as the header and loose rows): "
                    + rows.map { "\($0.id):\($0.depth)/\($0.indent)" }.joined(separator: " "))
            check(indent("ib") == 1, "a group session's child still indents one step under it")
            let subID = rows.first { if case let .folder(folder, _) = $0.node { return folder.name == "S" } else { return false } }?.id
            check(subID.flatMap(indent) == 1 && indent("ic") == 1,
                  "a sub-group header keeps its step in, and its sessions line up with the sub-group name")
            if let childRow = row("ib"),
               let branch = SidebarNativeRowView.drawnGuides(childRow).first(where: { $0.connection == .last || $0.connection == .branch }) {
                check(SidebarNativeRowView.guideX(depth: branch.depth) == SidebarNativeRowView.guideX(depth: indent("ia") ?? -1),
                      "the branch line into that child still hangs from the parent's icon center")
            } else { check(false, "the group session's child carries a branch line") }
        }

        // Context menu is the native row menu: section headers, plain text, submenus.
        if let view = rowView(target), let menu = list.contextMenu(for: view.item!) {
            check(menu.items.contains { $0.title == L10n.tr("Rename") }, "session context menu offers Rename")
            check(menu.items.contains { $0.isSectionHeader }, "the row menu is grouped by section headers")
            check(!menu.items.contains { $0.isSeparatorItem }, "the row menu carries no separators")
            check(menu.items.contains { $0.title == L10n.tr("Status") && $0.submenu != nil },
                  "status lives in a submenu of the row menu")
        } else { check(false, "session row has a context menu") }
        if let menu = list.items.last.flatMap(list.contextMenu(for:)) {
            check(!menu.items.isEmpty, "the empty footer keeps the creation menu")
            check(menu.items.first?.title == L10n.tr("New…"), "the creation menu starts with New…")
        }

        // Rename and note editors appear in place and leave with the state.
        model.renamingSession = ids[10]
        check(ProbeSupport.waitFor(timeout: 2) { rowView(target)?.isEditing == true }, "renaming shows an inline editor")
        model.renamingSession = nil
        check(ProbeSupport.waitFor(timeout: 2) { rowView(target)?.isEditing == false }, "ending rename removes the editor")
        model.notingSession = ids[11]
        check(ProbeSupport.waitFor(timeout: 2) {
            guard let view = rowView("s:" + ids[11]) else { return false }
            return view.isEditing && view.frame.height == SidebarNativeMetrics.row + SidebarNativeMetrics.note
        }, "noting opens a note editor on a taller row")
        model.notingSession = nil
        check(ProbeSupport.waitFor(timeout: 2) { rowView("s:" + ids[11])?.isEditing == false }, "ending the note editor removes it")

        // One list-wide drop marker.
        list.showDrop(.before, on: target)
        check(rowView(target)?.extras.dropSlot == .before, "drop marker draws on the hovered row")
        list.showDrop(.after, on: "s:" + ids[12])
        check(rowView(target)?.extras.dropSlot == nil && rowView("s:" + ids[12])?.extras.dropSlot == .after,
              "moving the drop marker clears the previous row")
        list.clearDrop(rowID: nil)
        check(rowView("s:" + ids[12])?.extras.dropSlot == nil, "clearing the drop marker")

        // Hover reveals the close button after the delay, not immediately.
        if let view = rowView("s:" + ids[13]),
           let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: view.convert(NSPoint(x: 40, y: 15), to: nil),
                                             modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
            view.mouseEntered(with: enter)
            check(!view.hitKinds.contains(.close), "the close button is not armed on first hover")
            ProbeSupport.settle(0.5)
            check(view.hitKinds.contains(.close), "the close button arms after the hover delay")
            view.mouseExited(with: enter)
            check(!view.hitKinds.contains(.close), "leaving the row disarms the close button")
        }

        // Content-only update (same entries revision) reaches the visible row.
        if let renamed = ProbeSupport.fakeSession(id: ids[14], socket: "/tmp/sidebar-fn-14", pid: 0, kind: .agentStream(),
                                                  title: "Renamed by broker", state: "busy",
                                                  createdAt: UInt64(1_700_000_000 + 14)) {
            let structures = list.structuralUpdateCount
            model.updateForProbe(renamed)
            check(ProbeSupport.waitFor(timeout: 2) {
                guard case let .row(row)? = rowView("s:" + ids[14])?.item, case let .session(session) = row.row.node else { return false }
                return session.title == "Renamed by broker"
            }, "a broker title change redraws its visible row")
            check(list.structuralUpdateCount == structures, "a title change is a content-only list update")
            // Same session, busy → idle: the completion check plays once on the AppKit row (DS-22).
            if let idled = ProbeSupport.fakeSession(id: ids[14], socket: "/tmp/sidebar-fn-14", pid: 0, kind: .agentStream(),
                                                    title: "Renamed by broker", state: "idle",
                                                    createdAt: UInt64(1_700_000_000 + 14)) {
                model.updateForProbe(idled)
                let played = ProbeSupport.waitFor(timeout: 2) { (rowView("s:" + ids[14])?.signalEffectCount ?? 0) > 0 }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    print("· reduce motion is on; transition effects are skipped by design")
                } else {
                    check(played, "a busy → idle change on the same row plays the completion check")
                }
            }
        }
        // Removal is structural and drops exactly that row.
        let count = list.items.count
        model.removeForProbe(ids[15])
        check(ProbeSupport.waitFor(timeout: 2) {
            list.items.count == count - 1 && !list.items.contains { $0.id == "s:" + ids[15] }
        }, "a removed session leaves the list")

        // Busy session keeps the CA ring (no per-frame main-thread work).
        if let busy = rowView("s:" + ids[4]) {
            check(busy.subviews.contains { $0 is BusyRingLayerView }, "running session shows the Core Animation busy ring")
        }

        // Web row renders monochrome globe before favicon delivery, then updates reactively when discovered.
        func webIconStats(_ view: SidebarNativeRowView) -> (visible: Int, orange: Int, maxChroma: Double) {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return (0, 0, 0) }
            view.cacheDisplay(in: view.bounds, to: rep)
            let k = CGFloat(rep.pixelsWide) / max(1, view.bounds.width)
            let iconRect = CGRect(
                x: SidebarNativeMetrics.inset + SidebarNativeMetrics.lead,
                y: SidebarNativeMetrics.row / 2 - 8,
                width: 16,
                height: 16
            )
            var visible = 0
            var orange = 0
            var maxChroma = 0.0
            for py in Int(iconRect.minY * k)..<Int(iconRect.maxY * k) {
                for px in Int(iconRect.minX * k)..<Int(iconRect.maxX * k) {
                    guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.1 else { continue }
                    visible += 1
                    let r = Double(color.redComponent), g = Double(color.greenComponent), b = Double(color.blueComponent)
                    maxChroma = max(maxChroma, max(r, g, b) - min(r, g, b))
                    if r - b > 0.25 { orange += 1 }
                }
            }
            return (visible, orange, maxChroma)
        }
        if let webRow = rowView("s:" + ids[7]) {
            let beforeWeb = webIconStats(webRow)
            check(beforeWeb.visible > 0 && beforeWeb.orange == 0 && beforeWeb.maxChroma < 0.12,
                  "a web row without a favicon draws the monochrome globe")
            if let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 32 * 4, bitsPerPixel: 32
            ) {
                rep.size = NSSize(width: 32, height: 32)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor(srgbRed: 1.0, green: 0.45, blue: 0.0, alpha: 1.0).setFill()
                NSRect(x: 0, y: 0, width: 32, height: 32).fill()
                NSGraphicsContext.restoreGraphicsState()
                if let png = rep.representation(using: .png, properties: [:]) {
                    let dataURL = "data:image/png;base64," + png.base64EncodedString()
                    model.favicons.discover(
                        [FaviconCandidate(href: dataURL, rel: "icon", sizes: "32x32", type: "image/png")],
                        page: "https://favicon-probe.example/",
                        session: ids[7]
                    )
                }
            }
            check(ProbeSupport.waitFor(timeout: 2) { rowView("s:" + ids[7])?.extras.favicon != nil },
                  "delivering a favicon updates the visible web row")
            if let updatedWebRow = rowView("s:" + ids[7]) {
                let afterWeb = webIconStats(updatedWebRow)
                check(afterWeb.orange > 20, "a web row with a favicon draws the site icon instead of the globe")
            } else {
                check(false, "a web row with a favicon draws the site icon instead of the globe")
            }
        } else {
            check(false, "web row is realized for favicon check")
        }
        if let plainWebRow = rowView("s:" + ids[16]) {
            let plainWeb = webIconStats(plainWebRow)
            check(plainWeb.visible > 0 && plainWeb.orange == 0 && plainWeb.maxChroma < 0.12,
                  "a second web row without a favicon keeps the monochrome globe")
        } else {
            check(false, "second web row is realized for favicon check")
        }
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                                               windowNumber: window.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            else { return false }
            return list.handleKey(event)
        }
        model.select("s:" + ids[10], in: model.activeWindow)
        ProbeSupport.settle(0.2)
        if let folderRow = rowView("f:alpha") {
            func snapshot() -> NSBitmapImageRep? {
                guard let rep = folderRow.bitmapImageRepForCachingDisplay(in: folderRow.bounds) else { return nil }
                folderRow.cacheDisplay(in: folderRow.bounds, to: rep)
                return rep
            }
            func scale(_ rep: NSBitmapImageRep) -> CGFloat { CGFloat(rep.pixelsWide) / folderRow.bounds.width }
            func distance(_ c: NSColor?, _ d: NSColor?) -> CGFloat {
                guard let c = c?.usingColorSpace(.sRGB), let d = d?.usingColorSpace(.sRGB) else { return 0 }
                return abs(c.redComponent - d.redComponent) + abs(c.greenComponent - d.greenComponent)
                    + abs(c.blueComponent - d.blueComponent)
            }
            func strongest(_ rep: NSBitmapImageRep, _ rect: CGRect) -> CGFloat {
                let k = scale(rep)
                let background = rep.colorAt(x: rep.pixelsWide - 2, y: rep.pixelsHigh / 2)
                var best: CGFloat = 0
                for x in Int(rect.minX * k)..<Int(rect.maxX * k) {
                    for y in Int(rect.minY * k)..<Int(rect.maxY * k) {
                        best = max(best, distance(rep.colorAt(x: x, y: y), background))
                    }
                }
                return best
            }
            let core = CGRect(x: SidebarNativeMetrics.inset, y: 0,
                              width: folderRow.bounds.width - 2 * SidebarNativeMetrics.inset, height: folderRow.bounds.height)
            let slot = folderRow.disclosureSlotForProbe ?? .zero
            check(slot.minX > core.minX + SidebarNativeMetrics.lead + 8,
                  "a group header draws its arrow after the group name, not in the left column")
            let edge = CGRect(x: 0, y: 0, width: SidebarNativeMetrics.inset, height: SidebarNativeMetrics.row)
            func event(at point: CGPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: .mouseMoved, location: folderRow.convert(point, to: nil), modifierFlags: [],
                                   timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                   clickCount: 0, pressure: 0)
            }
            if let rest = snapshot() {
                check(strongest(rest, slot) > 0.3, "a group row draws its disclosure arrow inside the row")
                check(strongest(rest, edge) < 0.1,
                      "the group arrow keeps clear of the sidebar edge (nothing in the 9-point margin, \(String(format: "%.2f", strongest(rest, edge))))")
                let restInk = strongest(rest, slot)
                if let inside = event(at: CGPoint(x: core.maxX - 40, y: SidebarNativeMetrics.row / 2)) {
                    folderRow.mouseEntered(with: inside)
                }
                let rowHover = snapshot()
                if let rowHover {
                    check(strongest(rowHover, slot) > restInk + 0.15,
                          "hovering the group row brightens its arrow (\(String(format: "%.2f", restInk)) → \(String(format: "%.2f", strongest(rowHover, slot))))")
                }
                if let onArrow = event(at: CGPoint(x: slot.midX, y: slot.midY)) { folderRow.mouseMoved(with: onArrow) }
                let arrowHover = snapshot()
                if let rowHover, let arrowHover {
                    let k = scale(rowHover)
                    let probe = (x: Int((slot.midX - 6) * k), y: Int((slot.midY - 7) * k))
                    check(distance(rowHover.colorAt(x: probe.x, y: probe.y), arrowHover.colorAt(x: probe.x, y: probe.y)) > 0.02,
                          "pointing at the arrow puts a small plate behind it")
                }
                if let outside = event(at: CGPoint(x: core.maxX - 40, y: SidebarNativeMetrics.row / 2)) {
                    folderRow.mouseExited(with: outside)
                }
            } else {
                check(false, "a group row draws its disclosure arrow inside the row")
            }
        } else {
            check(false, "a group row draws its disclosure arrow inside the row")
        }
        if let marked = rowView("s:" + ids[21]) {
            let tips = marked.tipsForProbe
            let status = tips.first { $0.text.contains("点一下改成") }
            let tags = tips.first { $0.text.hasPrefix("标签") }
            check(status != nil, "a session with high priority still shows its status")
            check(tags != nil, "a session with a status still shows its tags")
            if let status, let tags {
                check(status.rect.maxX <= tags.rect.minX, "status and tags sit side by side without overlapping")
                check(tags.rect.maxX <= marked.bounds.width - SidebarNativeMetrics.inset - SidebarNativeMetrics.pad
                          - SidebarNativeMetrics.trailing - 20,
                      "the tags stop before the trailing status dot")
            }
        } else {
            check(false, "a session with high priority still shows its status")
        }
        let keyWindow = model.activeWindow
        model.focusSidebar()
        ProbeSupport.settle(0.2)
        check(window.firstResponder === table, "⌘0 focus request puts the keyboard in the sidebar list")
        let selectable = list.items.filter { if case .row = $0 { return true }; return false }.map(\.id)
        let start = "s:" + ids[10]
        model.select(start, in: keyWindow)
        if let at = selectable.firstIndex(of: start), at + 1 < selectable.count {
            _ = key(125, "\u{F701}")
            check(keyWindow.selection == selectable[at + 1], "↓ moves the selection to the next row")
            _ = key(126, "\u{F700}")
            check(keyWindow.selection == start, "↑ moves it back")
        }
        model.select("f:alpha", in: keyWindow)
        let wasCollapsed = model.layout.folder("alpha")?.collapsed ?? true
        _ = key(wasCollapsed ? 124 : 123, wasCollapsed ? "\u{F703}" : "\u{F702}")
        check(model.layout.folder("alpha")?.collapsed == !wasCollapsed, "← / → collapse and expand the selected group")
        _ = key(wasCollapsed ? 123 : 124, wasCollapsed ? "\u{F702}" : "\u{F703}")
        model.select("s:" + ids[0], in: keyWindow)
        _ = key(51, "\u{7F}", .command)
        check(model.sessionConfirmation?.session.id == ids[0] && model.sessionConfirmation?.action == .archive,
              "⌘⌫ asks to archive the selected waiting agent session")
        model.sessionConfirmation = nil
        let paneRequests = model.paneFocusRequests
        _ = key(53, "\u{1B}")
        check(model.paneFocusRequests == paneRequests + 1, "Esc hands the keyboard back to the session")

        check(NSApp.windows.allSatisfy { $0 === window || !$0.isVisible }, "no visible windows besides the offscreen probe")
        changeMarkChecks(check)
        glassChecks(model: model, check)
        return ok
    }

    @MainActor
    private static func glassChecks(model: WorkspaceModel, _ check: (Bool, String) -> Void) {
        let newSystem = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
        check(MacGlass.system == (newSystem && NSClassFromString("NSGlassEffectView") != nil),
              newSystem ? "macOS 26 offers the system glass view for the sidebar card"
                        : "below macOS 26 there is no system glass, so the card stays solid")
        let glass = MacGlass.make(cornerRadius: MacShell.sidebarRadius)
        check((glass != nil) == MacGlass.isAvailable
                && (glass.map { let name = String(describing: type(of: $0)); return name.contains("GlassEffect") || name.contains("FakeGlass") } ?? true),
              "the card's glass is the system Liquid Glass view when available, nothing otherwise")
        check(MacShell.glass == MacGlass.isAvailable,
              "macOS 26 shell uses Liquid Glass when available")
        func alpha(_ color: NSColor, _ name: NSAppearance.Name) -> CGFloat {
            var value: CGFloat = -1
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                value = color.usingColorSpace(.sRGB)?.alphaComponent ?? -1
            }
            return value
        }
        let edge = MacGlass.lightOnly(NSColor(AppTheme.text.opacity(0.07)))
        check(alpha(edge, .darkAqua) == 0 && alpha(edge, .aqua) > 0,
              "a glass card's thin edge shows in light mode only")
        let list = SidebarNativeListCoordinator(model: model, window: model.activeWindow)
        defer { list.stop() }
        let paints = list.scroll.drawsBackground || list.scroll.contentView.drawsBackground
        check(paints == !MacShell.glass,
              MacShell.glass ? "on Liquid Glass the sidebar list paints nothing over it"
                             : "without Liquid Glass the sidebar list keeps its opaque sidebar colour")
    }

    @MainActor
    private static func changeMarkChecks(_ check: (Bool, String) -> Void) {
        func hits(_ changes: (Int, Int)) -> [SidebarNativeRowView.Hit] {
            let item = UIGallery.row(UIGallery.session("cm-\(changes.0)-\(changes.1)", "改动标记", tool: "claude"), changes: changes)
            let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: 264, height: UIGallery.height(of: item)))
            view.configure(item, extras: SidebarRowExtras())
            return view.hitKinds
        }
        check(hits((4, 2)).contains(.changes), "a row with uncommitted files shows the change mark")
        check(hits((3, 0)).contains(.changes), "a row whose files are all committed still shows a clickable ✓")
        check(!hits((0, 0)).contains(.changes), "a row that changed nothing shows no change mark")

        let item = UIGallery.row(UIGallery.session("cm-hover", "改动标记悬停", tool: "claude"), changes: (4, 2))
        let row = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: 264, height: UIGallery.height(of: item)))
        let window = ProbeSupport.OffscreenWindow(contentRect: row.frame.offsetBy(dx: -12000, dy: -12000),
                                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = row
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        row.configure(item, extras: SidebarRowExtras())
        func move(_ point: CGPoint, enter: Bool = false) {
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: row.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 0, pressure: 0) else { return }
            if enter { row.mouseEntered(with: event) } else { row.mouseMoved(with: event) }
        }
        let mid = SidebarNativeMetrics.row / 2
        if let mark = row.changeMarkRect {
            move(CGPoint(x: 60, y: mid), enter: true)
            let afterEnter = row.buildCount
            move(CGPoint(x: 80, y: mid))
            check(row.buildCount == afterEnter, "moving inside the row away from the change mark does not redraw it")
            move(CGPoint(x: mark.midX, y: mark.midY))
            check(row.buildCount > afterEnter, "pointing at the change mark redraws the row (plate behind the mark)")
            let onMark = row.buildCount
            move(CGPoint(x: 80, y: mid))
            check(row.buildCount > onMark, "leaving the change mark redraws the row again (plate goes away)")
        } else {
            check(false, "the change mark has a rect to point at")
        }
        func help(_ total: Int, _ pending: Int, _ unmanaged: Int) -> String {
            ChangeDisclosureBadge.help(total: total, pending: pending, unmanaged: unmanaged, expanded: false, detail: nil)
        }
        check(help(4, 2, 0).hasPrefix("2 个文件还没提交"), "the mark's tooltip says how many files are uncommitted")
        check(help(4, 2, 0).contains("另 2 个已提交"), "the tooltip counts the committed ones separately")
        check(help(2, 2, 1).contains("1 个不在 git 仓库里"), "files outside any git repository are called out")
        check(help(3, 0, 0).contains("都提交了"), "the ✓ tooltip says everything is committed")
    }

    @MainActor
    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }
}
