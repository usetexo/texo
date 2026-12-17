import TexoCore
import Foundation
import OSLog

///
final class MainThreadStallMonitor: @unchecked Sendable {
    static let shared = MainThreadStallMonitor()

    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "MainThreadStall"
    )
    private static let threshold: TimeInterval = 5

    private let queue = DispatchQueue(
        label: "com.usetexo.app.main-thread-stall", qos: .utility
    )
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var waitingSince: TimeInterval?
    private var reported = false
    private var selectedContext = "none"

    private init() {}

    func start() {
        lock.lock()
        guard timer == nil else {
            lock.unlock()
            return
        }
        let source = DispatchSource.makeTimerSource(queue: queue)
        timer = source
        lock.unlock()

        source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
    }

    func noteContext(_ value: String) {
        lock.lock()
        selectedContext = value
        lock.unlock()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        var stalledMilliseconds: Int?
        var context = "none"

        lock.lock()
        if let waitingSince {
            let elapsed = now - waitingSince
            if elapsed >= Self.threshold, !reported {
                reported = true
                stalledMilliseconds = Int(elapsed * 1_000)
                context = selectedContext
            }
            lock.unlock()
        } else {
            waitingSince = now
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.acknowledge() }
        }

        if let stalledMilliseconds {
            Self.logger.fault(
                "Main thread unresponsive for at least \(stalledMilliseconds) ms; context=\(context, privacy: .public)"
            )
            captureBacktrace()
        }
    }

    ///
    ///
    ///
    private func captureBacktrace() {
        let directory = Paths.logDir()
        let path = "\(directory)/main-thread-stall-\(Self.stamp()).txt"
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true
            )
            let sampler = Process()
            sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sampler.arguments = [
                String(ProcessInfo.processInfo.processIdentifier),
                "3", "-file", path, "-mayDie",
            ]
            sampler.standardOutput = FileHandle.nullDevice
            sampler.standardError = FileHandle.nullDevice
            try sampler.run()
            sampler.waitUntilExit()
            guard sampler.terminationStatus == 0 else {
                Self.logger.error(
                    "sample 退出码 \(sampler.terminationStatus)，没抓到主线程调用栈"
                )
                return
            }
            Self.logger.fault("主线程调用栈写到了 \(path, privacy: .public)")
        } catch {
            Self.logger.error("抓主线程调用栈失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    private static func stamp() -> String {
        var now = time_t(Date().timeIntervalSince1970)
        var parts = tm()
        localtime_r(&now, &parts)
        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
            parts.tm_hour, parts.tm_min, parts.tm_sec
        )
    }

    private func acknowledge() {
        let now = ProcessInfo.processInfo.systemUptime
        var recoveredMilliseconds: Int?

        lock.lock()
        if let waitingSince, reported {
            recoveredMilliseconds = Int((now - waitingSince) * 1_000)
        }
        waitingSince = nil
        reported = false
        lock.unlock()

        if let recoveredMilliseconds {
            Self.logger.notice(
                "Main thread recovered after \(recoveredMilliseconds) ms"
            )
        }
    }
}
