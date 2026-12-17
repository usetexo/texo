import Foundation

/// Directory metadata is enough to discover a transcript on a new device. These
/// rows have no host/socket identity and cannot start an agent by themselves.
public enum SyncedAgentSessions {
    public static func restore(_ sidebars: [SyncedSidebar], identity: WorkspaceSyncIdentity, root: String = Paths.root()) -> [Session] {
        var seen = Set<String>()
        return sidebars.flatMap { sidebar -> [Session] in
            let publisher = MachineIdentity.relayName(id: sidebar.machine)
            let publishedIdentity = WorkspaceSyncIdentity(machine: publisher, remoteMachines: identity.remoteMachines)
            return sidebar.nodes.compactMap { node in
                guard !node.isFolder, !node.archived, node.kind == "agent_stream",
                      let canonical = publishedIdentity.canonical(node.id), !canonical.hasPrefix(identity.machine + "/"),
                      let local = identity.local(canonical), let slash = local.firstIndex(of: "/"), seen.insert(local).inserted else { return nil }
                let host = String(local[..<slash]); let raw = String(local[local.index(after: slash)...])
                let body: [String: Any] = ["id": raw, "title": node.name, "kind": "agent_stream", "created_at": 0,
                    "state": "idle", "liveness": "restorable", "command": [], "cwd": ""]
                guard let bytes = try? JSONSerialization.data(withJSONObject: body),
                      let session = try? JSONDecoder().decode(Session.self, from: bytes) else { return nil }
                return session.tagged(origin: RemoteOrigin(name: host, socket: "\(root)/run/r-\(host).sock"))
            }
        }
    }
}


/// Stable external references remain visible even when their provider index is
/// unavailable here. They are query-only placeholders, never executable sessions.
public enum SharedExternalSessions {
    public static func restore(_ projection:WorkspaceSyncProjection,identity:WorkspaceSyncIdentity,root:String = Paths.root())->[Session] {
        struct Reference:Decodable {var kind:String;var machine:String;var provider:String;var id:String}
        return projection.fields.compactMap {key,value in
            let path=WorkspaceSyncProjection.path(key)
            guard path.count==3,path[0]=="session",path[2]=="reference",
                  let reference=try? JSONDecoder().decode(Reference.self,from:value),reference.kind=="external",
                  reference.machine != identity.machine,let local=identity.local(path[1]),let slash=local.firstIndex(of:"/") else {return nil}
            let host=String(local[..<slash]),raw=String(local[local.index(after:slash)...])
            let record:[String:Any]=["id":raw,"title":"\(reference.provider) · \(reference.id)","kind":"page","page":"external-reference","state":"idle","liveness":"restorable"]
            guard let data=try? JSONSerialization.data(withJSONObject:record),let session=try? JSONDecoder().decode(Session.self,from:data) else {return nil}
            return session.tagged(origin:.init(name:host,socket:"\(root)/run/r-\(host).sock"))
        }
    }
}

extension Session {
    public var isExternalReference:Bool {if case .page("external-reference")=kind {true}else{false}}
}
