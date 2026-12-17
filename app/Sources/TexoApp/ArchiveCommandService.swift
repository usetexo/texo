import Foundation
import TexoCore

/// Archive-only adapter over the actual native owning Model. It does not own
/// sessions, account layout, documents or remote operations. No UI is activated.
@MainActor
final class ArchiveCommandService {
    private struct Prepared {
        let intent: ArchiveCommandJournal.Intent
        let session: Session
        let folders: Set<String>
        let documentOwners: [String: String]
        let expires: Date
    }
    private var prepared: [String: Prepared] = [:]
    private var busy = Set<String>()
    private var accountEpoch = UUID().uuidString
    var sourceEpoch: String { accountEpoch }
    func invalidateAccountScope() { accountEpoch=UUID().uuidString;prepared.removeAll() }
    private let journal = ArchiveCommandJournal()
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message=message }
        var errorDescription: String? { message }
    }
    private func nativeID(_ key: String) -> String {
        key.hasPrefix("local/") ? String(key.dropFirst(6)) : key
    }
    private func sameTarget(_ a: Session, _ b: Session) -> Bool {
        a.id==b.id && a.createdAt==b.createdAt && a.kind==b.kind && a.origin==b.origin
            && a.hostIdentity==b.hostIdentity && a.archived==b.archived
    }
    private func key(_ session: Session) -> String { "\(session.origin?.name ?? "local")/\(session.rawID)" }
    private func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
    private func item(_ session: Session, model: WorkspaceModel,
                      documents: [String: [AgentDocument]]) -> [String: Any] {
        let location = try? model.archiveSidebarRecord(session.id)
        let owner = model.workspaces.owner(of: session.id) ?? location?.locations.first?.workspace
        let folder = owner.flatMap { model.workspaces[$0]?.layout.placement[session.id] }
            ?? location?.locations.first?.folder
        let docs = (documents[session.id] ?? []).map { document -> [String: Any] in
            var parts = URLComponents(string: document.url); parts?.user=nil; parts?.password=nil
            return ["id":document.id, "title":document.title, "url":parts?.string ?? "",
                    "saved":document.isSaved, "key":document.session.map(key) as Any? ?? NSNull(),
                    "workspace":document.session.flatMap { model.workspaces.owner(of:$0.id) } as Any? ?? NSNull()]
        }
        return ["key":key(session), "machine":session.origin?.name ?? "local", "session":session.rawID,
                "name":session.displayName, "archived":session.archived, "kind":session.kind.tag,
                "program":session.program, "state":String(describing:session.state), "created":session.createdAt,
                "workspace":owner as Any? ?? NSNull(), "folderID":folder as Any? ?? NSNull(),
                "workspaceName":owner.flatMap { model.workspaces[$0]?.name } as Any? ?? NSNull(),
                "note":model.archivedNoteText(session.id), "documents":docs,
                "pending":model.pendingRemoteArchiveIDs.contains(session.id),
                "connected":model.archiveConnectedSources.contains(session.origin?.name ?? ""),
                "managed":true]
    }
    private func resource(_ session: Session, model: WorkspaceModel) async throws -> String? {
        try await model.archiveResource(machine:session.origin?.name ?? "local")
    }
    func handle(_ command: [String: Any], model: WorkspaceModel,
                validate: @escaping @MainActor () throws -> Void = {}) async -> [String: Any] {
        let epoch=accountEpoch
        @MainActor func check() throws {
            guard epoch==accountEpoch else {throw Failure("原账号来源已变化，原请求仍保留。")}
            try validate()
        }
        var admitted = false
        var rejectable: ArchiveCommandJournal.Intent?
        do {
            try check()
            let action=command["action"] as? String ?? ""
            if action == "list" {
                let docs=model.agentDocumentsBySession()
                return ["outcome":"read", "items":model.archivedSessions.map { item($0,model:model,documents:docs) },
                        "layoutAvailable":true,"availableMachines":model.archiveConnectedSources.map {$0.isEmpty ? "local" : $0}]
            }
            if action == "query" {
                guard let id=command["requestID"] as? String, let receipt=try journal.read(id) else {
                    return ["outcome":"unknown", "message":"没有找到原请求收据；请核对原对象，不要重复操作。"]
                }
                if let expected=receipt.intent.resource {
                    guard try await model.archiveResource(machine:receipt.intent.machine)==expected else {
                        throw Failure("原来源身份尚未确认，不能采用其他来源的结果。")
                    }
                }
                try check()
                var result: [String: Any] = ["outcome":receipt.outcome, "receipt":try object(receipt)]
                if let current=model.session(withID:receipt.intent.target) {
                    guard current.createdAt == receipt.intent.created else {throw Failure("原对象已被替换，保留原请求待核对。")}
                    if let expected=receipt.intent.resource {
                        guard try await resource(current,model:model)==expected else {throw Failure("来源身份已变化，不能采纳其他来源的结果。")}
                    }
                    result["observed"]=item(current,model:model,documents:model.agentDocumentsBySession())
                }
                try check()
                return result // Unknown receipts are never inferred successful or replayed.
            }
            if action == "execute" {
                let data=try JSONSerialization.data(withJSONObject:command["intent"] ?? NSNull())
                let intent=try JSONDecoder().decode(ArchiveCommandJournal.Intent.self,from:data)
                if let old=try journal.read(intent.requestID) {
                    guard old.intent==intent else {throw Failure("原请求内容不一致，未执行。")}
                    return ["outcome":old.outcome,"receipt":try object(old)]
                }
                guard let frozen=prepared[intent.requestID], frozen.expires>Date(),
                      !busy.contains(intent.target) else {throw Failure("确认已过期或该对象仍有操作待核对，请重新查看原对象。")}
                var expected=frozen.intent
                expected.moveDocuments=intent.moveDocuments; expected.folder=intent.folder
                guard expected==intent, (!intent.moveDocuments || intent.operation == "archive"),
                      intent.folder == nil || (intent.moveDocuments && frozen.folders.contains(intent.folder!)),
                      let current=model.session(withID:intent.target), sameTarget(current,frozen.session)
                else {throw Failure("原会话或资料落点已变化，未执行；请重新查看并确认。")}
                rejectable=intent
                busy.insert(intent.target)
                defer {busy.remove(intent.target)}
                guard try await resource(current,model:model)==intent.resource,
                      model.session(withID:intent.target).map({sameTarget($0,current)}) == true,
                      model.workspaces.owner(of:intent.target)==intent.workspace || current.archived
                else {throw Failure("来源或原落点已变化，未执行。")}
                try check()
                if intent.moveDocuments {
                    guard intent.workspace.flatMap({model.workspaces[$0]}) != nil,
                          intent.folder == nil || intent.workspace.flatMap({model.workspaces[$0]?.layout.folder(intent.folder!)}) != nil,
                          frozen.documentOwners.count==intent.documents.count,
                          model.documentSessions(for:intent.target).map(\.id).sorted()==intent.documents.sorted(),
                          frozen.documentOwners.allSatisfy({ model.workspaces.owner(of:$0.key)==$0.value })
                    else {throw Failure("资料或目标分组已变化，未执行。")}
                }
                _ = try journal.begin(intent) // Durable admission before the first mutation.
                admitted=true; prepared.removeValue(forKey:intent.requestID)
                switch intent.operation {
                case "archive", "restore":
                    guard await model.setArchived(intent.operation == "archive",session:intent.target,isCurrent:{(try? check()) != nil}) else {
                        throw Failure("来源机器尚未确认结果；原请求已保留，只能核对。")
                    }
                    if intent.moveDocuments {
                        for document in intent.documents {
                            try check()
                            try await model.moveArchiveDocument(document,expectedWorkspace:frozen.documentOwners[document]!,workspace:intent.workspace!,folder:intent.folder)
                        }
                    }
                case "delete":
                    guard await model.deleteArchiveRecord(intent.target,isCurrent:{(try? check()) != nil}) else {throw Failure("尚未确认删除结果，请核对原对象。")}
                default: throw Failure("不支持的归档操作。")
                }
                try check()
                guard await model.flushWorkspaceWrites() else {throw Failure("来源操作已发送，本机布局保存尚未确认；请核对原请求。")}
                try check()
                let receipt=ArchiveCommandJournal.Receipt(intent:intent,outcome:"saved")
                try journal.write(receipt)
                return ["outcome":"saved","receipt":try object(receipt)]
            }
            guard let target=command["target"] as? String,
                  let session=model.session(withID:nativeID(target)), !session.isExternalReference else {
                throw Failure("原会话不存在或须在来源应用操作，请刷新原机器。")
            }
            if action == "history" {
                guard session.archived else {throw Failure("这条会话已不在归档中，请重新查询。")}
                var rows: [[String: Any]]=[]
                let source: String
                if case .agentStream=session.kind {
                    if !(await model.archiveSupportsSavedHistory(session)) {
                        let messages=await AgentStreamModel.archivedMessages(sessionID:session.id,access:model.agentHistoryAccess(for:session))
                        let cached=messages.enumerated().map { i,m in ["id":String(i),"role":m.role == .user ? "You" : "Agent",
                            "text":m.text+(m.tool.map {"\n\($0.name)：\($0.summary)\n\($0.output)"} ?? "")] }
                        try check()
                        return ["outcome":"read","target":target,"rows":cached,
                            "source":"仅本机已有缓存；来源未连接或不支持只读历史，完整性尚未确认；未启动 Agent"]
                    }
                    let before=(command["before"] as? NSNumber)?.uint64Value
                    let epoch=command["epoch"] as? String
                    let page=try JSONSerialization.jsonObject(with:await model.readArchiveHistory(session,epoch:epoch,before:before)) as? [String:Any]
                    guard let events=page?["events"] as? [[String:Any]],let actualEpoch=page?["epoch"] as? String,
                          epoch == nil || epoch==actualEpoch else {throw Failure("历史来源已变化，请重新选择原对象。")}
                    rows=events.compactMap { event in
                        guard let sequence=event["seq"] as? NSNumber else {return nil}
                        let type=event["type"] as? String ?? ""
                        guard ["user_message","assistant_message","reasoning","tool_started","tool_completed","tool_output","notice","turn_failed"].contains(type) else {return nil}
                        let text=(event["text"] as? String) ?? (event["message"] as? String) ?? ""
                        let tool=[event["name"] as? String,event["summary"] as? String,event["output"] as? String].compactMap {$0}.joined(separator:"\n")
                        guard !text.isEmpty || !tool.isEmpty else {return nil}
                        return ["id":sequence.stringValue,"role":type == "user_message" ? "You" : "Agent","text":[text,tool].filter {!$0.isEmpty}.joined(separator:"\n")]
                    }
                    try check()
                    return ["outcome":"read","target":target,"rows":rows,"source":"来源机器保存的事件日志；未连接或启动 Agent",
                            "epoch":actualEpoch,"before":page?["before"] ?? NSNull()]
                } else {
                    rows=try await model.archivedTranscript(session.id).enumerated().map { i,t in
                        ["id":String(i),"role":t.role == "user" ? "You" : "Agent",
                         "text":(t.text ?? "")+(t.tools ?? []).map { "\n\($0.name)：\($0.summary ?? "")" }.joined()]
                    }
                    source="来源机器保存的对话（最多 200 轮）；未启动 Agent"
                }
                try check()
                return ["outcome":"read","target":target,"rows":rows,"source":source]
            }
            guard action == "prepare", let operation=command["operation"] as? String,
                  ["archive","restore","delete"].contains(operation), !busy.contains(session.id),
                  operation == "archive" ? !session.archived : session.archived else {throw Failure("原会话状态已变化，请重新查询。")}
            if operation == "delete", !model.archiveConnectedSources.contains(session.origin?.name ?? "") {
                throw Failure("来源机器未连接，未发送删除；请连接原机器后再确认。")
            }
            let scope=try await resource(session,model:model)
            try check()
            guard model.session(withID:session.id).map({sameTarget($0,session)}) == true else {throw Failure("原会话已变化，请重新查看。")}
            let docs=model.documentSessions(for:session.id)
            let owner=model.workspaces.owner(of:session.id)
            let intent=ArchiveCommandJournal.Intent(requestID:UUID().uuidString.lowercased(),target:session.id,
                machine:session.origin?.name ?? "local",session:session.rawID,created:session.createdAt,resource:scope,
                operation:operation,workspace:owner,documents:docs.map(\.id))
            let folders=owner.flatMap {model.workspaces[$0]}?.layout.folders ?? []
            let owners=Dictionary(uniqueKeysWithValues:docs.compactMap { d in model.workspaces.owner(of:d.id).map {(d.id,$0)} })
            prepared=prepared.filter {$0.value.expires>Date()}
            prepared[intent.requestID]=Prepared(intent:intent,session:session,folders:Set(folders.map(\.id)),
                documentOwners:owners,expires:Date().addingTimeInterval(600))
            return ["outcome":"read","intent":try object(intent),"item":item(session,model:model,documents:model.agentDocumentsBySession()),
                    "folders":folders.map {["id":$0.id,"name":$0.name]},
                    "canMoveDocuments":!docs.isEmpty && owners.count==docs.count && owner != nil]
        } catch {
            if !admitted, let rejectable, let receipt=try? object(ArchiveCommandJournal.Receipt(intent:rejectable,outcome:"rejected")) {
                return ["outcome":"rejected","message":error.localizedDescription,"receipt":receipt]
            }
            return ["outcome":admitted ? "unknown" : "rejected", "message":error.localizedDescription]
        }
    }
}
