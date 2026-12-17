import AppKit
import TexoCore
import CEFBridge
import Foundation

@main @MainActor struct ProfileDownloadDrainFixture {
    static func check(_ value:Bool,_ description:String) throws {if !value {throw NSError(domain:"PrivateDownloadFixture",code:1,userInfo:[NSLocalizedDescriptionKey:description])}}
    static func until(_ predicate:()->Bool) async throws {
        let end=Date().addingTimeInterval(25)
        while !predicate() {try check(Date()<end,"original callback timed out");try await Task.sleep(for:.milliseconds(10))}
    }
    static func cef(root:String,base:String,origin:WebDownloads.SourceIdentity,other:String) async throws -> [String:Any]? {
        let env=ProcessInfo.processInfo.environment
        guard let frameworks=env["TEXO_PROFILE_DOWNLOAD_CEF_FRAMEWORKS"],let bundle=env["TEXO_PROFILE_DOWNLOAD_APP"] else {return nil}
        let task=env["TEXO_PROFILE_DOWNLOAD_TASK_ROOT"] ?? ""
        try check(frameworks.hasPrefix(task+"/.build-cache/") && bundle.hasPrefix(task+"/.build-cache/"),"CEF dependencies must be own checked clone")
        try CTXChromium.bootstrap(withFrameworksDirectory:frameworks,helperExecutable:frameworks+"/Texo Helper.app/Contents/MacOS/Texo Helper",mainBundle:bundle,rootCache:root+"/cef",locale:"en-US")
        let downloads=WebDownloads(directory:URL(fileURLWithPath:root+"/cef-downloads"))
        let delegate=OriginalCEFDownloadDelegate(downloads,origin:origin)
        let view=CTXChromiumView(frame:NSRect(x:0,y:0,width:320,height:200),cachePath:root+"/cef/profile",initialURL:"about:blank")
        view.delegate=delegate
        try await until{view.hasBrowser}
        view.loadURL(base+"/cef")
        try await until{delegate.accepted != nil && (delegate.accepted?.receivedBytes ?? 0)>0}
        try check(downloads.hasRunning(profile:origin.profile) && !downloads.hasRunning(profile:other),"CEF original accepted origin lost")
        downloads.cancel(downloads.items[0].id);downloads.clearFinished()
        try check(downloads.items.isEmpty && downloads.hasRunning(profile:origin.profile),"CEF cancelled presentation released accepted object")
        try await until{delegate.terminal != nil}
        try check(downloads.hasRunning(profile:origin.profile) && !downloads.hasRunning(profile:other),"withheld original CEF terminal callback released scope")
        downloads.update(delegate.terminal!);delegate.terminal=nil
        try check(!downloads.hasRunning(profile:origin.profile),"original CEF terminal callback did not drain")
        var closed=false
        view.closeCEFBrowser{closed=$0}
        try await until{closed}
        try Data().write(to:URL(fileURLWithPath:root+"/release-cef"))
        CTXChromium.shutdown()
        return ["acceptedOriginalScopeBusy":true,"cancelledRowClearedWhileBusy":true,"actualTerminalWithheld":true,"drainedAfterOriginalTerminal":true,"exactBrowserClosureConfirmed":closed]
    }
    static func run() async throws {
        let args=CommandLine.arguments
        try check(args.count==3,"args")
        let root=args[1],base=args[2]
        let task=ProcessInfo.processInfo.environment["TEXO_PROFILE_DOWNLOAD_TASK_ROOT"] ?? ""
        try check(task.contains("/.work/") && root.hasPrefix(task+"/diagnostics/") && root.hasSuffix("/private/home") && base.hasPrefix("http://127.0.0.1:"),"private scope required")
        let profile=UUID().uuidString.lowercased(),other=UUID().uuidString.lowercased()
        let authority=try JSONDecoder().decode(BrowserAuthority.self,from:JSONSerialization.data(withJSONObject:["account":"private-download-fixture","resource":UUID().uuidString]))
        let cefOrigin=WebDownloads.SourceIdentity(profile:profile,authority:authority,ownerEpoch:UUID().uuidString,ownerResource:UUID().uuidString,engine:"chromium")
        let cefProof=try await cef(root:root,base:base,origin:cefOrigin,other:other)
        let proof:[String:Any]=["ok":true,"pid":getpid(),"activationPolicy":NSApp.activationPolicy().rawValue,"visibleWindows":NSApp.windows.filter(\.isVisible).count,"actualModelOriginCaptureProved":false,"CEFDownloadProved":cefProof != nil,"cef":cefProof as Any? ?? NSNull(),"canMainDeleteProfile":false]
        try JSONSerialization.data(withJSONObject:proof,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:root+"/proof.json"))
    }
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Match production startup: install the existing CEF application
        // protocol before WebKit can register observers on NSApp.
        if ProcessInfo.processInfo.environment["TEXO_PROFILE_DOWNLOAD_CEF_FRAMEWORKS"] != nil {CTXChromium.prepareApplication()}
        Task{@MainActor in do{try await run();exit(0)}catch{FileHandle.standardError.write(Data("Download fixture failed: \(error)\n".utf8));exit(1)}}
        NSApplication.shared.run()
    }
}

@MainActor final class OriginalCEFDownloadDelegate:NSObject,CTXChromiumViewDelegate {
    let downloads:WebDownloads
    let origin:WebDownloads.SourceIdentity
    var accepted:CTXChromiumDownload?
    var terminal:CTXChromiumDownload?
    init(_ downloads:WebDownloads,origin:WebDownloads.SourceIdentity){self.downloads=downloads;self.origin=origin}
    func chromiumView(_ view:CTXChromiumView,shouldDownload download:CTXChromiumDownload) {
        downloads.adopt(download,from:"original-private-cef-session",origin:origin);accepted=download
    }
    func chromiumView(_ view:CTXChromiumView,downloadUpdated download:CTXChromiumDownload) {
        if download.isComplete || download.isCanceled || download.isInterrupted {terminal=download}
        else {downloads.update(download)}
    }
}
