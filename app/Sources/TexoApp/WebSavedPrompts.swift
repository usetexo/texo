import TexoCore
import CryptoKit
import Foundation

/// Finite Web commands over the original process-wide Native library. Only
/// UUIDs, payload digests and outcomes live here; prompt bodies stay in its Store.
@MainActor final class WebSavedPrompts {
    struct Binding {
        let nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String
        var json:[String:Any] {["nativeEpoch":nativeEpoch,"resource":resource,"client":client,"window":window,"document":document,"source":source,"workspace":workspace]}
    }
    private struct Receipt {
        let binding:Binding,requestID:String,digest:String,kind:String,outcome:String,promptID:String?
        var json:[String:Any] {["requestID":requestID,"originalEpoch":binding.nativeEpoch,"window":binding.window,"kind":kind,"outcome":outcome,"promptID":promptID as Any? ?? NSNull(),"digest":digest,"originalScope":binding.json]}
    }
    private let library:SavedPromptLibrary
    private var receipts:[String:Receipt]=[:]
    init(library:SavedPromptLibrary = .shared){self.library=library}
    private func fields(_ value:[String:Any],_ keys:Set<String>)throws {guard Set(value.keys)==keys else{throw CocoaError(.coderInvalidValue)}}
    private func uuid(_ value:Any?)throws->String {guard let text=value as? String,let id=UUID(uuidString:text),id.uuidString.lowercased()==text else{throw CocoaError(.coderInvalidValue)};return text}
    private func scope(_ input:Any?,_ binding:Binding)throws {
        guard let input=input as? [String:Any],NSDictionary(dictionary:input).isEqual(to:binding.json) else{throw CocoaError(.fileReadUnknown)}
    }
    func handle(_ binding:Binding,command:[String:Any])throws->[String:Any] {
        guard let action=command["action"] as? String else{throw CocoaError(.coderInvalidValue)}
        var receipt:Receipt?
        switch action {
        case "read":try fields(command,["action"])
        case "reload":try fields(command,["action"]);try? library.reload()
        case "query":
            try fields(command,["action","requestID","originalEpoch"])
            let request=try uuid(command["requestID"]),original=try uuid(command["originalEpoch"])
            if let previous=receipts[request] {
                guard previous.binding.nativeEpoch==original,previous.binding.window==binding.window,
                      previous.binding.client==binding.client,previous.binding.source==binding.source,previous.binding.workspace==binding.workspace else{throw CocoaError(.fileReadUnknown)}
                receipt=previous
            }
        case "execute":
            try fields(command,["action","requestID","scope","operation"]);try scope(command["scope"],binding)
            let request=try uuid(command["requestID"])
            guard let operation=command["operation"] as? [String:Any],let kind=operation["kind"] as? String else{throw CocoaError(.coderInvalidValue)}
            var id:UUID?
            if kind=="save" {
                try fields(operation,["kind","id","title","text"])
                if !(operation["id"] is NSNull){id=UUID(uuidString:try uuid(operation["id"]))}
                guard let title=operation["title"] as? String,let text=operation["text"] as? String,
                      title.utf8.count<=65536,text.utf8.count<=1048576 else{throw CocoaError(.coderInvalidValue)}
            } else if kind=="delete" {try fields(operation,["kind","id"]);id=UUID(uuidString:try uuid(operation["id"]))}
            else {throw CocoaError(.coderInvalidValue)}
            let parts=[binding.nativeEpoch,binding.resource,binding.client,binding.window,binding.document,binding.source,binding.workspace,kind,
                       operation["id"] as? String ?? "",operation["title"] as? String ?? "",operation["text"] as? String ?? ""]
            let bytes=Data(parts.map{String($0.utf8.count)+":"+$0}.joined(separator:"|").utf8)
            let digest=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
            if let previous=receipts[request] {
                guard previous.digest==digest,previous.binding.window==binding.window,previous.binding.client==binding.client,
                      previous.binding.document==binding.document,previous.binding.source==binding.source,previous.binding.workspace==binding.workspace else{throw CocoaError(.fileReadUnknown)}
                receipt=previous
            } else {
                // Capacity never evicts an accepted UUID and never executes it.
                guard receipts.count<4096 else{throw CocoaError(.fileWriteOutOfSpace)}
                var outcome="saved",promptID:String?
                do {
                    if kind=="save" {promptID=try library.save(id:id,title:operation["title"] as! String,text:operation["text"] as! String).uuidString.lowercased()}
                    else {try library.delete(id!);promptID=id!.uuidString.lowercased()}
                } catch {outcome="rejected"}
                let value=Receipt(binding:binding,requestID:request,digest:digest,kind:kind,outcome:outcome,promptID:promptID)
                receipts[request]=value;receipt=value
            }
        default:throw CocoaError(.coderInvalidValue)
        }
        return ["scope":binding.json,"library":["prompts":library.prompts.map{["id":$0.id.uuidString.lowercased(),"title":$0.title,"text":$0.text]},
                "error":library.loadError == nil ? NSNull():"常用 prompt 未能读取，请重新读取后重试。" as Any],"operation":receipt?.json as Any? ?? NSNull()]
    }
}
