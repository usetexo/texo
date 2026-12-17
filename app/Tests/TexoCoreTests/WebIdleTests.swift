import Foundation
import Testing

@testable import TexoCore

@Suite("网页 tab 的闲置回收")
struct WebIdleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let timeout: TimeInterval = 30 * 60

    private func candidate(
        _ id: String,
        idleMinutes: Double,
        discarded: Bool = false,
        restorable: Bool = true
    ) -> WebIdleCandidate {
        WebIdleCandidate(
            id: id,
            lastActive: now.addingTimeInterval(-idleMinutes * 60),
            discarded: discarded,
            restorable: restorable
        )
    }

    @Test("闲够了的收，没闲够的不动")
    func onlyTheIdleOnesGo() {
        let expired = WebIdle.expired(
            [candidate("old", idleMinutes: 45), candidate("fresh", idleMinutes: 5)],
            visible: [], now: now, timeout: timeout
        )
        #expect(expired == ["old"])
    }

    @Test("正看着的那个永远不收")
    func theSelectedOneStays() {
        let expired = WebIdle.expired(
            [candidate("reading", idleMinutes: 60)],
            visible: ["reading"], now: now, timeout: timeout
        )
        #expect(expired.isEmpty)
    }

    @Test("收过的不再收第二遍")
    func discardedOnesAreNotPickedAgain() {
        let expired = WebIdle.expired(
            [candidate("gone", idleMinutes: 90, discarded: true)],
            visible: [], now: now, timeout: timeout
        )
        #expect(expired.isEmpty)
    }

    @Test("没东西可复原的不收")
    func unrestorableOnesStay() {
        let expired = WebIdle.expired(
            [candidate("blank", idleMinutes: 90, restorable: false)],
            visible: [], now: now, timeout: timeout
        )
        #expect(expired.isEmpty)
    }

    @Test("关掉之后一个都不收")
    func turningItOffMeansNothingIsCollected() {
        let candidates = [candidate("old", idleMinutes: 600)]
        #expect(WebIdle.expired(candidates, visible: [], now: now, timeout: nil).isEmpty)
        #expect(WebIdle.expired(candidates, visible: [], now: now, timeout: 0).isEmpty)
        #expect(WebIdle.expired(candidates, visible: [], now: now, timeout: -60).isEmpty)
    }

    @Test("刚好到点就算闲够了")
    func theBoundaryCounts() {
        let expired = WebIdle.expired(
            [candidate("exact", idleMinutes: 30)],
            visible: [], now: now, timeout: timeout
        )
        #expect(expired == ["exact"], "设成 30 分钟，闲置整 30 分钟就该走")
    }
}

@Suite("内存吃紧时把闲置门槛压短")
struct WebIdlePressureTests {
    private let hour: TimeInterval = 60 * 60

    @Test("不紧的时候用用户设的那个")
    func normalKeepsTheConfiguredTimeout() {
        #expect(WebIdle.timeout(base: hour, pressure: .normal) == hour)
    }

    @Test("紧了就压短")
    func pressureShortensIt() {
        #expect(WebIdle.timeout(base: hour, pressure: .warning) == TimeInterval(300))
        #expect(WebIdle.timeout(base: hour, pressure: .critical) == TimeInterval(60))
    }

    @Test("**只压短，不拉长**")
    func pressureNeverExtends() {
        let minute: TimeInterval = 60
        #expect(WebIdle.timeout(base: minute, pressure: .warning) == minute)
        #expect(WebIdle.timeout(base: minute, pressure: .critical) == minute)
    }

    @Test("关掉了就是关掉了，压力再大也不越过")
    func turningItOffOutranksPressure() {
        #expect(WebIdle.timeout(base: nil, pressure: .critical) == nil)
        #expect(WebIdle.timeout(base: nil, pressure: .warning) == nil)
    }

    @Test("压力只改门槛，不放宽任何一条豁免")
    func pressureDoesNotOverrideTheExemptions() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let candidates = [
            WebIdleCandidate(
                id: "selected", lastActive: now.addingTimeInterval(-9999),
                discarded: false, restorable: true
            ),
            WebIdleCandidate(
                id: "loading", lastActive: now.addingTimeInterval(-9999),
                discarded: false, restorable: false
            ),
        ]
        let expired = WebIdle.expired(
            candidates, visible: ["selected"], now: now,
            timeout: WebIdle.timeout(base: 60 * 60, pressure: .critical)
        )
        #expect(expired.isEmpty, "内存不够不是把人正在看的东西收掉的理由")
    }
}

@Suite("闲置回收的设置项")
struct WebIdleSettingsTests {
    @Test("默认 1 小时")
    func defaultsToOneHour() {
        #expect(AppSettings().webIdleMinutes == 60)
        #expect(AppSettings().webIdleTimeout == TimeInterval(3600))
    }

    @Test("0 = 关掉这件事")
    func zeroTurnsItOff() {
        var settings = AppSettings()
        settings.webIdleMinutes = 0
        #expect(settings.webIdleTimeout == nil)
    }

    @Test("上一版存下的 settings.json 仍然读得回来")
    func oldSettingsFilesStillLoad() throws {
        let old = Data(#"{"homePage":"https://ghostty.org"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: old)
        #expect(settings.homePage == "https://ghostty.org")
        #expect(settings.webIdleMinutes == 60, "没写过的新字段拿默认值")
    }
}
