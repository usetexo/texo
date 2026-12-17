import Foundation
import Testing
@testable import TexoCore

@Suite("历史加载与原生滚动使用同一个状态机")
struct TranscriptHistoryStateMachineTests {
    typealias Machine = TranscriptScrollStateMachine

    private func request() -> (Machine, UUID) {
        var machine = Machine()
        _ = machine.send(.historyReset(hasEarlier: true), elastic: false)
        let id = UUID()
        _ = machine.send(.historyRequested(id), elastic: false)
        return (machine, id)
    }

    private func restoring(hasEarlier: Bool = true) -> (Machine, UUID) {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        _ = machine.send(.historyApplied(id, hasEarlier: hasEarlier, revision: 1), elastic: false)
        _ = machine.send(.historyLayoutReady(id, revision: 1), elastic: false)
        return (machine, id)
    }

    @Test("请求历史不夺走手势或回弹，重复点击不重复请求", arguments: Machine.State.allCases)
    func requestDuringMotion(_ motion: Machine.State) {
        var machine = Machine()
        _ = machine.send(.historyReset(hasEarlier: true), elastic: false)
        if motion == .scrolling { _ = machine.send(.gestureBegan, elastic: false) }
        if motion == .bouncing { _ = machine.send(.geometryChanged, elastic: true) }
        let id = UUID()
        let transition = machine.send(.historyRequested(id), elastic: motion == .bouncing)
        #expect(machine.state == motion)
        #expect(machine.historyState == .requesting)
        #expect(transition.actions.contains(.requestHistory(id)))
        #expect(!machine.send(.historyRequested(UUID()), elastic: false).actions.contains { if case .requestHistory = $0 { true } else { false } })
        #expect(machine.historyRequestID == id)
    }

    @Test("自动翻页一次只请求一页，失败后等显式重试")
    func automaticRequestAndFailure() {
        var machine = Machine()
        _ = machine.send(.historyReset(hasEarlier: true), elastic: false)
        _ = machine.send(.gestureBegan, elastic: false)
        let id = UUID()
        let started = machine.send(.historyRequestedAutomatically(id), elastic: false)
        #expect(started.actions.contains(.requestHistory(id)) && machine.state == .scrolling)
        _ = machine.send(.historyRequestedAutomatically(UUID()), elastic: false)
        #expect(machine.historyRequestID == id)
        _ = machine.send(.historyFailed(id), elastic: false)
        let ignored = machine.send(.historyRequestedAutomatically(UUID()), elastic: false)
        #expect(machine.historyState == .failed && !ignored.actions.contains { if case .requestHistory = $0 { true } else { false } })
        let retry = UUID()
        #expect(machine.send(.historyRequested(retry), elastic: false).actions.contains(.requestHistory(retry)))
    }

    @Test("自动翻页不打断阅读位置恢复，耗尽后也不请求", arguments: [false, true])
    func automaticRequestWhileRestoring(_ hasEarlier: Bool) {
        var (machine, old) = restoring(hasEarlier: hasEarlier)
        let ignored = machine.send(.historyRequestedAutomatically(UUID()), elastic: false)
        #expect(machine.historyState == .restoring && machine.historyRequestID == old)
        #expect(!ignored.actions.contains(.cancelHistoryAnchor))
        _ = machine.send(.historyRestored(old), elastic: false)
        let next = UUID()
        let transition = machine.send(.historyRequestedAutomatically(next), elastic: false)
        #expect(transition.actions.contains(.requestHistory(next)) == hasEarlier)
    }

    @Test("弹性越界不触发自动翻页")
    func automaticRequestDuringBounce() {
        var machine = Machine()
        _ = machine.send(.historyReset(hasEarlier: true), elastic: false)
        let ignored = machine.send(.historyRequestedAutomatically(UUID()), elastic: true)
        #expect(machine.historyState == .ready && machine.historyRequestID == nil)
        #expect(!ignored.actions.contains { if case .requestHistory = $0 { true } else { false } })
    }

    @Test("滚动和回弹交接后才捕获锚点，先提交位置再插入", arguments: [false, true])
    func pageWaitsForMotion(_ bounce: Bool) {
        var (machine, id) = request()
        _ = machine.send(.wheel, elastic: false)
        if bounce { _ = machine.send(.geometryChanged, elastic: true) }
        let arrival = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: bounce)
        #expect(machine.historyState == .waitingForIdle)
        #expect(!arrival.actions.contains(.captureHistoryAnchor(id)))
        _ = machine.send(.geometryChanged, elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        let handoff = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.state == .idle && machine.historyState == .capturingAnchor)
        let actions = handoff.actions
        #expect(actions.firstIndex(of: .commitPosition)! < actions.firstIndex(of: .release)!)
        #expect(actions.firstIndex(of: .release)! < actions.firstIndex(of: .captureHistoryAnchor(id))!)
        #expect(!actions.contains(.reconcile))
    }

    @Test("等待实时序列与等待原生交接是不同阶段")
    func sequenceBarrier() {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: false), elastic: false)
        #expect(machine.historyState == .waitingForSequence && machine.historyCanFail)
        for _ in 0..<3 { _ = machine.send(.geometryChanged, elastic: false) }
        #expect(machine.historyState == .waitingForSequence)
        let ready = machine.send(.historySequenceReady(id), elastic: false)
        #expect(machine.historyState == .capturingAnchor)
        #expect(ready.actions.contains(.cancelHistoryTimeout))
        #expect(ready.actions.contains(.captureHistoryAnchor(id)))
    }

    @Test("完整历史页等待滚动时不再接受网络超时")
    func noNetworkTimeoutAfterArrival() {
        var (machine, id) = request()
        _ = machine.send(.gestureBegan, elastic: false)
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyTimedOut(id), elastic: false)
        #expect(machine.historyState == .waitingForIdle && machine.historyRequestID == id)
    }

    @Test("失败可重试，旧回调不能更改新请求", arguments: [false, true])
    func staleCallbacks(_ timeout: Bool) {
        var (machine, old) = request()
        _ = machine.send(timeout ? .historyTimedOut(old) : .historyFailed(old), elastic: false)
        #expect(machine.historyState == .failed && !machine.historyLoading)
        let current = UUID()
        _ = machine.send(.historyRequested(current), elastic: false)
        for event: Machine.Event in [.historyPageReceived(old, sequenceReady: true), .historyFailed(old), .historyTimedOut(old), .historySequenceReady(old)] {
            let transition = machine.send(event, elastic: false)
            #expect(machine.historyState == .requesting && machine.historyRequestID == current)
            #expect(!transition.actions.contains(.captureHistoryAnchor(old)))
        }
    }

    @Test("捕获、插入、恢复按事件推进，同一页不能插入两次")
    func prependLifecycle() {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        #expect(machine.historyBlocksPositioning)
        let captured = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        #expect(machine.historyState == .applying && captured.actions.contains(.applyHistory(id)))
        let duplicate = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        #expect(!duplicate.actions.contains(.applyHistory(id)))
        let applied = machine.send(.historyApplied(id, hasEarlier: true, revision: 1), elastic: false)
        #expect(machine.historyState == .waitingForLayout && machine.historyBlocksPositioning)
        #expect(applied.actions.contains(.awaitHistoryLayout(id)))
        let rendered = machine.send(.historyLayoutReady(id, revision: 1), elastic: false)
        #expect(machine.historyState == .restoring && machine.historyLoading)
        #expect(rendered.actions.contains(.restoreHistoryAnchor(id)))
        _ = machine.send(.historyRestored(id), elastic: false)
        #expect(machine.historyState == .ready && !machine.historyLoading)
    }

    @Test("没有锚点或没有更多历史时可正常收尾", arguments: [false, true])
    func noAnchor(_ more: Bool) {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyAnchorCaptured(id, found: false), elastic: false)
        let applied = machine.send(.historyApplied(id, hasEarlier: more, revision: 1), elastic: false)
        _ = machine.send(.historyLayoutReady(id, revision: 1), elastic: false)
        #expect(machine.historyState == (more ? .ready : .exhausted))
        #expect(!applied.actions.contains(.restoreHistoryAnchor(id)))
        if !more { #expect(!machine.send(.historyRequested(UUID()), elastic: false).actions.contains { if case .requestHistory = $0 { true } else { false } }) }
    }

    @Test("历史已插入时下一页可接管尚未结束的位置恢复")
    func nextPageSupersedesAlignment() {
        var (machine, previous) = restoring()
        #expect(machine.historyLoading && machine.historyCanRequest)
        let next = UUID()
        let requested = machine.send(.historyRequested(next), elastic: false)
        #expect(machine.historyState == .requesting && machine.historyRequestID == next)
        #expect(!machine.historyCanRequest)
        #expect(requested.actions.firstIndex(of: .cancelHistoryRequest)! < requested.actions.firstIndex(of: .requestHistory(next))!)
        #expect(requested.actions.contains(.cancelHistoryAnchor))
        #expect(requested.actions.contains(.stopSampling))
        for stale: Machine.Event in [.historyRestored(previous), .historyAlignment(previous, aligned: true),
                                     .historyLayoutReady(previous, revision: 1), .historyFailed(previous)] {
            _ = machine.send(stale, elastic: false)
            #expect(machine.historyState == .requesting && machine.historyRequestID == next)
        }
        let arrived = machine.send(.historyPageReceived(next, sequenceReady: true), elastic: false)
        #expect(arrived.actions.contains(.captureHistoryAnchor(next)))
    }

    @Test("最后一页恢复期间不能再请求历史")
    func exhaustedAlignmentCannotRequest() {
        var (machine, previous) = restoring(hasEarlier: false)
        #expect(!machine.historyCanRequest)
        let ignored = machine.send(.historyRequested(UUID()), elastic: false)
        #expect(machine.historyState == .restoring && machine.historyRequestID == previous)
        #expect(!ignored.actions.contains { if case .requestHistory = $0 { true } else { false } })
    }

    @Test("恢复必须实际对齐并连续稳定，代理跳转的迟到位移重新计数")
    func restorationSettlement() {
        var (machine, id) = restoring()
        _ = machine.send(.sample(unchanged: true), elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.historyState == .restoring)
        _ = machine.send(.historyAlignment(id, aligned: true), elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        _ = machine.send(.viewportChanged, elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.historyState == .restoring)
        _ = machine.send(.historyAlignment(id, aligned: true), elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.historyState == .restoring)
        let done = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.historyState == .ready && done.actions.contains(.stopSampling))
    }

    @Test("旧画面提交不能放行新历史的锚点恢复")
    func renderBarrier() {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        _ = machine.send(.historyApplied(id, hasEarlier: true, revision: 12), elastic: false)
        for event: Machine.Event in [.historyLayoutReady(id, revision: 11), .historyLayoutReady(UUID(), revision: 12)] {
            let ignored = machine.send(event, elastic: false)
            #expect(machine.historyState == .waitingForLayout && machine.historyLoading)
            #expect(!ignored.actions.contains(.restoreHistoryAnchor(id)))
        }
        let rendered = machine.send(.historyLayoutReady(id, revision: 12), elastic: false)
        #expect(machine.historyState == .restoring && rendered.actions.contains(.restoreHistoryAnchor(id)))
    }

    @Test("锚点已稳定时，远处实时消息的布局通知不阻塞恢复")
    func distantGrowthDoesNotStarveRestoration() {
        var (machine, id) = restoring()
        _ = machine.send(.historyAlignment(id, aligned: true), elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        _ = machine.send(.geometryChanged, elastic: false)
        _ = machine.send(.sample(unchanged: true), elastic: false)
        #expect(machine.historyState == .ready && !machine.historyLoading)
    }

    @Test("等待新布局时的导航使旧恢复失效，布局仍可正常完成")
    func navigateBeforeRender() {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        _ = machine.send(.historyApplied(id, hasEarlier: true, revision: 12), elastic: false)
        _ = machine.send(.gestureBegan, elastic: false)
        let rendered = machine.send(.historyLayoutReady(id, revision: 12), elastic: false)
        #expect(machine.historyState == .ready && machine.state == .scrolling)
        #expect(!rendered.actions.contains(.restoreHistoryAnchor(id)))
    }

    @Test("用户重新滚动或显式跳底会结束旧历史恢复")
    func interruption() {
        for event: Machine.Event in [.gestureBegan, .wheel, .jumpRequested, .navigationMoved] {
            var (machine, id) = restoring()
            if event == .wheel {
                _ = machine.send(event, elastic: false)
                _ = machine.send(.liveMoved, elastic: false)
                _ = machine.send(.navigationMoved, elastic: false)
            } else { _ = machine.send(event, elastic: false) }
            #expect(machine.historyState == .ready)
            #expect(!machine.send(.historyRestored(id), elastic: false).actions.contains(.restoreHistoryAnchor(id)))
        }
    }

    @Test("插入过程中到达的新导航不会被迟到的恢复动作覆盖")
    func inputDuringApply() {
        var (machine, id) = request()
        _ = machine.send(.historyPageReceived(id, sequenceReady: true), elastic: false)
        _ = machine.send(.historyAnchorCaptured(id, found: true), elastic: false)
        _ = machine.send(.gestureBegan, elastic: false)
        let applied = machine.send(.historyApplied(id, hasEarlier: true, revision: 1), elastic: false)
        _ = machine.send(.historyLayoutReady(id, revision: 1), elastic: false)
        #expect(machine.historyState == .ready && machine.state == .scrolling)
        #expect(!applied.actions.contains(.restoreHistoryAnchor(id)))
    }

    @Test("快照重置使旧页与旧恢复完成事件失效")
    func reset() {
        var (machine, id) = restoring()
        _ = machine.send(.historyReset(hasEarlier: false), elastic: false)
        for event: Machine.Event in [.historyRestored(id), .historyPageReceived(id, sequenceReady: true), .historyApplied(id, hasEarlier: true, revision: 1)] {
            _ = machine.send(event, elastic: false)
            #expect(machine.historyState == .exhausted && machine.historyRequestID == nil)
        }
    }

    @Test("视图卸载结束恢复，但不冒充网络取消")
    func detach() {
        var (loading, requestID) = request()
        _ = loading.send(.detached, elastic: false)
        #expect(loading.historyState == .requesting && loading.historyRequestID == requestID)
        var (restoringMachine, _) = restoring(hasEarlier: false)
        _ = restoringMachine.send(.detached, elastic: false)
        #expect(restoringMachine.historyState == .exhausted)
    }

    @MainActor
    @Test("无视图时同一队列应用历史，不等待不存在的原生锚点")
    func unmountedSession() {
        let session = TranscriptScrollSession()
        let id = UUID()
        var applied = 0
        session.modelEffect = { action in
            if case .applyHistory(let request) = action {
                applied += 1
                session.send(.historyApplied(request, hasEarlier: false, revision: 1))
            }
        }
        session.send(.historyReset(hasEarlier: true))
        session.send(.historyRequested(id))
        session.send(.historyPageReceived(id, sequenceReady: true))
        #expect(applied == 1 && session.machine.historyState == .exhausted)
    }

    @MainActor
    @Test("捕获锚点回调中的同步输入先完成，再重新捕获和插入")
    func reentrantCapture() {
        let session = TranscriptScrollSession()
        let id = UUID()
        var captures = 0
        var applies = 0
        let owner = session.bindView(elastic: { false }) { action in
            if case .captureHistoryAnchor(let request) = action {
                captures += 1
                if captures == 1 { session.send(.wheel) }
                session.send(.historyAnchorCaptured(request, found: true))
            } else if case .awaitHistoryLayout(let request) = action {
                session.send(.historyLayoutReady(request, revision: 1))
            }
        }
        session.modelEffect = { action in
            if case .applyHistory(let request) = action {
                applies += 1
                session.send(.historyApplied(request, hasEarlier: true, revision: 1))
            }
        }
        session.send(.historyReset(hasEarlier: true))
        session.send(.historyRequested(id))
        session.send(.historyPageReceived(id, sequenceReady: true))
        #expect(captures == 1 && applies == 0 && session.machine.historyState == .waitingForIdle)
        session.send(.sample(unchanged: true))
        session.send(.sample(unchanged: true))
        #expect(captures == 2 && applies == 1 && session.machine.historyState == .restoring)
        session.unbindView(owner)
    }

    @MainActor
    @Test("视图交接后旧所有者事件失效，不重新获取滚动所有权")
    func staleView() {
        let session = TranscriptScrollSession()
        let first = session.bindView(elastic: { false }, effect: { _ in })
        session.send(.gestureBegan, owner: first)
        let second = session.bindView(elastic: { false }, effect: { _ in })
        session.send(.gestureBegan, owner: first)
        #expect(session.machine.state == .idle)
        session.send(.gestureBegan, owner: second)
        session.unbindView(first)
        #expect(session.machine.state == .scrolling)
        session.unbindView(second)
        #expect(session.machine.state == .idle)
    }
}
