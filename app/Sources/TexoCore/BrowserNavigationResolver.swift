import Foundation
import Darwin

/// Ephemeral navigation capabilities, owned by the native account service.
/// No plaintext or resource grant is added to Vault, sync or operation receipts.
@MainActor final class BrowserNavigationResolver {
    private struct Identity:Codable,Equatable {
        let kind:String;let path:String;let device:String;let inode:String;let birthSeconds:String;let birthNanoseconds:String
    }
    private struct Grant:Codable,Equatable {
        let version:Int;let id:String;let scope:String;let navigationID:String;let sequence:UInt64;let profile:String;let root:String;let url:String;let directory:Identity;let file:Identity
    }
    private struct MintRequest:Equatable {let authority:BrowserAuthority;let navigationID:String;let sequence:UInt64;let profile:String;let base:BrowserBase}
    private struct FileLease {let grant:Grant?;let authorityScope:String;let request:MintRequest;var state="current";var mintAbandoned=false}
    private struct State {let scope:String;let profile:String;let fileScope=UUID().uuidString;var sequence:UInt64;var fileMintRetiredThrough:UInt64=0;var closed=false;var seed:(WebFormSite,WebCredential)?;var directory:Identity?}
    private var states:[String:State]=[:]
    private var fileLeases:[String:FileLease]=[:]
    private var retiredFileLeases:[String]=[]
    private var retiredFileIDs=Set<String>()
    private var scope:String?
    func retain(scope:String){if self.scope != scope {states.removeAll();fileLeases.removeAll();retiredFileLeases.removeAll();retiredFileIDs.removeAll();self.scope=scope}}
    private let homePage:@MainActor () throws -> String
    private let root:String
    init(root:String,homePage:(@MainActor () throws -> String)?=nil){
        self.root=URL(fileURLWithPath:root).resolvingSymlinksInPath().path
        self.homePage=homePage ?? {
            let path=root+"/settings.json",fd=Darwin.open(path,O_RDONLY|O_NOFOLLOW)
            if fd<0 {if errno==ENOENT{return ""};throw Failure.invalid}
            let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            var info=stat();guard fstat(fd,&info)==0,info.st_mode&S_IFMT==S_IFREG,info.st_uid==geteuid(),info.st_size<=1048576 else {throw Failure.invalid}
            return try JSONDecoder().decode(AppSettings.self,from:handle.readToEnd() ?? Data()).homePage
        }
    }
    func invalidate(){states.removeAll();fileLeases.removeAll();retiredFileLeases.removeAll();retiredFileIDs.removeAll()}
    private func rememberRetiredFileLease(_ id:String) {
        guard let lease=fileLeases[id],lease.state != "current",retiredFileIDs.insert(id).inserted else {return}
        retiredFileLeases.append(id)
        while retiredFileLeases.count>512 {
            let old=retiredFileLeases.removeFirst();retiredFileIDs.remove(old)
            if fileLeases[old]?.state != "current" {fileLeases.removeValue(forKey:old)}
        }
    }
    private func id(_ value:Any?) throws -> String {guard let v=value as? String,let id=UUID(uuidString:v) else {throw Failure.invalid};return id.uuidString}
    private func sequence(_ value:Any?) throws -> UInt64 {guard let v=value as? UInt64,v>0,v<=9007199254740991 else {throw Failure.invalid};return v}
    private func mintRequest(_ command:[String:Any]) throws -> MintRequest {
        guard let profile=command["profile"] as? String,profile.isEmpty || UUID(uuidString:profile) != nil,
              let rawAuthority=command["authority"] as? [String:Any],Set(rawAuthority.keys)==["account","resource"],let authority=try? JSONDecoder().decode(BrowserAuthority.self,from:JSONSerialization.data(withJSONObject:rawAuthority)),
              Data(base64Encoded:authority.account)?.count==32,Data(base64Encoded:authority.resource)?.count==32,
              let raw=command["base"] as? [String:Any],Set(raw.keys)==["epoch","generation"],let base=try? JSONDecoder().decode(BrowserBase.self,from:JSONSerialization.data(withJSONObject:raw)),UUID(uuidString:base.epoch) != nil else {throw Failure.invalid}
        return MintRequest(authority:authority,navigationID:try id(command["navigationID"]),sequence:try sequence(command["sequence"]),profile:profile,base:base)
    }
    private func identity(_ url:URL,kind:String) throws -> Identity {
        var s=stat();guard lstat(url.path,&s)==0,s.st_mode&S_IFMT==(kind=="directory" ? S_IFDIR:S_IFREG) else {throw Failure.invalid}
        return Identity(kind:kind,path:url.path,device:String(s.st_dev),inode:String(s.st_ino),birthSeconds:String(s.st_birthtimespec.tv_sec),birthNanoseconds:String(s.st_birthtimespec.tv_nsec))
    }
    private func directory(_ url:URL) throws -> Identity {try identity(url,kind:"directory")}
    private func current(_ d:Identity)->Bool {(try? identity(URL(fileURLWithPath:d.path),kind:d.kind))==d}
    private func contained(_ url:URL,_ directory:Identity)->Bool {let p=url.path;return current(directory)&&(p==directory.path||p.hasPrefix(directory.path+"/"))}
    private func object<T:Encodable>(_ value:T) throws -> Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
    func resolve(_ command:[String:Any],scope:String,profile:String) throws -> [String:Any] {
        let fileGrantRequested=command["fileGrantVersion"] != nil
        guard !fileGrantRequested || command["fileGrantVersion"] as? Int == 1 else {throw Failure.invalid}
        let key=try id(command["navigationID"]),next=try sequence(command["sequence"])
        guard let raw=command["raw"] as? String,raw.utf8.count<=65536 else {throw Failure.invalid}
        if let old=states[key] {guard old.scope==scope,old.profile==profile,!old.closed,next>old.sequence,
            !fileGrantRequested || next>old.fileMintRetiredThrough else {throw Failure.invalid}}
        var state=states[key] ?? State(scope:scope,profile:profile,sequence:next)
        state.sequence=next;state.seed=nil
        if let grant=state.directory,!current(grant){state.closed=true;state.directory=nil;states[key]=state;throw Failure.invalid}
        states[key]=state
        let address=WebAddress.split(raw)
        guard let url=URL(string:address.url),url.user==nil,url.password==nil else {throw Failure.invalid}
        var result:[String:Any]=["outcome":"read","url":url.absoluteString]
        if ["http","https"].contains(url.scheme?.lowercased() ?? ""),let host=url.host,!host.isEmpty {
            if let credential=address.credential {state.seed=(WebFormSite(profile:profile,scheme:url.scheme!.lowercased(),host:host.lowercased(),port:url.port ?? (url.scheme=="http" ? 80:443)),credential)}
        }else if url.absoluteString==WebAddress.blank {state.directory=nil}
        else if url.isFileURL,(url.host ?? "").isEmpty {
            let pathURL=url.standardizedFileURL.resolvingSymlinksInPath()
            // Resolve only the filesystem object. Foundation drops URI
            // components here; Native WebPane loads the full requested URI.
            guard var components=URLComponents(url:pathURL,resolvingAgainstBaseURL:false),
                  let requested=URLComponents(url:url,resolvingAgainstBaseURL:false) else {throw Failure.invalid}
            components.percentEncodedQuery=requested.percentEncodedQuery
            components.percentEncodedFragment=requested.percentEncodedFragment
            guard let resolved=components.url else {throw Failure.invalid}
            let parent=url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let saved=WebAddress.normalize(try homePage())
            if saved==address.url {
                let grant=try directory(parent)
                guard contained(resolved,grant) else {throw Failure.invalid}
                state.directory=grant
            }
            guard let grant=state.directory,contained(resolved,grant) else {throw Failure.invalid}
            let file=try identity(resolved,kind:"file")
            guard current(grant) else {throw Failure.invalid}
            result["url"]=resolved.absoluteString;result["readAccess"]=grant.path
            if fileGrantRequested {
                let live=fileLeases.values.filter{$0.state=="current"}
                guard live.count<2048,live.filter({$0.grant?.navigationID==key && $0.authorityScope==scope}).count<16 else {throw Failure.invalid}
                let lease=Grant(version:1,id:UUID().uuidString,scope:state.fileScope,navigationID:key,sequence:next,profile:profile,root:root,url:resolved.absoluteString,directory:grant,file:file)
                fileLeases[lease.id]=FileLease(grant:lease,authorityScope:scope,request:try mintRequest(command))
                result["fileGrant"]=try object(lease)
            }
        }else {throw Failure.invalid}
        states[key]=state;return result
    }
    /// A granted navigation remains a distinct original lease until its exact
    /// release or navigation/account retirement. A rejected address draft must
    /// not revoke a previously accepted page or borrow a later grant.
    func fileNavigation(_ command:[String:Any],scope:String,release:Bool) throws -> [String:Any] {
        let identityKeys:Set<String>=["kind","path","device","inode","birthSeconds","birthNanoseconds"]
        guard let raw=command["grant"] as? [String:Any],Set(raw.keys)==["version","id","scope","navigationID","sequence","profile","root","url","directory","file"],
              let directory=raw["directory"] as? [String:Any],Set(directory.keys)==identityKeys,
              let file=raw["file"] as? [String:Any],Set(file.keys)==identityKeys,
              let grant=try? JSONDecoder().decode(Grant.self,from:JSONSerialization.data(withJSONObject:raw)),
              var lease=fileLeases[grant.id],lease.grant==grant,lease.authorityScope==scope,
              let state=states[grant.navigationID],state.scope==scope,state.fileScope==grant.scope,state.profile==grant.profile else {throw Failure.invalid}
        if release {lease.state="released"}
        else if lease.state=="current" && (state.closed || grant.sequence>state.sequence || !current(grant.directory) || !current(grant.file)) {lease.state="unavailable"}
        fileLeases[grant.id]=lease
        if lease.state != "current" {rememberRetiredFileLease(grant.id)}
        return ["outcome":"read","fileNavigation":["version":1,"grantID":grant.id,"scope":grant.scope,"navigationID":grant.navigationID,"sequence":grant.sequence,"state":lease.state]]
    }
    /// Negative scope proof only: this service has already invalidated every
    /// lease in the older context/key generation. No current-scope operation is
    /// performed on behalf of the original request, and no delivery is inferred.
    func obsoleteFileMint(_ command:[String:Any],scope currentScope:String,authority:BrowserAuthority,base:BrowserBase) throws -> [String:Any]? {
        let request=try mintRequest(command)
        guard self.scope==currentScope,request.authority.resource==authority.resource,request.base.epoch==base.epoch else {return nil}
        func vector(_ text:String)->[UInt64]? {let parts=text.split(whereSeparator:{$0=="|" || $0==":"});guard parts.count==4 else {return nil};let values=parts.compactMap{UInt64($0)};return values.count==4 ? values:nil}
        guard let original=vector(request.base.generation),let current=vector(base.generation),
              original[0]<current[0] || original[0]==current[0] && original[1]<current[1] else {return nil}
        return ["outcome":"read","fileMint":["version":1,"navigationID":request.navigationID,"sequence":request.sequence,"profile":request.profile,"requestAuthority":try object(request.authority),"requestBase":try object(request.base),"state":"obsolete",
            "invalidation":["version":1,"kind":"scope_invalidated","resource":authority.resource,"epoch":base.epoch,"originalContextGeneration":String(original[0]),"originalKeyGeneration":String(original[1]),"contextGeneration":String(current[0]),"keyGeneration":String(current[1])]]]
    }
    /// Read the original mint result, never a new resolve. Missing or evicted
    /// records stay UNKNOWN, not evidence that Native did not receive a packet.
    func fileMintRecovery(_ command:[String:Any],scope:String,abandon:Bool) throws -> [String:Any] {
        let request=try mintRequest(command),key=request.navigationID
        if let state=states[key] {guard state.scope==scope,state.profile==request.profile || state.closed else {throw Failure.invalid}}
        let found=fileLeases.first{$0.value.authorityScope==scope && $0.value.request==request}
        var status="unknown",fields:[String:Any]=["version":1,"navigationID":key,"sequence":request.sequence,"profile":request.profile,"requestAuthority":try object(request.authority),"requestBase":try object(request.base)]
        if abandon {
            // This is NOT State.sequence: older accepted HTTP seed and file
            // leases keep their original checks. Only unissued strong drafts
            // at/below this retired intent are denied before mutation.
            var state=states[key] ?? State(scope:scope,profile:request.profile,sequence:0)
            state.fileMintRetiredThrough=max(state.fileMintRetiredThrough,request.sequence);states[key]=state
            let recordID=found?.key ?? UUID().uuidString
            var lease=found?.value ?? FileLease(grant:nil,authorityScope:scope,request:request,state:"released",mintAbandoned:true)
            lease.state="released";lease.mintAbandoned=true;fileLeases[recordID]=lease;rememberRetiredFileLease(recordID);status="abandoned"
        }else if let lease=found?.value {
            if lease.mintAbandoned {status="abandoned"}
            else if let grant=lease.grant {status="issued";fields["fileGrant"]=try object(grant);fields["leaseState"]=lease.state}
        }
        fields["state"]=status;return ["outcome":"read","fileMint":fields]
    }
    func takeSeed(_ value:Any?,sequence expected:Any?,site:WebFormSite,scope:String)->WebCredential? {
        guard let raw=value as? String,let key=UUID(uuidString:raw)?.uuidString,
              let admitted=try? sequence(expected),var state=states[key],state.sequence==admitted,
              state.scope==scope,!state.closed,let (source,secret)=state.seed,source==site else {return nil}
        state.seed=nil;states[key]=state;return secret
    }
    func close(_ command:[String:Any],scope:String) throws {
        let key=try id(command["navigationID"]),next=try sequence(command["sequence"])
        if var state=states[key] {guard state.scope==scope,next>state.sequence else {throw Failure.invalid};state.sequence=next;state.closed=true;state.seed=nil;state.directory=nil;states[key]=state
            for (id,value) in fileLeases where value.request.navigationID==key && value.authorityScope==scope {var lease=value;lease.state="released";fileLeases[id]=lease;rememberRetiredFileLease(id)}
        }
        else {states[key]=State(scope:scope,profile:"",sequence:next,closed:true)}
    }
    private enum Failure:Error {case invalid}
}
