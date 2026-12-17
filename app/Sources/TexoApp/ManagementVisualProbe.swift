import AppKit
import TexoCore
import CryptoKit
import Foundation
import SwiftUI

/// Explicit opt-in, synthetic, whole production roots. Never invokes a window
/// controller's present(), a menu tracking loop, Core, model provider or picker.
@MainActor enum ManagementVisualProbe {
    final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
            precondition(place == .out, "management diagnostic cannot show a window")
            super.order(place, relativeTo: other)
        }
        override func orderFront(_ sender: Any?) { preconditionFailure("no visible diagnostic") }
        override func orderFrontRegardless() { preconditionFailure("no visible diagnostic") }
        override func makeKeyAndOrderFront(_ sender: Any?) { preconditionFailure("no key diagnostic") }
    }
    final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
            precondition(place == .out, "management diagnostic cannot show a panel")
            super.order(place, relativeTo: other)
        }
        override func orderFront(_ sender: Any?) { preconditionFailure("no visible panel") }
        override func orderFrontRegardless() { preconditionFailure("no visible panel") }
        override func makeKeyAndOrderFront(_ sender: Any?) { preconditionFailure("no key panel") }
    }
    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]) }
    static func ax(_ object: Any, depth: Int = 0) -> [[String:String]] {
        guard depth < 12 else { return [] }
        let label: String?, value: Any?, children: [Any]?
        if let view = object as? NSView {
            label=view.accessibilityLabel(); value=view.accessibilityValue(); children=view.accessibilityChildren()
        } else if let element = object as? NSAccessibilityElement {
            label=element.accessibilityLabel(); value=element.accessibilityValue(); children=element.accessibilityChildren()
        } else { return [] }
        var result=[[String:String]]()
        if let label,!label.isEmpty { result.append(["label":label]) }
        if let value { result.append(["value":String(describing:value)]) }
        for child in children ?? [] { result += ax(child,depth:depth+1) }
        return result
    }
    struct ProbeError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    static func save(_ view: NSView, to path: String) throws -> [String:Any] {
        view.layoutSubtreeIfNeeded()
        let size=view.bounds.size
        guard let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width*2),pixelsHigh:Int(size.height*2),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else { throw ProbeError("bitmap unavailable") }
        bitmap.size=size; view.cacheDisplay(in:view.bounds,to:bitmap)
        guard let png=bitmap.representation(using:.png,properties:[:]) else { throw ProbeError("PNG unavailable") }
        try png.write(to:URL(fileURLWithPath:path))
        return ["file":URL(fileURLWithPath:path).lastPathComponent,"width":size.width,"height":size.height,"scale":2,"sha256":SHA256.hash(data:png).map {String(format:"%02x",$0)}.joined()]
    }
    static func menuItems(_ menu: NSMenu) -> [[String:Any]] {
        menu.update()
        return menu.items.map { item in
            var row:[String:Any]=["title":item.title,"separator":item.isSeparatorItem,"enabled":item.isEnabled,"state":item.state.rawValue,"keyEquivalent":item.keyEquivalent,"modifiers":item.keyEquivalentModifierMask.rawValue,"hasImage":item.image != nil]
            if let submenu=item.submenu { row["submenu"]=menuItems(submenu) }
            return row
        }
    }
    /// Diagnostic plate of the actual menu item projection. NSMenuItemCell does
    /// not draw titles outside its tracking host on this macOS; the title uses
    /// public AppKit attributed text and menuFont. Explicit geometry, never a
    /// screenshot of a displayed/tracking menu or a popup pixel reference.
    final class MenuCells: NSView {
        let projectedMenu: NSMenu
        init(_ menu: NSMenu) { self.projectedMenu=menu;super.init(frame:NSRect(x:0,y:0,width:420,height:menu.items.reduce(12){$0+($1.isSeparatorItem ? 9:26)})) }
        required init?(coder:NSCoder) { fatalError() }
        override var isFlipped:Bool { true }
        override func draw(_ dirtyRect:NSRect) {
            NSColor.windowBackgroundColor.setFill();NSBezierPath(roundedRect:bounds,xRadius:8,yRadius:8).fill()
            var y:CGFloat=6
            for item in projectedMenu.items {
                let h:CGFloat=item.isSeparatorItem ? 9:26
                let cell=NSMenuItemCell(textCell:item.title);cell.menuItem=item;cell.isEnabled=item.isEnabled
                cell.font=NSFont.menuFont(ofSize:13);cell.calcSize()
                cell.draw(withFrame:NSRect(x:6,y:y,width:bounds.width-12,height:h),in:self)
                if !item.isSeparatorItem {
                    let title=NSAttributedString(string:item.title,attributes:[.font:NSFont.menuFont(ofSize:13),.foregroundColor:item.isEnabled ? NSColor.labelColor:NSColor.disabledControlTextColor])
                    title.draw(in:NSRect(x:32,y:y+5,width:bounds.width-44,height:18))
                }
                y += h
            }
        }
    }
    static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let output=env["TEXO_VISUAL_OUTPUT"],let home=env["TEXO_HOME"],home==output+"/.texo-probe-home",
              (try? String(contentsOfFile:home+"/.management-visual",encoding:.utf8))=="synthetic-v1\n",
              let key=try? Data(contentsOf:URL(fileURLWithPath:home+"/web-vault.key")),key.count==32,
              let seed=WorkspacesStore.load(from:URL(fileURLWithPath:home+"/workspaces.json")),seed.currentID=="management-visual",
              let settingsData=try? Data(contentsOf:URL(fileURLWithPath:home+"/settings.json")),
              let settings=try? JSONDecoder().decode(AppSettings.self,from:settingsData),settings.syncServerURL==nil,
              let data=try? Data(contentsOf:URL(fileURLWithPath:output+"/fixture.json")),
              let f=try? JSONSerialization.jsonObject(with:data) as? [String:Any],f["synthetic"] as? Bool==true,
              let scene=f["scene"] as? [String:Any],let name=scene["name"] as? String,let kind=scene["kind"] as? String,
              let width=scene["width"] as? Double,let height=scene["height"] as? Double else { print("FAIL management private preseed");return false }
        NSApp.setActivationPolicy(.prohibited)
        var events=["key":0,"main":0,"active":0]
        let names:[(Notification.Name,String)]=[(NSWindow.didBecomeKeyNotification,"key"),(NSWindow.didBecomeMainNotification,"main"),(NSApplication.didBecomeActiveNotification,"active")]
        let observers=names.map { note,key in NotificationCenter.default.addObserver(forName:note,object:nil,queue:.main){ _ in MainActor.assumeIsolated{events[key,default:0] += 1} } }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        do {
            let model=WorkspaceModel();defer { model.stop() }
            guard model.settings.syncServerURL==nil,model.workspaces.currentID=="management-visual" else {throw ProbeError("private settings not adopted")}
            let archives=f["archives"] as? [[String:Any]] ?? []
            var sessions=[Session]()
            for item in archives {
                guard let id=item["id"] as? String,let title=item["name"] as? String,
                      var session=ProbeSupport.fakeSession(id:id,socket:home+"/unused.sock",pid:0,kind:.agentStream(),title:title,createdAt:(item["created"] as? UInt64 ?? 0)) else {throw ProbeError("invalid archive fixture")}
                session.archived=true;sessions.append(session)
                for doc in item["documents"] as? [[String:Any]] ?? [] {
                    guard let docID=doc["id"] as? String,let title=doc["title"] as? String,let url=doc["url"] as? String,
                          let document=ProbeSupport.fakeSession(id:docID,socket:home+"/unused-doc.sock",pid:0,kind:.webPage(url),title:title,parent:id) else {throw ProbeError("invalid document fixture")}
                    sessions.append(document)
                }
                let stream=AgentStreamModel(probeSessionID:id)
                for (i,event) in (f["history"] as? [[String:Any]] ?? []).enumerated() {
                    // Agent wire frames are one compact JSON line. Pretty JSON
                    // would split a single event into invalid protocol frames.
                    let wire:[String:Any]=["seq":i+1,"type":event["role"] as? String=="user" ? "user_message":"assistant_message","item":"reply","text":event["text"] ?? ""]
                    stream.ingestForProbe(String(decoding:try JSONSerialization.data(withJSONObject:wire),as:UTF8.self))
                }
                let target=AttachTarget.viaBroker(socket:Paths.brokerSocket(),session:id)
                let digest=SHA256.hash(data:Data("\(String(describing:target))/\(id)".utf8)).map{String(format:"%02x",$0)}.joined()
                let cache=URL(fileURLWithPath:home+"/panel-cache/\(digest).json")
                try FileManager.default.createDirectory(at:cache.deletingLastPathComponent(),withIntermediateDirectories:true)
                try stream.cachedPanelForProbe().write(to:cache);stream.detach()
            }
            model.inventoryForProbe(sessions)
            var historyProjection=[[String:Any]](),historyReady=false
            Task {
                for session in sessions where session.archived {
                    let rows=await AgentStreamModel.archivedMessages(sessionID:session.id,access:model.agentHistoryAccess(for:session))
                    historyProjection.append(["session":session.id,"rows":rows.map{["role":$0.role == .user ? "你":"Agent","text":$0.text]}])
                }
                historyReady=true
            }
            guard ProbeSupport.waitFor(timeout:5,{historyReady}),historyProjection.allSatisfy({($0["rows"] as? [[String:String]])?.count == (f["history"] as? [Any] ?? []).count}) else {throw ProbeError("private archive history projection rejected")}
            let root:AnyView
            var creation:[String:Any]=[:]
            if kind=="creation" {
                let machines=(f["machines"] as? [[String:Any]] ?? []).map { m in Omnibar.Machine(remote:m["id"] as? String=="local" ? nil:m["id"] as? String,label:m["label"] as? String ?? "",home:m["home"] as? String ?? "",directory:m["directory"] as? String ?? "",allowsWeb:m["allowsWeb"] as? Bool ?? false,isAvailable:m["available"] as? Bool ?? false,status:m["available"] as? Bool==false ? "未连接":nil) }
                let bar=Omnibar(context:.init(sessions:[],machines:machines,locationName:"管理界面对照 / 临时内容",settings:model.settings),folder:nil,creation:.program(.ctxAgent))
                if let value=scene["directory"] as? String {bar.directory=value}
                if let value=scene["query"] as? String {bar.query=value}
                creation=["groups":bar.creationGroups.map{["title":$0.title,"choices":$0.choices.map(\.name)]},"directory":bar.directory,"machine":bar.machineName,"valid":bar.directoryIsValid]
                root=AnyView(OmnibarView(state:bar,onRun:{preconditionFailure("visual cannot create")},onDismiss:{},onCreate:{_ in preconditionFailure("visual cannot create")}))
            } else {root=AnyView(ArchiveView(model:model,initialSelection:scene["selected"] as? String))}
            let rect=NSRect(x:-30000,y:-30000,width:width,height:height)
            let window:NSWindow
            if kind=="creation" {
                let panel=Panel(contentRect:rect,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                panel.isOpaque=false;panel.backgroundColor = .clear;panel.hasShadow=false;panel.isFloatingPanel=true;panel.hidesOnDeactivate=true;panel.becomesKeyOnlyIfNeeded=false
                window=panel
            } else {
                window=Window(contentRect:rect,styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
                window.minSize=NSSize(width:760,height:460)
            }
            window.isReleasedWhenClosed=false;window.title="归档"
            let controller=NSHostingController(rootView:root.preferredColorScheme(.dark));controller.sizingOptions=[];window.contentViewController=controller
            window.setContentSize(NSSize(width:width,height:height));window.setFrameOrigin(NSPoint(x:-30000,y:-30000))
            defer {window.contentViewController=nil;window.close()}
            guard let content=window.contentView else {throw ProbeError("missing content")}
            content.layoutSubtreeIfNeeded();ProbeSupport.settle(0.6);content.layoutSubtreeIfNeeded()
            content.layoutSubtreeIfNeeded();ProbeSupport.settle(0.2)
            guard !window.isVisible,!window.isKeyWindow,!window.isMainWindow,!NSApp.isActive,events.values.allSatisfy({$0==0}),NSApp.windows.allSatisfy({!$0.isVisible}) else {throw ProbeError("window safety rejected")}
            let contentRecord=try save(content,to:output+"/"+name+"-content.png")
            let frameRecord=try save(kind=="creation" ? content:content.superview!,to:output+"/"+name+".png")
            let controls=descendants(content).compactMap {v -> [String:Any]? in guard let c=v as? NSControl else{return nil};return ["class":String(describing:type(of:c)),"frame":NSStringFromRect(c.convert(c.bounds,to:content)),"enabled":c.isEnabled,"font":c.font?.fontName ?? "","size":c.font?.pointSize ?? 0]}
            let documents=model.agentDocumentsBySession()[scene["selected"] as? String ?? ""] ?? []
            let documentMenu=ArchiveDocumentMenu.make(documents:documents,open:{_ in preconditionFailure("visual menu cannot open documents")})
            let documentRecord=menuItems(documentMenu)
            let documentPlate=MenuCells(documentMenu),documentWindow=Window(contentRect:NSRect(x:-30000,y:-30000,width:documentPlate.frame.width,height:documentPlate.frame.height),styleMask:.borderless,backing:.buffered,defer:false)
            documentWindow.isReleasedWhenClosed=false;documentWindow.contentView=documentPlate;defer{documentWindow.contentView=nil;documentWindow.close()}
            let documentPlateRecord=try save(documentPlate,to:output+"/documents-menu-cells.png")
            let creationMenu=SidebarNativeMenus.creationMenu(model:model,folder:nil,window:model.activeWindow)
            let creationRecord=menuItems(creationMenu)
            let creationPlate=MenuCells(creationMenu),creationWindow=Window(contentRect:NSRect(x:-30000,y:-30000,width:creationPlate.frame.width,height:creationPlate.frame.height),styleMask:.borderless,backing:.buffered,defer:false)
            creationWindow.isReleasedWhenClosed=false;creationWindow.contentView=creationPlate;defer{creationWindow.contentView=nil;creationWindow.close()}
            let creationPlateRecord=try save(creationPlate,to:output+"/creation-menu-cells.png")
            guard !NSApp.isActive,events.values.allSatisfy({$0==0}),NSApp.windows.allSatisfy({!$0.isVisible && !$0.isKeyWindow && !$0.isMainWindow}) else {throw ProbeError("menu snapshot safety rejected")}
            let carrier:[String:Any]=["class":String(describing:type(of:window)),"styleMask":window.styleMask.rawValue,"frame":NSStringFromRect(window.frame),"content":NSStringFromRect(content.bounds),"observedMinimumFrame":NSStringFromSize(window.minSize),"sourceDeclaredMinimumFrame":kind=="archive" ? "{760, 460}":"not set","hostingSizingOptions":"explicitly [] for deterministic offscreen root; production uses default","productionControllerInvoked":false,"parentWindowAttached":false]
            let tables=descendants(content).compactMap {v -> [String:Any]? in guard let t=v as? NSTableView else{return nil};return ["frame":NSStringFromRect(t.convert(t.bounds,to:content)),"rows":t.numberOfRows,"selected":Array(t.selectedRowIndexes),"rowRects":(0..<t.numberOfRows).map{NSStringFromRect(t.convert(t.rect(ofRow:$0),to:content))}]}
            let receipt:[String:Any]=["name":name,"kind":kind,"frame":frameRecord,"content":contentRecord,"carrier":carrier,"controls":controls,"tables":tables,"accessibility":ax(content),"archiveIDs":model.archivedSessions.map(\.id),"archiveHistory":historyProjection,"creation":creation,"documentMenu":documentRecord,"documentMenuCells":documentPlateRecord,"creationMenu":creationRecord,"creationMenuCells":creationPlateRecord,"menuCaptureScope":"actual production menu item metadata (archive document menu and creation menu are both the native NSMenu the app pops up); diagnostic plate uses NSMenuItemCell background/image and AppKit attributed titles with menuFont(13), explicit geometry; NOT actual tracking popup screenshot","locale":Locale.current.identifier,"timezone":TimeZone.current.identifier,"os":ProcessInfo.processInfo.operatingSystemVersionString,"windowVisible":window.isVisible,"windowKey":window.isKeyWindow,"events":events,"activationPolicy":NSApp.activationPolicy().rawValue,"nativePixelAccepted":false,"physicalInputTested":false,"coreStarted":false]
            try json(receipt).write(to:URL(fileURLWithPath:output+"/native-management.json"))
            print("PASS management whole root \(name); hidden; no Core")
            return true
        } catch {print("FAIL management \(name): \(error)");try? json(["error":String(describing:error)]).write(to:URL(fileURLWithPath:output+"/failure.json"));return false}
    }
}
