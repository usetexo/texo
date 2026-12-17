import TexoCore
import Foundation
import Testing

@Suite("HostMemoryNotice")
struct HostMemoryNoticeTests {
    @Test("parses local and remote HOST_MEMORY_LOW errors into clear user prompts and percentages")
    func parsesHostMemoryLow() {
        let raw = "failed(\"HOST_MEMORY_LOW: 执行机器内存压力过高，已暂缓启动：macOS 可用内存 8%，启动前需要至少 10%\")"
        let local = HostMemoryNotice.parse(raw)
        #expect(local?.kind == .low)
        #expect(local?.title == "本机内存已达上限，已暂缓启动")
        #expect(local?.message.contains("macOS 可用内存 8%，启动前需要至少 10%") == true)
        #expect(local?.pendingStatus.contains("内存已达上限") == true)
        #expect(local?.availablePercent == 8)
        #expect(local?.minFreePercent == 10)
        #expect(local?.pillLabel == "内存 8%")
        #expect(local?.thresholdSummary == "剩余 8% / 门槛 10%")
        #expect(local?.autoClearHint == "恢复 ≥10% 自动消失")
        #expect(local?.usedRatio == 0.92)

        let remote = HostMemoryNotice.parse(raw, machineLabel: "demo-agent")
        #expect(remote?.title == "远端 demo-agent 内存已达上限，已暂缓启动")
        #expect(remote?.pillLabel == "demo-agent 8%")
    }

    @Test("parses Linux MiB detail and feedback source entries")
    func parsesLinuxAndFeedbackEntries() {
        let linuxRaw = "HOST_MEMORY_LOW: 执行机器内存压力过高，已暂缓启动：Linux 主机 可用内存 6%（980 / 16384 MiB），启动前需要至少 10%"
        let parsed = HostMemoryNotice.parseFromFeedback(
            source: "host-memory:build-box",
            title: "远端 build-box 内存已达上限，已暂缓启动",
            message: "fallback",
            diagnostics: linuxRaw
        )
        #expect(parsed?.machineLabel == "build-box")
        #expect(parsed?.availablePercent == 6)
        #expect(parsed?.minFreePercent == 10)
        #expect(parsed?.pillLabel == "build-box 6%")
        #expect(parsed?.thresholdSummary == "剩余 6% / 门槛 10%")
        #expect(HostMemoryNotice.parseFromFeedback(
            source: "rename:one",
            title: "改名未完成",
            message: "x",
            diagnostics: "x"
        ) == nil)
    }

    @Test("parses HOST_MEMORY_UNKNOWN and ignores unrelated errors")
    func parsesUnknownAndIgnoresUnrelated() {
        let unknown = HostMemoryNotice.parse("HOST_MEMORY_UNKNOWN: 暂时无法读取执行机器的内存状态，已暂缓启动")
        #expect(unknown?.kind == .unknown)
        #expect(unknown?.title == "无法读取本机内存状态，已暂缓启动")
        #expect(unknown?.pillLabel == "内存未知")
        #expect(unknown?.usedRatio == nil)
        #expect(unknown?.autoClearHint == "恢复后自动消失")
        #expect(HostMemoryNotice.parse("connection refused") == nil)
    }

    @Test("decodes host_memory_changed broker events")
    func decodesBrokerEvent() throws {
        let blockedLine = #"{"event":"host_memory_changed","blocked":true,"reason":"HOST_MEMORY_LOW: 执行机器内存压力过高，已暂缓启动：macOS 可用内存 7%，启动前需要至少 10%"}"#
        let blocked = try BrokerDecoder.decode(line: blockedLine)
        #expect(blocked == .event(.hostMemoryChanged(
            blocked: true,
            reason: "HOST_MEMORY_LOW: 执行机器内存压力过高，已暂缓启动：macOS 可用内存 7%，启动前需要至少 10%"
        )))

        let recoveredLine = #"{"event":"host_memory_changed","blocked":false}"#
        let recovered = try BrokerDecoder.decode(line: recoveredLine)
        #expect(recovered == .event(.hostMemoryChanged(blocked: false, reason: nil)))
    }

    @Test("throttles repeated notifications per machine and resets on recovery")
    func throttlesPerMachine() {
        var throttle = HostMemoryNotificationThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(throttle.shouldNotify(key: "local", now: t0) == true)
        #expect(throttle.shouldNotify(key: "local", now: t0.addingTimeInterval(30)) == false)
        #expect(throttle.shouldNotify(key: "demo-agent", now: t0.addingTimeInterval(30)) == true)
        #expect(throttle.shouldNotify(key: "local", now: t0.addingTimeInterval(61)) == true)
        throttle.clear(key: "local")
        #expect(throttle.shouldNotify(key: "local", now: t0.addingTimeInterval(62)) == true)
    }
}
