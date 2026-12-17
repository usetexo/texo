import AppKit
import TexoCore
import Foundation
import SwiftUI

/// Complete production settings/manager roots in real hidden AppKit windows.
/// No copied widget tree, product fixture branch, real timer or writable adapter.
@MainActor enum AuxiliaryVisualProbe {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func orderFrontRegardless() { preconditionFailure("diagnostic must never show") }
        override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
            precondition(place == .out, "diagnostic must never order a window on screen")
            super.order(place, relativeTo: otherWin)
        }
        override func orderFront(_ sender: Any?) { preconditionFailure("diagnostic must never show") }
        override func makeKeyAndOrderFront(_ sender: Any?) { preconditionFailure("diagnostic must never activate") }
    }
    static func run() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let output=env["TEXO_VISUAL_OUTPUT"],let home=env["TEXO_HOME"],home==output+"/.texo-probe-home",
              let data=try? Data(contentsOf:URL(fileURLWithPath:output+"/auxiliary-fixture.json")),
              let fixture=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let cases=fixture["windows"] as? [[String:Any]],
              let settings=fixture["settings"] as? [String:Any],
              let workspace=fixture["workspace"] as? [String:Any],let workspaceID=workspace["id"] as? String,
              let seed=WorkspacesStore.load(from:URL(fileURLWithPath:home+"/workspaces.json")),
              seed.currentID==workspaceID,seed.current.members.isEmpty else { print("FAIL auxiliary isolation");return false }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var keyEvents=0,activeEvents=0,mainEvents=0
        let observers=[
            NotificationCenter.default.addObserver(forName:NSWindow.didBecomeKeyNotification,object:nil,queue:.main) { _ in MainActor.assumeIsolated { keyEvents += 1 } },
            NotificationCenter.default.addObserver(forName:NSWindow.didBecomeMainNotification,object:nil,queue:.main) { _ in MainActor.assumeIsolated { mainEvents += 1 } },
            NotificationCenter.default.addObserver(forName:NSApplication.didBecomeActiveNotification,object:nil,queue:.main) { _ in MainActor.assumeIsolated { activeEvents += 1 } },
        ]
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        let model=WorkspaceModel()
        guard model.settings.homePage==settings["homePage"] as? String else { print("FAIL settings seed not loaded");return false }
        let contentSized=env["TEXO_VISUAL_CONTENT_SIZE"] == "1"
        var records:[[String:Any]]=[]
        for item in cases {
            guard let name=item["name"] as? String,let kind=item["kind"] as? String,
                  let width=item["width"] as? Double,let height=item["height"] as? Double else {return false}
            guard kind=="settings" else {continue}
            let page=SettingsPage(rawValue:item["page"] as? String ?? "web") ?? .web
            let root=AnyView(SettingsView(model:model,page:page))
            let window=Window(contentRect:NSRect(x:-30000,y:-30000,width:width,height:height),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false;window.title=page.title
            let controller=NSHostingController(rootView:root);controller.sizingOptions=[]
            window.contentViewController=controller
            if contentSized {
                let nativeFrame=window.frameRect(forContentRect:NSRect(x:0,y:0,width:width,height:height))
                window.setFrame(NSRect(x:-30000,y:-30000,width:nativeFrame.width,height:nativeFrame.height),display:false)
            }
            else { window.setFrame(NSRect(x:-30000,y:-30000,width:width,height:height),display:false) }
            defer {window.contentViewController=nil}
            guard let view=window.contentView?.superview else {return false}
            view.layoutSubtreeIfNeeded();ProbeSupport.settle(0.5);view.layoutSubtreeIfNeeded()
            guard !window.isVisible,!window.isKeyWindow,!window.isMainWindow,!NSApp.isActive,keyEvents==0,mainEvents==0,activeEvents==0,
                  window.frame.origin.x < -10000,(contentSized ? window.contentView!.bounds.size : window.frame.size)==NSSize(width:width,height:height) else {print("FAIL auxiliary window safety/size \(name) frame=\(window.frame) content=\(window.contentView!.bounds) visible=\(window.isVisible) key=\(window.isKeyWindow) main=\(window.isMainWindow) active=\(NSApp.isActive) events=\(keyEvents)/\(mainEvents)/\(activeEvents)");return false}
            let captureWidth=view.bounds.width,captureHeight=view.bounds.height
            guard let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(captureWidth*2),pixelsHigh:Int(captureHeight*2),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else{return false}
            bitmap.size=NSSize(width:captureWidth,height:captureHeight);view.cacheDisplay(in:view.bounds,to:bitmap)
            guard let png=bitmap.representation(using:.png,properties:[:]) else{return false}
            do {try png.write(to:URL(fileURLWithPath:output+"/"+name+".png"))} catch{return false}
            var contentRecord:[String:Any]? = nil
            if contentSized, let content=window.contentView {
                let size=content.bounds.size
                guard let pixels=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width*2),pixelsHigh:Int(size.height*2),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else{return false}
                pixels.size=size;content.cacheDisplay(in:content.bounds,to:pixels)
                guard let data=pixels.representation(using:.png,properties:[:]) else{return false}
                let file=name+"-content.png"
                do {try data.write(to:URL(fileURLWithPath:output+"/"+file))} catch{return false}
                contentRecord=["file":file,"width":size.width,"height":size.height,"capture":"actual-content-view-of-same-complete-native-window"]
            }
            func descendants(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(descendants)}
            let controls=descendants(view).compactMap { v -> [String:Any]? in
                guard let c=v as? NSControl else{return nil}
                return ["class":String(describing:type(of:c)),"frame":NSStringFromRect(c.convert(c.bounds,to:view)),"font":c.font?.fontName ?? "","fontSize":c.font?.pointSize ?? 0,"enabled":c.isEnabled]
            }
            var record:[String:Any] = ["name":name,"kind":kind,"width":captureWidth,"height":captureHeight,"scale":2,"contentSize":NSStringFromSize(window.contentView!.bounds.size),"capture":"production-complete-root-in-hidden-titled-window","windowVisible":window.isVisible,"windowKey":window.isKeyWindow,"controls":controls,"nativePixelAccepted":false]
            if let contentRecord {record["content"]=contentRecord}
            records.append(record)
            window.contentViewController=nil
        }
        guard NSApp.windows.allSatisfy({ !$0.isVisible }), !NSApp.isActive else { print("FAIL unexpected visible window");return false }
        let receipt:[String:Any]=["frames":records,"contentSized":contentSized,"fixture":fixture,"locale":Locale.current.identifier,"preferredLanguages":Locale.preferredLanguages,"timezone":TimeZone.current.identifier,"os":ProcessInfo.processInfo.operatingSystemVersionString,"keyEvents":keyEvents,"mainEvents":mainEvents,"activeEvents":activeEvents,"shownWindows":NSApp.windows.filter(\.isVisible).count,"activationPolicy":NSApp.activationPolicy().rawValue,"settings":settings,"syntheticLedger":true,"nativePixelAccepted":false,"physicalInputTested":false]
        do {try JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output+"/native-auxiliary-manifest.json"))} catch{return false}
        print("PASS auxiliary complete roots and separate editor content; no shown/key/active windows")
        return true
    }
}
