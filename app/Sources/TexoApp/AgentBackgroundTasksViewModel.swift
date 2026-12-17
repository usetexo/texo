import Combine
import TexoCore
import Foundation

enum AgentBackgroundTaskAction {
    case approve(AgentTaskControlTarget), deny(AgentTaskControlTarget), stop(AgentTaskControlTarget)
    case send(AgentTaskControlTarget, String)
    case query(AgentTaskControlRequest)
}

struct AgentTaskControlRecovery:Equatable,Identifiable {
    var id:String {record.id}
    let record:AgentTaskControlRecord
    let draft:String?
}

/// UI projection of one session-owned input Model. No task list or writable
/// request authority is duplicated here; the stream Model supplies current tasks.
@MainActor
final class AgentBackgroundTasksViewModel: ObservableObject {
    private let directNotifier = DirectNotifier()
    func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) { directNotifier.observe(owner, handler) }
    func removeDirectObserver(_ owner: AnyObject) { directNotifier.remove(owner) }
    @Published var selectedTaskID: String? { didSet { if selectedTaskID != oldValue { directNotifier.notify() } } }
    @Published private(set) var drafts:[String:String]=[:]
    @Published private(set) var targets:[String:AgentTaskControlTarget]=[:]
    @Published private(set) var latest:[String:AgentTaskControlRecord]=[:]
    @Published private(set) var unresolved:[AgentTaskControlRecord]=[]
    @Published private(set) var recovery:[AgentTaskControlRecovery]=[]
    @Published private(set) var feedbackError:String?
    @Published private(set) var journalReady=false
    private let input=AgentTaskControlModel()
    private var tasks:[AgentBackgroundTask]=[] // committed UI projection only
    private var runtimeEpoch:String?
    private var runtimeEnabled=false
    private var ownerWindow:String?
    func configure(source:String,created:String,store:any AgentTaskControlPersisting) {input.configure(source:source,created:created,store:store);project()}
    func runtime(epoch:String?,enabled:Bool) {runtimeEpoch=epoch;runtimeEnabled=enabled;input.bind(window:ownerWindow,epoch:epoch);project()}
    func bind(window:String?) {ownerWindow=window;input.bind(window:window,epoch:runtimeEpoch);project()}
    func reconcile(_ tasks:[AgentBackgroundTask]) {
        self.tasks=tasks
        if let selectedTaskID,!tasks.contains(where:{$0.id==selectedTaskID}) {self.selectedTaskID=nil}
        project()
    }
    func setDraft(_ text:String,target:AgentTaskControlTarget) {input.setDraft(text,target:target);project()}
    func reserve(_ action:AgentBackgroundTaskAction,current:AgentBackgroundTask)->AgentTaskControlRequest? {
        guard runtimeEnabled else{return nil}
        let target:AgentTaskControlTarget,kind:String,text:String?
        switch action {
        case .approve(let t):target=t;kind="task_reply";text="allow_once"
        case .deny(let t):target=t;kind="task_reply";text="deny"
        case .stop(let t):target=t;kind="task_stop";text=nil
        case .send(let t,let v):target=t;kind=t.task.requestKind=="user_input_required" ? "task_reply":"task_send";text=v
        case .query:return nil
        }
        let value=input.reserve(target:target,current:current,action:kind,text:text);project();return value
    }
    func canQuery(_ request:AgentTaskControlRequest)->Bool {runtimeEnabled && input.origin != nil && input.records.contains(where:{$0.request==request})}
    func ingest(_ object:[String:Any]) {guard let type=object["type"] as? String,["task_control_receipt","task_control_error"].contains(type) else{return};input.ingest(object);project()}
    func storageError(_ text:String?){input.storageError(text);project()}
    func unknown(_ id:String?=nil,detail:String) {input.markUnknown(id,detail:detail);project()}
    func retryJournal(){input.retryJournal();project()}
    func blocked(_ task:AgentBackgroundTask)->Bool { !journalReady || unresolved.contains{$0.request.task_instance==task.controlInstance && $0.request.runtime_epoch==runtimeEpoch && $0.request.task_id==task.id} }
    private func project() {
        // A malformed repeated task identity must not grant a control target.
        let counts=Dictionary(tasks.map{($0.id,1)},uniquingKeysWith:+)
        let nextTargets=runtimeEnabled ? Dictionary(uniqueKeysWithValues:tasks.filter{counts[$0.id]==1}.compactMap {task in input.target(task).map{(task.id,$0)}}):[:]
        let nextDrafts=Dictionary(uniqueKeysWithValues:nextTargets.map{($0.key,input.drafts[$0.value.draftKey] ?? "")})
        var nextLatest:[String:AgentTaskControlRecord]=[:]
        for task in tasks {if let r=input.records.last(where:{$0.request.task_id==task.id && $0.request.task_instance==task.controlInstance && $0.request.runtime_epoch==runtimeEpoch}) {nextLatest[task.id]=r}}
        var changed = false
        if targets != nextTargets {targets=nextTargets;changed=true};if drafts != nextDrafts{drafts=nextDrafts;changed=true};if latest != nextLatest{latest=nextLatest;changed=true}
        let own=input.records.filter{$0.request.origin.window==ownerWindow}
        let pending=own.filter(\.unresolved);if unresolved != pending{unresolved=pending;changed=true}
        let saved=own.filter{["unknown","rejected"].contains($0.phase)}.map{AgentTaskControlRecovery(record:$0,draft:input.drafts[$0.draftKey] ?? $0.originalDraft)}
        if recovery != saved {recovery=saved;changed=true}
        let error=FeedbackText.diagnostics(input.problems.filter {key,_ in input.records.first(where:{$0.id==key}).map{$0.request.origin.window==ownerWindow} ?? true}.sorted{$0.key<$1.key}.map(\.value).joined(separator:"\n"))
        if feedbackError != (error.isEmpty ? nil:error){feedbackError=error.isEmpty ? nil:error;changed=true}
        if journalReady != input.journalReady {journalReady=input.journalReady;changed=true}
        if changed { directNotifier.notify() }
    }
}
extension AgentBackgroundTask {
    var showsApprovalControls:Bool {supportsControl && needsReply && requestKind=="approval_required"}
    var replyPlaceholder:String {requestKind=="user_input_required" ? L10n.tr("Answer this question"):L10n.tr("Add instructions")}
}
