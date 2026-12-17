import AppKit
import TexoCore
import CoreFoundation
import Foundation
import Security

/// Local public product metadata only. No preference or user content is read.
@MainActor protocol WebTelemetryProductIdentity:AnyObject {
    var version:String {get}
    var current:Bool {get}
    var active:Bool {get}
}

/// A headless host is not a user-facing app. Only its actual, still-running
/// packaged Web parent can supply the product identity and foreground state.
@MainActor final class VerifiedWebTelemetryProduct:WebTelemetryProductIdentity {
    let version:String
    private let parent:NSRunningApplication
    private let parentPID:pid_t
    private let launched:Date
    private let outer:URL
    private let executable:URL

    static func prepare()->VerifiedWebTelemetryProduct? {
        let env=ProcessInfo.processInfo.environment
        // A private HOME must not turn a private root into a normal product.
        guard env["CFFIXED_USER_HOME"]==nil,let entry=getpwuid(getuid()),let path=entry.pointee.pw_dir else{return nil}
        let home=String(cString:path)
        guard env["HOME"]==home else{return nil}
        let defaultRoot=URL(fileURLWithPath:home).appendingPathComponent(".texo").path
        guard TelemetryCollectionPolicy.webHelper(environment:env,arguments:ProcessInfo.processInfo.arguments,root:Paths.root(),defaultRoot:defaultRoot),
              Build.sha != "unknown",sha(Build.coreSHA),
              Bundle.main.bundleIdentifier=="org.coai.texo.web.business",
              let parent=NSRunningApplication(processIdentifier:getppid()),!parent.isTerminated,parent.activationPolicy == .regular,
              parent.bundleIdentifier=="org.coai.texo.web",let outer=parent.bundleURL?.resolvingSymlinksInPath(),
              let executable=parent.executableURL?.resolvingSymlinksInPath(),let launched=parent.launchDate,
              let bundle=Bundle(url:outer),bundle.bundleIdentifier=="org.coai.texo.web",
              bundle.object(forInfoDictionaryKey:"TexoUpdateProduct") as? String=="org.coai.texo.web",
              let version=bundle.object(forInfoDictionaryKey:"CFBundleVersion") as? String,sha(version),
              bundle.object(forInfoDictionaryKey:"TexoCoreBuildSHA") as? String==Build.coreSHA,
              bundle.executableURL?.resolvingSymlinksInPath()==executable,
              Bundle.main.bundleURL.resolvingSymlinksInPath()==outer.appendingPathComponent("Contents/Resources/app/native/Texo.app"),
              validSignature(outer),validSignature(Bundle.main.bundleURL),
              cleanBuild(outer.appendingPathComponent("Contents/Resources/app/dist/build-info.json"),version:version) else{return nil}
        return .init(version:version,parent:parent,launched:launched,outer:outer,executable:executable)
    }
    private init(version:String,parent:NSRunningApplication,launched:Date,outer:URL,executable:URL) {
        self.version=version;self.parent=parent;self.parentPID=parent.processIdentifier;self.launched=launched;self.outer=outer;self.executable=executable
    }
    var current:Bool {
        guard getppid()==parentPID,!parent.isTerminated,
              let now=NSRunningApplication(processIdentifier:parentPID),!now.isTerminated else{return false}
        return now.launchDate==launched && now.bundleIdentifier=="org.coai.texo.web"
            && now.bundleURL?.resolvingSymlinksInPath()==outer && now.executableURL?.resolvingSymlinksInPath()==executable
    }
    var active:Bool {current && parent.isActive}
    private static func sha(_ value:String)->Bool {value.utf8.count==40 && value.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)}}
    private static func cleanBuild(_ url:URL,version:String)->Bool {
        guard let a=try? FileManager.default.attributesOfItem(atPath:url.path),a[.type] as? FileAttributeType == .typeRegular,
              let size=a[.size] as? NSNumber,size.intValue<=4096,
              let bytes=try? Data(contentsOf:url),let v=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              Set(v.keys)==["format","source","dirty","version"],
              let format=v["format"] as? NSNumber,CFGetTypeID(format) != CFBooleanGetTypeID(),format.doubleValue==1,
              let dirty=v["dirty"] as? NSNumber,CFGetTypeID(dirty)==CFBooleanGetTypeID(),!dirty.boolValue,
              v["source"] as? String==version,let display=v["version"] as? String else{return false}
        return display.range(of:#"^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][a-zA-Z0-9.-]+)?$"#,options:.regularExpression) != nil
    }
    private static func validSignature(_ url:URL)->Bool {
        var code:SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL,[],&code)==errSecSuccess,let code else{return false}
        return SecStaticCodeCheckValidity(code,SecCSFlags(rawValue:kSecCSStrictValidate|kSecCSCheckAllArchitectures),nil)==errSecSuccess
    }
}
