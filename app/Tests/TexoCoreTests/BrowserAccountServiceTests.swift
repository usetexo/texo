import Foundation
import CryptoKit
import Testing
@testable import TexoCore

@Suite("Browser signed operations on private real Vault",.serialized)
@MainActor struct BrowserAccountServiceTests {
    @MainActor final class Auth {var allowed=true;var calls=0;var copied="";var cleaned:[String]=[];var time=Date();var account="local";var clockRead:(@MainActor ()->Void)?}
    @MainActor struct Fixture {
        let root:URL;let vault:WebCredentialVault;let service:BrowserAccountService;let auth:Auth
        init(cleanupFails:Bool=false) throws {
            root=URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("texo-browser-account-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            vault=WebCredentialVault(url:root.appendingPathComponent("web-credentials.json"),keySource:FixedVaultKey())
            let auth=Auth();self.auth=auth
            service=try BrowserAccountService(vault:vault,root:root.path,authenticate:{_ in auth.calls+=1;return auth.allowed},cleanup:{token,current in guard current(),!cleanupFails else {throw CocoaError(.fileWriteUnknown)};auth.cleaned.append(token)},copy:{auth.copied=$0},canDeleteProfile:true,profileAdmission:try privateProfileAdmission(root:root.path),accountScope:{auth.account},now:{auth.clockRead?();return auth.time})
        }
        func clean(){_ = vault.flushNow();try? FileManager.default.removeItem(at:root)}
        func call(_ c:[String:Any],using service:BrowserAccountService?=nil) async throws -> [String:Any] {
            try JSONSerialization.jsonObject(with:await (service ?? self.service).handle(JSONSerialization.data(withJSONObject:c))) as! [String:Any]
        }
        func mac(_ text:String) throws -> String {let key=SymmetricKey(data:try Data(contentsOf:root.appendingPathComponent("browser-commands/key")));return Data(HMAC<SHA256>.authenticationCode(for:Data(text.utf8),using:key)).base64EncodedString()}
        func json(_ v:Any) throws -> String {String(data:try JSONSerialization.data(withJSONObject:v,options:.sortedKeys),encoding:.utf8)!}
        func frozen(_ op:String,_ target:[String:Any],_ fields:[String:Any]=[:],id:String=UUID().uuidString) throws -> [String:Any] {
            var body:[String:Any]=["operation":op,"target":target];body.merge(fields.filter{$0.key != "lease"},uniquingKeysWith:{$1})
            let command=try json(body)
            var intent:[String:Any]=["requestID":id,"authority":try JSONSerialization.jsonObject(with:JSONEncoder().encode(service.authority)),"base":try JSONSerialization.jsonObject(with:JSONEncoder().encode(service.base)),"operation":op,"targetDigest":try mac("target\n"+json(target)),"fingerprint":try mac("command\n"+command),"origin":"private-test"]
            if op=="profile_delete" {intent["cleanupProfile"]=target["profile"]}
            let text=try json(intent)
            return ["action":"execute","intentJSON":text,"signature":try mac("intent\n"+text),"commandJSON":command].merging(fields.filter{$0.key=="lease"},uniquingKeysWith:{$1})
        }
        func query(_ frozen:[String:Any],seal:Bool=true) async throws -> [String:Any] {try await call(["action":"query","intentJSON":frozen["intentJSON"]!,"signature":frozen["signature"]!,"sealAbsent":seal])}
        var source:Any {try! JSONSerialization.jsonObject(with:JSONEncoder().encode(service.authority))}
        var site:[String:Any]{["profile":"","scheme":"https","host":"localhost","port":443]}
        var login:[String:Any]{["kind":"form","site":site,"user":"private-fixture","realm":""]}
    }
    @Test("metadata and exact scheme/host/port/profile/realm sensitive lookup")
    func exactKeys() async throws {
        let f=try Fixture();defer{f.clean()};let profile=WebProfile(name:"other");f.vault.putProfile(profile)
        f.vault.saveForm(.init(user:"private-fixture",password:"fixture-secret"),for:.init(profile:"",scheme:"https",host:"localhost",port:443))
        f.vault.save(.init(user:"http-user",password:"http-secret"),for:.init(profile:"",scheme:"https",host:"localhost",port:443,realm:"admin"))
        let text=try f.json(await f.call(["action":"list"]));#expect(!text.contains("fixture-secret"));#expect(!text.contains("http-secret"))
        let correct=try await f.call(["action":"auth_get","authority":f.source,"site":f.site,"realm":"admin"]);#expect(correct["password"] as? String=="http-secret")
        for (field,value) in [("scheme","http" as Any),("port",8443),("profile",profile.token),("host","sub.localhost")] {var site=f.site;site[field]=value;let r=try await f.call(["action":"auth_get","authority":f.source,"site":site,"realm":"admin"]);#expect(r["password"]==nil)}
        let realm=try await f.call(["action":"auth_get","authority":f.source,"site":f.site,"realm":"other"]);#expect(realm["password"]==nil)
        let missingSource=try await f.call(["action":"form_get","site":f.site,"user":"private-fixture"]);#expect(missingSource["outcome"] as? String=="rejected")
    }
    @Test("per-entry auth cancellation, five-minute expiry, source ABA and leave lock")
    func authentication() async throws {
        let f=try Fixture();defer{f.clean()};f.vault.saveForm(.init(user:"private-fixture",password:"fixture-secret"),for:.init(profile:"",scheme:"https",host:"localhost",port:443))
        let opened=try await f.call(["action":"open","authority":f.source]),lease=opened["lease"] as! String
        f.auth.allowed=false;let cancelled=try await f.call(["action":"reveal","lease":lease,"login":f.login]);#expect(cancelled["outcome"] as? String=="cancelled")
        f.auth.allowed=true;let shown=try await f.call(["action":"reveal","lease":lease,"login":f.login]);#expect(shown["password"] as? String=="fixture-secret")
        _=try await f.call(["action":"copy","lease":lease,"login":f.login]);#expect(f.auth.copied=="fixture-secret");#expect(f.auth.calls==2)
        f.auth.time.addTimeInterval(301);_=try await f.call(["action":"begin_edit","lease":lease,"login":f.login]);#expect(f.auth.calls==3)
        f.auth.account="B";f.service.invalidateAccountScope();f.auth.account="local";f.service.invalidateAccountScope()
        let stale=try await f.call(["action":"reveal","lease":lease,"login":f.login]);#expect(stale["outcome"] as? String=="cancelled")
        _=try await f.call(["action":"lock","lease":lease]);#expect(f.auth.calls==3)
    }
    @Test("read replies retain one original context and cancel actual Vault changes during metadata or sensitive reads")
    func originalReadContext() async throws {
        let f=try Fixture();defer{f.auth.clockRead=nil;f.clean()}
        let site=WebFormSite(profile:"",scheme:"https",host:"localhost",port:443)
        f.vault.saveForm(.init(user:"private-fixture",password:"before"),for:site)
        let lease=try #require(await f.call(["action":"open","authority":f.source])["lease"] as? String)
        let vault=f.vault;var reads=0
        f.auth.clockRead={reads+=1;if reads==3 {vault.saveForm(.init(user:"private-fixture",password:"after"),for:site)}}
        let changed=try await f.call(["action":"reveal","lease":lease,"login":f.login])
        #expect(changed["outcome"] as? String=="cancelled");#expect(changed["password"]==nil)
        f.auth.clockRead=nil
        let current=try await f.call(["action":"reveal","lease":lease,"login":f.login])
        #expect(current["password"] as? String=="after");#expect(f.auth.calls==1)
        var mutate=true;let profile=WebProfile(name:"Actual peer update")
        let reader=try BrowserAccountService(vault:vault,root:f.root.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in},syncIssue:{if mutate {mutate=false;vault.putProfile(profile)};return nil})
        let unstable=try await f.call(["action":"list"],using:reader)
        #expect(unstable["outcome"] as? String=="cancelled");#expect(unstable["logins"]==nil);#expect(unstable["base"]==nil)
        let stable=try await f.call(["action":"list"],using:reader)
        #expect(stable["outcome"] as? String=="read");#expect((stable["profiles"] as? [[String:Any]])?.first?["token"] as? String==profile.token)
    }
    @Test("native navigation parses raw addresses, consumes exact one-use seed, and grants only real saved-home resources")
    func navigation() async throws {
        let f=try Fixture();defer{f.clean()};let nav=UUID().uuidString.lowercased()
        func resolve(_ raw:String,_ sequence:Int,_ navigationID:String=nav,_ profile:String="") async throws -> [String:Any] {
            try await f.call(["action":"resolve_navigation","authority":f.source,"base":try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),"raw":raw,"profile":profile,"navigationID":navigationID,"sequence":sequence])
        }
        let local=try await resolve(" localhost:4321 ",1);#expect(local["url"] as? String=="http://localhost:4321")
        let seeded=try await resolve("http://private:once@localhost:4321/protected",2)
        #expect(seeded["url"] as? String=="http://localhost:4321/protected");#expect(seeded["password"]==nil)
        func lookup(_ port:Int,_ realm:String) async throws -> [String:Any] {try await f.call(["action":"auth_get","authority":f.source,"site":["profile":"","scheme":"http","host":"localhost","port":port],"realm":realm,"navigationID":nav,"navigationSequence":2])}
        #expect(try await lookup(4322,"first")["password"]==nil)
        #expect(try await lookup(4321,"first")["password"] as? String=="once")
        #expect(try await lookup(4321,"second")["password"]==nil)
        let folder=f.root.appendingPathComponent("local"),file=folder.appendingPathComponent("home.html"),sibling=folder.appendingPathComponent("other.html"),outside=f.root.appendingPathComponent("outside.html")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        for file in [file,sibling,outside]{try Data("private fixture".utf8).write(to:file)}
        #expect(try await resolve(file.path,3)["outcome"] as? String=="rejected")
        func saveHome(_ path:String) {
            let url=f.root.appendingPathComponent("settings.json")
            var settings=AppSettingsStore.load(from:url);settings.homePage=path;AppSettingsStore.save(settings,to:url)
            #expect(AppSettingsStore.load(from:url).homePage==path)
        }
        saveHome(file.path)
        let granted=try await resolve(file.path,4);#expect(granted["url"] as? String==file.absoluteString);#expect(granted["readAccess"] as? String==folder.path)
        #expect(try await resolve(sibling.path,5)["outcome"] as? String=="read")
        #expect(try await resolve(outside.path,6)["outcome"] as? String=="rejected")
        let profile=WebProfile(name:"other");f.vault.putProfile(profile)
        #expect(try await resolve(file.path,7,nav,profile.token)["outcome"] as? String=="rejected")
        let alias=folder.appendingPathComponent("escape.html");try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:outside)
        saveHome(alias.path)
        #expect(try await resolve(alias.path,8)["outcome"] as? String=="rejected")
        saveHome(file.path)
        let retired=f.root.appendingPathComponent("retired");try FileManager.default.moveItem(at:folder,to:retired);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true);try Data("replacement".utf8).write(to:file)
        #expect(try await resolve(file.path,9)["outcome"] as? String=="rejected")
        try FileManager.default.removeItem(at:folder);try FileManager.default.moveItem(at:retired,to:folder)
        #expect(try await resolve(file.path,10)["outcome"] as? String=="rejected")
        #expect(try await resolve(file.path,1,UUID().uuidString)["outcome"] as? String=="read")
        let closed=UUID().uuidString,base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base))
        _=try await f.call(["action":"release_navigation","authority":f.source,"base":base,"navigationID":closed,"sequence":2])
        #expect(try await resolve("about:blank",1,closed)["outcome"] as? String=="rejected")
        #expect(try await resolve("about:blank",3,closed)["outcome"] as? String=="rejected")
        #expect(f.auth.calls==0)
    }
    @Test("URL credential seeds require the exact navigation sequence actually admitted by Main")
    func navigationSeedSequence() async throws {
        let f=try Fixture();defer{f.clean()};let nav=UUID().uuidString
        _=try await f.call(["action":"resolve_navigation","authority":f.source,"base":try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),"raw":"http://private:once@localhost:4321/protected","profile":"","navigationID":nav,"sequence":2])
        let lookup:[String:Any]=["action":"auth_get","authority":f.source,"site":["profile":"","scheme":"http","host":"localhost","port":4321],"realm":"private","navigationID":nav]
        #expect(try await f.call(lookup)["password"]==nil)
        #expect(try await f.call(lookup.merging(["navigationSequence":1],uniquingKeysWith:{$1}))["password"]==nil)
        #expect(try await f.call(lookup.merging(["navigationSequence":2],uniquingKeysWith:{$1}))["password"] as? String=="once")
        #expect(try await f.call(lookup.merging(["navigationSequence":2],uniquingKeysWith:{$1}))["password"]==nil)
        #expect(f.auth.calls==0)
    }
    @Test("file navigation exports original identities and distinct exact releasable leases; a failed draft preserves accepted work")
    func fileNavigationLease() async throws {
        let f=try Fixture();defer{f.clean()};let directory=f.root.appendingPathComponent("local"),home=directory.appendingPathComponent("index.html"),other=directory.appendingPathComponent("other.html")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        for file in [home,other] {try Data("private HTML".utf8).write(to:file)}
        var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString+"?query=1#fragment";AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let navigation=UUID().uuidString,base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base))
        func resolve(_ url:String,_ sequence:Int) async throws -> [String:Any] {try await f.call(["action":"resolve_navigation","fileGrantVersion":1,"authority":f.source,"base":base,"raw":url,"profile":"","navigationID":navigation,"sequence":sequence])}
        func lease(_ grant:[String:Any],_ action:String="file_navigation_current") async throws -> String? {try await f.call(["action":action,"authority":f.source,"base":base,"grant":grant])["fileNavigation"].flatMap{$0 as? [String:Any]}?["state"] as? String}
        let hello=try await f.call(["action":"hello"]);#expect((hello["features"] as? [String])?.contains("browser_file_navigation_grant_v1")==true)
        let first=try await resolve(settings.homePage,1),grant=try #require(first["fileGrant"] as? [String:Any])
        #expect(grant["navigationID"] as? String==navigation);#expect(grant["sequence"] as? Int==1);#expect(grant["root"] as? String==f.root.path)
        #expect(grant["url"] as? String==settings.homePage)
        for name in ["directory","file"] {let identity=try #require(grant[name] as? [String:Any]);for field in ["device","inode","birthSeconds","birthNanoseconds"] {#expect((identity[field] as? String)?.isEmpty==false)}}
        #expect(try await lease(grant)=="current")
        #expect(try await resolve(f.root.appendingPathComponent("outside.html").absoluteString,2)["outcome"] as? String=="rejected")
        #expect(try await lease(grant)=="current","an invalid address draft cannot revoke the accepted page")
        let next=try #require(try await resolve(other.absoluteString,3)["fileGrant"] as? [String:Any]);#expect(next["id"] as? String != grant["id"] as? String)
        var forged=grant;forged["scope"]=UUID().uuidString;#expect(try await lease(forged)==nil)
        #expect(try await lease(grant,"file_navigation_release")=="released");#expect(try await lease(grant)=="released");#expect(try await lease(next)=="current")
        _=try await f.call(["action":"release_navigation","authority":f.source,"base":base,"navigationID":navigation,"sequence":4]);#expect(try await lease(next)=="released")
    }
    @Test("file identity replacement permanently invalidates the original lease; account ABA cannot resurrect it")
    func fileNavigationLeaseABA() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html"),retired=f.root.appendingPathComponent("old.html")
        try Data("original".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let source=f.source,base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),resolved=try await f.call(["action":"resolve_navigation","fileGrantVersion":1,"authority":source,"base":base,"raw":home.absoluteString,"profile":"","navigationID":UUID().uuidString,"sequence":1]),grant=try #require(resolved["fileGrant"] as? [String:Any])
        let command:[String:Any]=["action":"file_navigation_current","authority":source,"base":base,"grant":grant]
        try FileManager.default.moveItem(at:home,to:retired);try Data("replacement".utf8).write(to:home)
        #expect((try await f.call(command)["fileNavigation"] as? [String:Any])?["state"] as? String=="unavailable")
        try FileManager.default.removeItem(at:home);try FileManager.default.moveItem(at:retired,to:home)
        #expect((try await f.call(command)["fileNavigation"] as? [String:Any])?["state"] as? String=="unavailable")
        f.auth.account="different";_=try await f.call(["action":"hello"]);f.auth.account="local";_=try await f.call(["action":"hello"])
        #expect(try await f.call(command)["outcome"] as? String=="cancelled","observed account ABA now rejects the original base at its monotonic generation gate")
    }
    @Test("file lease budgets reject new admissions without dropping live leases; evicted tombstones stay unknown")
    func fileNavigationLeaseBounds() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html");try Data("private".utf8).write(to:home)
        var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),nav=UUID().uuidString
        func resolve(_ sequence:Int) async throws -> [String:Any] {try await f.call(["action":"resolve_navigation","fileGrantVersion":1,"authority":f.source,"base":base,"raw":home.absoluteString,"profile":"","navigationID":nav,"sequence":sequence])}
        func lease(_ grant:[String:Any],release:Bool=false) async throws -> [String:Any] {try await f.call(["action":release ? "file_navigation_release":"file_navigation_current","authority":f.source,"base":base,"grant":grant])}
        for sequence in 1...64 {
            let legacy=try await f.call(["action":"resolve_navigation","authority":f.source,"base":base,"raw":home.absoluteString,"profile":"","navigationID":"E8CB3149-DFB4-4D6B-8D70-52B79B290B0D","sequence":sequence])
            #expect(legacy["outcome"] as? String=="read" && legacy["fileGrant"]==nil,"legacy readers never consume strong lease budget")
        }
        var live:[[String:Any]]=[]
        for sequence in 1...16 {live.append(try #require(try await resolve(sequence)["fileGrant"] as? [String:Any]))}
        #expect(try await resolve(17)["outcome"] as? String=="rejected")
        #expect((try await lease(live[0])["fileNavigation"] as? [String:Any])?["state"] as? String=="current")
        for grant in live {_=try await lease(grant,release:true)}
        for sequence in 18...540 {let grant=try #require(try await resolve(sequence)["fileGrant"] as? [String:Any]);_=try await lease(grant,release:true)}
        #expect(try await lease(live[0])["outcome"] as? String=="rejected","eviction is unknown, never renewed permission")
        let latest=try #require(try await resolve(541)["fileGrant"] as? [String:Any]);#expect(latest["id"] as? String != live[0]["id"] as? String)
        #expect((try await lease(latest)["fileNavigation"] as? [String:Any])?["state"] as? String=="current")
        #expect(try await lease(live[0])["outcome"] as? String=="rejected")
    }
    @Test("original mint query is read-only and recovers the same issued grant after a dropped whole reply")
    func originalMintQuery() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("mint.html"),held=f.root.appendingPathComponent("held.html")
        try Data("ORIGINAL".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),nav=UUID().uuidString
        func request(_ action:String,_ n:Int=1,_ originalBase:Any?=nil)->[String:Any] {["action":action,"authority":f.source,"base":originalBase ?? base,"navigationID":nav,"sequence":n,"profile":""]}
        let unknown=try await f.call(request("file_navigation_mint_query"));#expect((unknown["fileMint"] as? [String:Any])?["state"] as? String=="unknown")
        var mint=request("resolve_navigation");mint["raw"]=home.absoluteString;mint["fileGrantVersion"]=1
        let issued=try await f.call(mint),grant=try #require(issued["fileGrant"] as? [String:Any]) // transport withholds this entire reply from the caller
        let recovered=try #require(try await f.call(request("file_navigation_mint_query"))["fileMint"] as? [String:Any]);#expect(recovered["state"] as? String=="issued");#expect(try f.json(recovered["fileGrant"]!)==f.json(grant));#expect(try f.json(recovered["requestBase"]!)==f.json(base))
        try FileManager.default.moveItem(at:home,to:held)
        let noProbe=try #require(try await f.call(request("file_navigation_mint_query"))["fileMint"] as? [String:Any]);#expect(noProbe["leaseState"] as? String=="current","query must not probe filesystem or mark the lease unavailable")
        try FileManager.default.moveItem(at:held,to:home)
        let current=try await f.call(["action":"file_navigation_current","authority":f.source,"base":base,"grant":grant]);#expect((current["fileNavigation"] as? [String:Any])?["state"] as? String=="current")
        var otherBase=base as! [String:Any];let pieces=(otherBase["generation"] as! String).split(whereSeparator:{$0=="|" || $0==":"});otherBase["generation"]="\(pieces[0])|\(pieces[1]):999:\(pieces[3])"
        let different=try await f.call(request("file_navigation_mint_query",1,otherBase));#expect((different["fileMint"] as? [String:Any])?["state"] as? String=="unknown","a later base cannot borrow the original result")
        _=try await f.call(request("file_navigation_mint_abandon",1,otherBase))
        #expect((try await f.call(["action":"file_navigation_current","authority":f.source,"base":base,"grant":grant])["fileNavigation"] as? [String:Any])?["state"] as? String=="current","different original base must not release this issued record")
        #expect(try await f.call(mint)["outcome"] as? String=="rejected","query must not create a replacement mint")
        #expect(f.auth.calls==0)
    }
    @Test("exact candidate abandonment handles both packet orders and preserves older accepted real FD and directory")
    func exactMintAbandonment() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html"),other=f.root.appendingPathComponent("other.html")
        try Data("ORIGINAL-FD".utf8).write(to:home);try Data("OTHER".utf8).write(to:other);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),nav=UUID().uuidString
        func request(_ action:String,_ n:Int,_ url:URL?=nil)->[String:Any] {var c:[String:Any]=["action":action,"authority":f.source,"base":base,"navigationID":nav,"sequence":n,"profile":""];if let url {c["raw"]=url.absoluteString;c["fileGrantVersion"]=1};return c}
        func current(_ grant:[String:Any]) async throws -> String? {(try await f.call(["action":"file_navigation_current","authority":f.source,"base":base,"grant":grant])["fileNavigation"] as? [String:Any])?["state"] as? String}
        let older=try #require(try await f.call(request("resolve_navigation",1,home))["fileGrant"] as? [String:Any]);let fd=try FileHandle(forReadingFrom:home);defer{try? fd.close()}
        let second=try #require(try await f.call(request("resolve_navigation",2,other))["fileGrant"] as? [String:Any])
        _=try await f.call(request("file_navigation_mint_abandon",2));#expect(try await current(second)=="released");#expect(try await current(older)=="current");#expect((try fd.readToEnd())==Data("ORIGINAL-FD".utf8))
        let before=try await f.call(request("file_navigation_mint_abandon",3));#expect((before["fileMint"] as? [String:Any])?["state"] as? String=="abandoned")
        #expect(try await f.call(request("resolve_navigation",3,other))["outcome"] as? String=="rejected","late original packet cannot mint after abandon")
        #expect(try f.json(await f.call(request("file_navigation_mint_query",3)))==f.json(await f.call(request("file_navigation_mint_query",3))))
        #expect(try await f.call(request("resolve_navigation",4,other))["outcome"] as? String=="read","original saved directory survives exact abandonment")
        #expect(try await current(older)=="current");try fd.seek(toOffset:0);#expect(try fd.readToEnd()==Data("ORIGINAL-FD".utf8));#expect(f.auth.calls==0)
    }
    @Test("pre-mint sequence-zero reservation neither revives closed navigation nor cancels accepted HTTP seed")
    func mintFloorPreservesSeedAndClosed() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html");try Data("private".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),nav=UUID().uuidString
        func command(_ action:String,_ sequence:Int,_ raw:String?=nil)->[String:Any] {var c:[String:Any]=["action":action,"authority":f.source,"base":base,"navigationID":nav,"sequence":sequence];if action != "release_navigation" {c["profile"]=""};if let raw {c["raw"]=raw;c["fileGrantVersion"]=1};return c}
        _=try await f.call(command("resolve_navigation",1,"https://private-seed:private-secret@localhost"));_=try await f.call(command("file_navigation_mint_abandon",2));#expect(try await f.call(command("resolve_navigation",2,home.absoluteString))["outcome"] as? String=="rejected")
        let seed=try await f.call(["action":"auth_get","authority":f.source,"site":f.site,"realm":"private","navigationID":nav,"navigationSequence":1]);#expect(seed["user"] as? String=="private-seed");#expect(seed["password"] as? String=="private-secret")
        _=try await f.call(command("release_navigation",3));_=try await f.call(command("file_navigation_mint_abandon",4));#expect(try await f.call(command("resolve_navigation",5,home.absoluteString))["outcome"] as? String=="rejected","abandon must not reopen a closed original navigation")
        let virgin=UUID().uuidString;var abandon=command("file_navigation_mint_abandon",10);abandon["navigationID"]=virgin;_=try await f.call(abandon)
        var late=command("resolve_navigation",10,home.absoluteString);late["navigationID"]=virgin;#expect(try await f.call(late)["outcome"] as? String=="rejected");late["sequence"]=11;#expect(try await f.call(late)["outcome"] as? String=="read")
    }
    @Test("bounded abandonment tombstones do not refresh on replay or revive after eviction; old IO and legacy stay live")
    func mintTombstonesAndBudgets() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html");try Data("private".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),nav=UUID().uuidString
        func c(_ action:String,_ n:Int,strong:Bool=true)->[String:Any] {var c:[String:Any]=["action":action,"authority":f.source,"base":base,"navigationID":nav,"sequence":n,"profile":""];if action=="resolve_navigation" {c["raw"]=home.absoluteString;if strong {c["fileGrantVersion"]=1}};return c}
        let older=try #require(try await f.call(c("resolve_navigation",1))["fileGrant"] as? [String:Any]);_=try await f.call(c("file_navigation_mint_abandon",2))
        for n in 3...515 {if n%10==0 {_=try await f.call(c("file_navigation_mint_abandon",2))};_=try await f.call(c("file_navigation_mint_abandon",n))}
        #expect((try await f.call(c("file_navigation_mint_query",2))["fileMint"] as? [String:Any])?["state"] as? String=="unknown","evicted is unknown, never not_received or a refreshed tombstone")
        #expect(try await f.call(c("resolve_navigation",2))["outcome"] as? String=="rejected","floor survives eviction")
        for n in 2...65 {let legacy=try await f.call(c("resolve_navigation",n,strong:false));#expect(legacy["outcome"] as? String=="read" && legacy["fileGrant"]==nil)}
        #expect((try await f.call(["action":"file_navigation_current","authority":f.source,"base":base,"grant":older])["fileNavigation"] as? [String:Any])?["state"] as? String=="current")
        var active:[[String:Any]]=[older];for n in 516...530 {active.append(try #require(try await f.call(c("resolve_navigation",n))["fileGrant"] as? [String:Any]))}
        _=try await f.call(c("file_navigation_mint_abandon",531));#expect(try await f.call(c("resolve_navigation",532))["outcome"] as? String=="rejected","an unissued abandonment cannot bypass sixteen current grants")
        _=try await f.call(c("file_navigation_mint_abandon",516));#expect(try await f.call(c("resolve_navigation",533))["outcome"] as? String=="read");#expect(active.count==16)
    }
    @Test("mint recovery remains exact under malformed tuples, original base, profile mismatch and observed account ABA")
    func mintRecoveryScopes() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html");try Data("private".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),source=f.source,nav=UUID().uuidString;let original:[String:Any]=["action":"file_navigation_mint_abandon","authority":source,"base":base,"navigationID":nav,"sequence":1,"profile":""]
        _=try await f.call(original)
        for (key,value) in [("navigationID","not-a-uuid" as Any),("sequence",0),("sequence",-1),("sequence",9007199254740992 as Int64),("profile","not-a-profile")] {var bad=original;bad[key]=value;#expect(try await f.call(bad)["outcome"] as? String=="rejected")}
        var mint=original;mint["action"]="resolve_navigation";mint["raw"]=home.absoluteString;mint["fileGrantVersion"]=1
        f.auth.account="B";_=try await f.call(["action":"hello"]);f.auth.account="local";_=try await f.call(["action":"hello"])
        #expect(try await f.call(mint)["outcome"] as? String=="cancelled","ABA cannot restore the old base or remove the old late-packet fence")
        var query=original;query["action"]="file_navigation_mint_query";let retired=try #require(try await f.call(query)["fileMint"] as? [String:Any]);#expect(retired["state"] as? String=="obsolete");#expect(retired["fileGrant"]==nil);#expect(try f.json(retired["requestBase"]!)==f.json(base))
        #expect(f.auth.calls==0)
    }
    @Test("dropped mint in an actually invalidated original scope has a negative proof that closes FD-zero exit without borrowing a new scope")
    func obsoleteMintScopeProof() async throws {
        let f=try Fixture();defer{f.clean()};let home=f.root.appendingPathComponent("index.html");try Data("original bytes".utf8).write(to:home);var settings=AppSettingsStore.load(from:f.root.appendingPathComponent("settings.json"));settings.homePage=home.absoluteString;AppSettingsStore.save(settings,to:f.root.appendingPathComponent("settings.json"))
        let base=try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),source=f.source,nav=UUID().uuidString
        let original:[String:Any]=["action":"resolve_navigation","fileGrantVersion":1,"authority":source,"base":base,"navigationID":nav,"sequence":1,"profile":"","raw":home.absoluteString]
        let hiddenReply=try await f.call(original),hidden=try #require(hiddenReply["fileGrant"] as? [String:Any]) // whole transport reply is lost; Main owns no FD/grant
        var query=original;query.removeValue(forKey:"raw");query.removeValue(forKey:"fileGrantVersion");query["action"]="file_navigation_mint_query"
        let before=try #require(try await f.call(query)["fileMint"] as? [String:Any]);#expect(before["state"] as? String=="issued")
        f.auth.account="B";let newScope=try await f.call(["action":"hello"])
        let obsolete=try await f.call(query),proof=try #require(obsolete["fileMint"] as? [String:Any]),invalidation=try #require(proof["invalidation"] as? [String:Any]);#expect(proof["state"] as? String=="obsolete");#expect(proof["fileGrant"]==nil);#expect(proof["leaseState"]==nil);#expect(try f.json(proof["requestAuthority"]!)==f.json(source));#expect(try f.json(proof["requestBase"]!)==f.json(base));#expect(invalidation["kind"] as? String=="scope_invalidated")
        let currentBase=try #require(newScope["base"] as? [String:Any]);#expect(invalidation["epoch"] as? String==currentBase["epoch"] as? String);#expect(invalidation["contextGeneration"] as? String != invalidation["originalContextGeneration"] as? String)
        var abandon=query;abandon["action"]="file_navigation_mint_abandon";#expect((try await f.call(abandon)["fileMint"] as? [String:Any])?["state"] as? String=="obsolete")
        #expect(try await f.call(["action":"file_navigation_current","authority":source,"base":base,"grant":hidden])["outcome"] as? String=="rejected","no general authority gate is weakened")
        var future=query,futureBase=base as! [String:Any];futureBase["epoch"]=UUID().uuidString;future["base"]=futureBase;#expect(try await f.call(future)["fileMint"]==nil,"a different epoch alone proves no original owner retirement")
        var other=query,authority=source as! [String:Any];authority["resource"]=Data(repeating:7,count:32).base64EncodedString();other["authority"]=authority;#expect(try await f.call(other)["fileMint"]==nil)
        #expect(f.auth.calls==0)
    }
    @Test("saved local page grants preserve the original encoded query and fragment")
    func fileURIComponents() async throws {
        let f=try Fixture();defer{f.clean()}
        let folder=f.root.appendingPathComponent("local-uri"),file=folder.appendingPathComponent("space #%.html")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try Data("private URI fixture".utf8).write(to:file)
        for (query,fragment) in [("q=a%23b%2520","target%20name"),("","")] {
            var components=URLComponents(url:file,resolvingAgainstBaseURL:false)!
            components.percentEncodedQuery=query;components.percentEncodedFragment=fragment
            let requested=try #require(components.url)
            let settingsURL=f.root.appendingPathComponent("settings.json")
            var settings=AppSettingsStore.load(from:settingsURL);settings.homePage=requested.absoluteString
            AppSettingsStore.save(settings,to:settingsURL)
            let reply=try await f.call(["action":"resolve_navigation","authority":f.source,"base":try JSONSerialization.jsonObject(with:JSONEncoder().encode(f.service.base)),"raw":requested.absoluteString,"profile":"","navigationID":UUID().uuidString,"sequence":1])
            #expect(reply["outcome"] as? String=="read")
            let value=try #require(reply["url"] as? String),actual=try #require(URLComponents(string:value))
            #expect(actual.percentEncodedQuery==query);#expect(actual.percentEncodedFragment==fragment)
            #expect(URL(string:value)?.path==file.path);#expect(reply["readAccess"] as? String==folder.path)
        }
        #expect(f.auth.calls==0)
    }
    @Test("duplicate create authenticates frozen original before current object preconditions")
    func duplicates() async throws {
        let f=try Fixture();defer{f.clean()};let token=UUID().uuidString,c=try f.frozen("profile_create",["profile":token],["name":"Work"])
        let first=try await f.call(c),again=try await f.call(c)
        #expect(first["outcome"] as? String=="saved")
        let originalJSON=try #require(first["receiptJSON"] as? String)
        let original=try JSONDecoder().decode(BrowserOperationJournal.Record.self,from:Data(originalJSON.utf8))
        #expect(original.intentJSON==c["intentJSON"] as? String)
        #expect(original.signature==c["signature"] as? String)
        #expect(original.outcome=="saved")
        #expect(first["receiptSignature"] as? String == (try f.mac("receipt\n"+originalJSON)))
        for _ in 0..<20 {
            let duplicate=try await f.call(c)
            let duplicateJSON=try #require(duplicate["receiptJSON"] as? String)
            #expect(try JSONDecoder().decode(BrowserOperationJournal.Record.self,from:Data(duplicateJSON.utf8))==original)
            #expect(duplicateJSON==originalJSON)
            #expect(duplicate["receiptSignature"] as? String==first["receiptSignature"] as? String)
        }
        #expect(again["receiptJSON"] as? String==originalJSON)
        var changed=c;changed["commandJSON"]=try f.json(["operation":"profile_create","target":["profile":token],"name":"Different"])
        let conflict=try await f.call(changed);#expect(conflict["matched"] as? Bool==false);#expect(f.vault.syncedProfiles().first?.name=="Work")
        let renamed=try await f.call(f.frozen("profile_rename",["profile":token],["name":"Renamed"]));#expect(renamed["outcome"] as? String=="saved");#expect(f.vault.syncedProfiles().first?.token==token)
    }
    @Test("sealed unadmitted A cannot arrive after successful B; no current-value inference")
    func delayedAdmission() async throws {
        let f=try Fixture();defer{f.clean()};let p=WebProfile(name:"initial");f.vault.putProfile(p)
        let a=try f.frozen("profile_rename",["profile":p.token],["name":"late-A"])
        let rejected=try await f.query(a);#expect(rejected["outcome"] as? String=="rejected");#expect(rejected["matched"] as? Bool==true)
        let b=try await f.call(f.frozen("profile_rename",["profile":p.token],["name":"B"]));#expect(b["outcome"] as? String=="saved")
        let late=try await f.call(a);#expect(late["receiptJSON"] as? String==rejected["receiptJSON"] as? String);#expect(f.vault.syncedProfiles().first?.name=="B")
    }
    @Test("actual native edits and same-value ABA invalidate original Vault generation")
    func generationCAS() async throws {
        let f=try Fixture();defer{f.clean()};let p=WebProfile(name:"A");f.vault.putProfile(p)
        let frozen=try f.frozen("profile_rename",["profile":p.token],["name":"stale"]),base=f.service.base
        f.vault.putProfile(.init(id:p.id,name:"B"));f.vault.putProfile(p)
        #expect(base != f.service.base)
        let stale=try await f.call(frozen);#expect(stale["outcome"] as? String=="rejected");#expect(f.vault.syncedProfiles().first?.name=="A")
        let form=try f.frozen("form_save",["site":f.site,"user":"private-fixture"],["password":"stale-form"])
        f.vault.saveForm(.init(user:"private-fixture",password:"native-new"),for:.init(profile:"",scheme:"https",host:"localhost",port:443))
        let result=try await f.call(form);#expect(result["outcome"] as? String=="rejected");#expect(f.vault.formCredentials(for:.init(profile:"",scheme:"https",host:"localhost",port:443)).first?.password=="native-new")
    }
    @Test("unknown cleanup fences native writers across service reopening; exact profile removal")
    func unknownAndDelete() async throws {
        let f=try Fixture(cleanupFails:true);defer{f.clean()};let p=WebProfile(name:"private");f.vault.putProfile(p)
        let c=try f.frozen("profile_delete",["profile":p.token]);let r=try await f.call(c);#expect(r["outcome"] as? String=="unknown")
        let second=try BrowserAccountService(vault:f.vault,root:f.root.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in})
        let query=["action":"query","intentJSON":c["intentJSON"]!,"signature":c["signature"]!];let old=try await f.call(query,using:second);#expect(old["outcome"] as? String=="unknown")
        // The old epoch is stale too; reopening can never make an old write fresh.
        let blocked=try await f.call(f.frozen("profile_rename",["profile":p.token],["name":"wrong"]),using:second);#expect(blocked["outcome"] as? String=="rejected")
        let clean=try Fixture();defer{clean.clean()};clean.vault.putProfile(p)
        let site=WebFormSite(profile:p.token,scheme:"https",host:"localhost",port:443);clean.vault.saveForm(.init(user:"p",password:"private"),for:site);clean.vault.blockForm(site)
        clean.vault.saveForm(.init(user:"keep",password:"keep"),for:.init(profile:"",scheme:"https",host:"localhost",port:443))
        let deleted=try await clean.call(clean.frozen("profile_delete",["profile":p.token]));#expect(deleted["outcome"] as? String=="saved");#expect(clean.vault.syncedProfiles().isEmpty);#expect(!clean.vault.isFormBlocked(site));#expect(clean.vault.savedFormKeys().count==1)
    }
    @Test("receipt metadata contains no secret/site; corrupt or missing journal is never recreated")
    func journalFailure() async throws {
        for bytes in [Data(),Data("{}".utf8),Data("{\"records\":{}}".utf8)] {
            let f=try Fixture();defer{f.clean()};let c=try f.frozen("form_save",["site":f.site,"user":"private-fixture"],["password":"unique-super-secret"])
            _=try await f.call(c);let path=f.root.appendingPathComponent("browser-commands/native-transactions.json"),text=try String(contentsOf:path,encoding:.utf8)
            #expect(!text.contains("unique-super-secret"));#expect(!text.contains("private-fixture"));#expect(!text.contains("localhost"))
            try bytes.write(to:path);#expect(throws:(any Error).self){try BrowserAccountService(vault:f.vault,root:f.root.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in})};#expect(try Data(contentsOf:path)==bytes)
            let r=try await f.call(c);#expect(r["matched"] as? Bool==false)
        }
    }
}
