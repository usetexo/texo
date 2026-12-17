import Testing
@testable import TexoCore

@Suite("聊天原生滚动状态转移")
struct TranscriptScrollStateMachineTests {
    typealias Machine = TranscriptScrollStateMachine
    typealias State = Machine.State
    typealias Event = Machine.Event
    typealias Action = Machine.Action

    private func machine(in state: State) -> Machine {
        var result = Machine()
        switch state {
        case .idle: break
        case .scrolling: _ = result.send(.wheel, elastic: false)
        case .bouncing: _ = result.send(.geometryChanged, elastic: true)
        }
        return result
    }

    @Test("新输入从任何状态接管，活跃状态之间不释放缓冲", arguments: State.allCases)
    func inputTakesOver(_ initial: State) {
        for event: Event in [.gestureBegan, .gestureChanged, .wheel, .liveBegan] {
            var state = machine(in: initial)
            let change = state.send(event, elastic: true)
            #expect(change.from == initial && change.to == .scrolling)
            #expect(change.actions.contains(.cancelPositioning))
            #expect(change.actions.contains(.acquire) == (initial == .idle))
            #expect(!change.actions.contains(.release))
        }
    }

    @Test("惯性在范围内滚动，越界进入回弹且不反复切换所有权", arguments: State.allCases)
    func momentum(_ initial: State) {
        for elastic in [false, true] {
            var state = machine(in: initial)
            let change = state.send(.momentumBegan, elastic: elastic)
            #expect(change.to == (elastic || initial == .bouncing ? .bouncing : .scrolling))
            #expect(state.momentumActive && !state.tracking)
            #expect(!change.actions.contains(.recordNavigation))
            #expect(!change.actions.contains(.release))
            #expect(!change.actions.contains(.startSampling))
        }
    }

    @Test("结束事件不直接变为空闲，越界时进入回弹")
    func endings() {
        for event: Event in [.gestureEnded, .gestureCancelled, .momentumEnded, .liveEnded] {
            for elastic in [false, true] {
                var state = machine(in: .scrolling)
                let change = state.send(event, elastic: elastic)
                #expect(change.to == (elastic ? .bouncing : .scrolling))
                #expect(!change.actions.contains(.release))
                #expect(!change.actions.contains(.recordNavigation))
                #expect(change.actions.contains(.recordEnd) == (event == .liveEnded))
            }
        }
    }

    @Test("手势、原生跟踪、惯性活跃时，静止采样不能抢走控制权")
    func phaseOwnership() {
        for event: Event in [.gestureBegan, .liveBegan, .momentumBegan] {
            var state = Machine()
            _ = state.send(event, elastic: false)
            for _ in 0..<10 {
                let change = state.send(.sample(unchanged: true), elastic: false)
                #expect(change.to == .scrolling)
                #expect(!change.actions.contains(.release))
            }
        }
    }

    @Test("手势结束后接续惯性，原生结束通知不能清掉仍在继续的惯性")
    func gestureToMomentum() {
        var state = Machine()
        var actions = state.send(.gestureBegan, elastic: false).actions
        actions += state.send(.liveBegan, elastic: false).actions
        actions += state.send(.gestureEnded, elastic: false).actions
        actions += state.send(.momentumBegan, elastic: false).actions
        actions += state.send(.liveEnded, elastic: false).actions
        for _ in 0..<4 { actions += state.send(.sample(unchanged: true), elastic: false).actions }
        #expect(state.state == .scrolling && state.momentumActive)
        #expect(actions.filter { $0 == .acquire }.count == 1)
        #expect(actions.filter { $0 == .beginNavigation }.count == 1)
        #expect(!actions.contains(.release))
        _ = state.send(.momentumEnded, elastic: false)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .scrolling)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .idle)
    }

    @Test("回弹经过合法范围或继续改变几何，不能提前交接")
    func springHandoff() {
        var state = machine(in: .bouncing)
        #expect(state.send(.viewportChanged, elastic: false).to == .bouncing)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .bouncing)
        #expect(state.send(.viewportChanged, elastic: true).to == .bouncing)
        #expect(state.send(.sample(unchanged: true), elastic: true).to == .bouncing)
        _ = state.send(.geometryChanged, elastic: false)
        _ = state.send(.sample(unchanged: false), elastic: false)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .bouncing)
        let release = state.send(.sample(unchanged: true), elastic: false)
        #expect(release.to == .idle)
        #expect(release.actions == [.stopSampling, .commitPosition, .release, .reconcile])
    }

    @Test("文档重估造成越界再恢复时，不能沿用越界前的稳定计数")
    func geometryOnlyReentry() {
        var state = machine(in: .scrolling)
        _ = state.send(.sample(unchanged: true), elastic: false)
        _ = state.send(.geometryChanged, elastic: true)
        _ = state.send(.geometryChanged, elastic: false)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .bouncing)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .idle)
    }

    @Test("惯性阶段的原生开始通知不冒充新的手势接管回弹")
    func nativeMomentumStart() {
        var state = machine(in: .bouncing)
        _ = state.send(.momentumBegan, elastic: true)
        let start = state.send(.liveBegan, elastic: true)
        #expect(start.to == .bouncing && !state.tracking && state.momentumActive)
        #expect(!start.actions.contains(.beginNavigation))
    }

    @Test("回弹和几何更新不制造阅读导航，新输入可以重新接管")
    func anchorOwnership() {
        var state = machine(in: .bouncing)
        for event: Event in [.geometryChanged, .viewportChanged, .liveMoved, .liveEnded, .momentumChanged] {
            let change = state.send(event, elastic: false)
            #expect(!change.actions.contains(.recordNavigation))
        }
        _ = state.send(.wheel, elastic: true)
        _ = state.send(.viewportChanged, elastic: true)
        let navigation = state.send(.liveMoved, elastic: true)
        #expect(navigation.actions.contains(.recordNavigation))
        #expect(!state.send(.liveMoved, elastic: true).actions.contains(.recordNavigation))
    }

    @Test("无阶段滚轮有稳定收尾，连续静止输入重新计数")
    func unbracketedWheel() {
        var state = Machine()
        _ = state.send(.wheel, elastic: false)
        _ = state.send(.sample(unchanged: true), elastic: false)
        _ = state.send(.wheel, elastic: false)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .scrolling)
        #expect(state.send(.sample(unchanged: true), elastic: false).to == .idle)
        #expect(!state.hasNavigationInput)
    }

    @Test("布局变化不等于导航，空闲越界也要保护视口")
    func geometry() {
        var state = Machine()
        #expect(state.send(.geometryChanged, elastic: false).actions == [.reconcile])
        let stretched = state.send(.geometryChanged, elastic: true)
        #expect(stretched.to == .bouncing && stretched.actions.contains(.acquire))
        #expect(!stretched.actions.contains(.recordNavigation))
        let backInRange = state.send(.geometryChanged, elastic: false)
        #expect(backInRange.to == .bouncing && backInRange.actions.contains(.startSampling))
    }

    @Test("拆卸清空阶段、停止观察并且最多释放一次", arguments: State.allCases)
    func teardown(_ initial: State) {
        var state = machine(in: initial)
        let detached = state.send(.detached, elastic: true)
        #expect(detached.to == .idle)
        #expect(detached.actions.contains(.release) == (initial != .idle))
        #expect(detached.actions.contains(.detach))
        #expect(!state.tracking && !state.momentumActive && !state.hasNavigationInput)
        #expect(!state.send(.detached, elastic: false).actions.contains(.release))
    }
}
