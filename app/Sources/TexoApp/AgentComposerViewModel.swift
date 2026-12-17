import Combine
import TexoCore
import Foundation

/// Session-owned editing projection of the one process-lifetime text store.
@MainActor
final class AgentComposerViewModel: ObservableObject {
    @discardableResult
    static func preserveDraft(_ text: String, for identity: String) -> Bool {
        AgentTextDraftStore.shared.preserve(text,for:identity)?.accepted ?? true
    }
    private let store: AgentTextDraftStore
    private var subscription: AnyCancellable?
    private var draftIdentity: String?
    private var boundValue: AgentTextDraftStore.Value?
    private var localBuffers: [String:String] = [:]
    private var editRevision: UInt64 = 0
    private let conflictMessage=L10n.tr("The draft changed elsewhere. Your input is preserved. Compare both versions before choosing one.")
    private let directNotifier = DirectNotifier()
    func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) { directNotifier.observe(owner, handler) }
    func removeDirectObserver(_ owner: AnyObject) { directNotifier.remove(owner) }
    @Published private var editorText="" { didSet { directNotifier.notify() } }
    @Published private(set) var draftConflict: AgentTextDraftStore.Value? { didSet { directNotifier.notify() } }
    var hasDraftConflict: Bool {draftConflict != nil}
    var draftSnapshot: AgentTextDraftStore.Value? {boundValue}
    var draft: String {
        get {editorText}
        set {_=editDraft(newValue,matching:boundValue)}
    }
    @Published private var operationError: String? { didSet { directNotifier.notify() } }
    @Published private(set) var connectionError: String? { didSet { directNotifier.notify() } }
    var feedbackError: String? {
        let errors = [connectionError, operationError].compactMap { $0 }
        return errors.isEmpty ? nil : errors.joined(separator: "：\n")
    }
    func presentError(_ error: String?) { if operationError != error { operationError = error } }
    private var recoverUnconfirmed: (() -> Void)?
    func presentConnectionError(_ error: String?) {
        if error != nil { recoverUnconfirmed?() }
        if connectionError != error { connectionError = error }
    }
    @Published var inputHeight: CGFloat = 22 { didSet { directNotifier.notify() } }

    init(store: AgentTextDraftStore? = nil) {self.store=store ?? .shared}
    /// An asynchronous editor operation may supply the original visible base.
    /// A stale base preserves its text as a buffer, never overwrites the store.
    @discardableResult
    func editDraft(_ text:String,matching base:AgentTextDraftStore.Value?) -> Bool {
        editRevision &+= 1
        guard let identity=draftIdentity,let base else {editorText=text;return true}
        if hasDraftConflict {localBuffers[identity]=text;editorText=text;return false}
        let result=store.set(text,for:identity,matching:base)
        if result.accepted {apply(store.value(for:identity));return true}
        localBuffers[identity]=text
        if draftIdentity==identity {
            boundValue=result.value;draftConflict=result.value;editorText=text;presentError(conflictMessage)
        }
        return false
    }
    private func apply(_ value: AgentTextDraftStore.Value) {
        guard draftIdentity==value.identity else {return}
        if let current=boundValue,current.identity==value.identity,
           current.storeEpoch==value.storeEpoch,current.version>value.version { return }
        boundValue=value
        if let buffer=localBuffers[value.identity] {
            draftConflict=value
            if !editorText.utf8.elementsEqual(buffer.utf8) {editorText=buffer}
            presentError(conflictMessage)
        } else {
            draftConflict=nil
            if !editorText.utf8.elementsEqual(value.text.utf8) {editorText=value.text}
        }
        // @Published can synchronously deliver a later value while it announces
        // this assignment. Restore only the already known newer projection.
        if draftIdentity==value.identity,let latest=boundValue,latest.version>value.version {apply(latest)}
    }
    func bindDraft(to identity: String) {
        guard draftIdentity != identity else { return }
        draftIdentity=identity;boundValue=nil;draftConflict=nil
        subscription=store.changes(for:identity).sink { [weak self] value in self?.apply(value) }
        apply(store.value(for:identity))
    }
    func useOriginalDraft() {
        guard let identity=draftIdentity else {return}
        localBuffers.removeValue(forKey:identity);draftConflict=nil
        apply(store.value(for:identity))
        if feedbackError==conflictMessage {presentError(nil)}
    }
    @discardableResult
    func keepLocalDraft() -> Bool {
        guard let identity=draftIdentity,let text=localBuffers[identity] else {return false}
        let result=store.set(text,for:identity,matching:store.value(for:identity))
        guard result.accepted else {return false}
        localBuffers.removeValue(forKey:identity)
        if draftIdentity==identity {draftConflict=nil;apply(store.value(for:identity))}
        if feedbackError==conflictMessage {presentError(nil)}
        return true
    }
    func append(_ addition: String) {
        let addition = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty else { return }
        guard !draft.isEmpty else { draft = addition; return }
        let separator = draft.hasSuffix("\n\n") ? "" : draft.hasSuffix("\n") ? "\n" : "\n\n"
        draft += separator + addition
    }
    /// The wire write can succeed before a later disconnect leaves delivery unknown.
    /// Restore only the same empty version produced by this submission.
    func submit(to model: AgentStreamModel) {
        guard let original = boundValue, !original.text.isEmpty else {
            _ = submit(using: model.send)
            return
        }
        guard submit(using: model.send),
              case let .user(echo)? = model.rows.last, echo.deliveryStatus == .sending else { return }
        let id = echo.id
        rememberSubmission(original) { [weak model] in
            guard let model else { return false }
            return model.rows.reversed().contains {
                guard case let .user(message) = $0, message.id == id else { return false }
                return message.deliveryStatus == .unconfirmed
            }
        }
    }

    func rememberSubmission(_ original: AgentTextDraftStore.Value, unconfirmed: @escaping () -> Bool) {
        let cleared = store.value(for: original.identity)
        guard cleared.text.isEmpty, original.version < UInt64.max,
              cleared.version == original.version + 1 else { return }
        recoverUnconfirmed = { [weak self] in
            guard let self, unconfirmed() else { return }
            self.recoverUnconfirmed = nil
            _ = self.store.set(original.text, for: original.identity, matching: cleared)
        }
    }

    /// Only clear the accepted original value, never a later edit or rebound key.
    @discardableResult
    func submit(using send: (String) -> Bool) -> Bool {
        guard !hasDraftConflict else {return false}
        let original=draft,identity=draftIdentity,base=boundValue,revision=editRevision
        guard send(original) else { return false }
        if let base {_=store.clear(ifUnchanged:base)}
        else if draftIdentity==identity,editRevision==revision,draft==original {draft=""}
        return true
    }
}
