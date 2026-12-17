import TexoCore
import Foundation

///
///
enum StallProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        MainThreadStallMonitor.shared.noteContext("action:probe")
        MainThreadStallMonitor.shared.start()

        Thread.sleep(forTimeInterval: 15)

        let logDir = Paths.logDir()
        let dumps = ((try? FileManager.default.contentsOfDirectory(atPath: logDir)) ?? [])
            .filter { $0.hasPrefix("main-thread-stall-") }
        check(!dumps.isEmpty, "卡住之后写出了调用栈文件", "\(logDir) 里一个都没有")

        guard let first = dumps.first,
              let dump = try? String(contentsOfFile: "\(logDir)/\(first)", encoding: .utf8)
        else {
            check(false, "调用栈文件读得出来")
            return false
        }

        check(dump.contains("com.apple.main-thread"), "栈里认得出主线程", "拿到的是别的东西")
        check(dump.contains("Thread.sleep") || dump.contains("__semwait_signal"),
              "主线程那一栈带符号，且正停在被按住的地方",
              "没看到 sleep 相关的帧")

        return ok
    }
}
