/// Process-lifetime coordination only. The host still owns all leases and runs
/// the real Model/Sync/Vault barriers; no business state is copied here.
@MainActor final class NativeBusinessDrain {
    enum Phase:String {case starting,ready,draining,blocked,released}
    enum Reason:String {case lastClient="last_client",parentEOF="parent_eof",guiShutdown="gui_shutdown",guiHandoff="gui_handoff"}
    enum Stage:CaseIterable,Hashable {case inFlight,sync,writes,vault,release,stop}
    typealias Step = @MainActor (Stage,Reason) async -> Bool

    private(set) var phase=Phase.starting
    private(set) var reason:Reason?
    private var flight:Task<Bool,Never>?
    private var nextStage=0
    // The updater reads this after a cancelled quit has reopened admission.
    private(set) var blockedStage: Stage?
    private var controlReplies=0
    private var exitRequested=false
    private var exitClaimed=false
    var acceptsOperations:Bool {phase == .ready}

    func ready() {
        precondition(phase == .starting)
        phase = .ready
    }

    /// The GUI retained ownership and cancelled quit before publishing a release.
    /// New edits can now arrive, so a future quit must repeat every barrier.
    func cancelGUIShutdown() -> Bool {
        guard phase == .blocked, reason == .guiShutdown, !exitRequested else { return false }
        nextStage = 0
        reason = nil
        phase = .ready
        return true
    }

    /// Close admission before the first suspension. Every concurrent caller
    /// joins this attempt, including an explicit recovery arriving in flight.
    /// Unless the GUI explicitly cancels quit, a failed attempt stays blocked
    /// and only an explicit retry may resume its failed stage.
    func run(reason requested:Reason,retryBlocked:Bool=false,step:@escaping Step) async -> Bool {
        if let flight {return await flight.value}
        if phase == .released {return true}
        guard phase == .ready || (phase == .blocked && retryBlocked) else {return false}
        if reason == nil {reason=requested}
        blockedStage = nil
        phase = .draining
        let task=Task { @MainActor in
            while nextStage<Stage.allCases.count {
                guard await step(Stage.allCases[nextStage],reason!) else {
                    blockedStage = Stage.allCases[nextStage]
                    phase = .blocked;flight=nil;return false
                }
                nextStage+=1
            }
            phase = .released;flight=nil;return true
        }
        flight=task
        return await task.value
    }

    /// A control request reserves its reply before awaiting the shared drain.
    /// Exit can be claimed once, after all those handlers have generated their
    /// replies. This is not an acknowledgement of peer/socket delivery.
    func beginControlReply() {controlReplies+=1}
    func endControlReply() -> Bool {
        precondition(controlReplies>0)
        controlReplies-=1
        return claimExit()
    }
    func requestExit() -> Bool {exitRequested=true;return claimExit()}
    private func claimExit()->Bool {
        guard phase == .released,exitRequested,controlReplies==0,!exitClaimed else {return false}
        exitClaimed=true
        return true
    }
}
