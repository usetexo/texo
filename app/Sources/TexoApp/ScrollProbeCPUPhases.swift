import Darwin
import Foundation

/// Three process-wide boundary readings for diagnostics, never per-frame CPU.
/// The wall-clock reading is bounded by two monotonic readings, not assumed to
/// have exactly the same origin as the display-link callback timestamps.
struct ScrollProbeCPUPhases {
    struct Reading {
        let uptimeBefore: Double
        let unixSeconds: Double
        let uptimeAfter: Double
        let userSeconds: Double?
        let systemSeconds: Double?
        var uptime: Double { (uptimeBefore + uptimeAfter) / 2 }
        var valid: Bool {
            guard let userSeconds, let systemSeconds else { return false }
            return [uptimeBefore, unixSeconds, uptimeAfter, userSeconds, systemSeconds].allSatisfy(\.isFinite)
                && uptimeAfter >= uptimeBefore && userSeconds >= 0 && systemSeconds >= 0
        }
        static func capture() -> Reading {
            let before = ProcessInfo.processInfo.systemUptime
            var usage = rusage()
            let available = getrusage(RUSAGE_SELF, &usage) == 0
            let wall = Date().timeIntervalSince1970
            let after = ProcessInfo.processInfo.systemUptime
            return Reading(uptimeBefore: before, unixSeconds: wall, uptimeAfter: after,
                userSeconds: available ? Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000 : nil,
                systemSeconds: available ? Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000 : nil)
        }
    }
    struct Counters {
        let callbacks: Int
        let configurations: Int
        let heightTransactions: Int
        let travelPoints: Double
        let offsetY: Double
    }
    struct Checkpoint {
        let label: String
        let reading: Reading
        let counters: Counters
    }
    private let read: () -> Reading
    private(set) var checkpoints: [Checkpoint] = []
    init(read: @escaping () -> Reading = Reading.capture) { self.read = read }
    mutating func begin(counters: Counters) -> Reading {
        if let first = checkpoints.first { return first.reading }
        let reading = read()
        checkpoints.append(Checkpoint(label: "begin", reading: reading, counters: counters))
        return reading
    }
    func needsWarmCheckpoint(now: Double) -> Bool {
        checkpoints.count == 1 && now - checkpoints[0].reading.uptime >= 8
    }
    mutating func warm(counters: Counters) {
        guard checkpoints.count == 1 else { return }
        let reading = read()
        guard reading.uptime - checkpoints[0].reading.uptime >= 8 else { return }
        checkpoints.append(Checkpoint(label: "warm", reading: reading, counters: counters))
    }
    mutating func end(counters: Counters) {
        guard !checkpoints.isEmpty, checkpoints.last?.label != "end" else { return }
        checkpoints.append(Checkpoint(label: "end", reading: read(), counters: counters))
    }
    var status: String {
        guard checkpoints.map(\.label) == ["begin", "warm", "end"] else { return "incomplete" }
        guard checkpoints.allSatisfy({ $0.reading.valid }) else { return "invalid" }
        for (previous, next) in zip(checkpoints, checkpoints.dropFirst()) {
            guard next.reading.uptime > previous.reading.uptime,
                  next.reading.userSeconds! >= previous.reading.userSeconds!,
                  next.reading.systemSeconds! >= previous.reading.systemSeconds!,
                  next.counters.callbacks >= previous.counters.callbacks,
                  next.counters.travelPoints >= previous.counters.travelPoints else { return "invalid" }
        }
        return "complete"
    }
    var report: [[String: Any]] {
        let origin = checkpoints.first?.reading.uptime ?? 0
        return checkpoints.map { point in
            ["phase": point.label, "elapsedSeconds": point.reading.uptime - origin,
             "uptimeBefore": point.reading.uptimeBefore, "uptimeAfter": point.reading.uptimeAfter,
             "unixSeconds": point.reading.unixSeconds, "clockSpanSeconds": point.reading.uptimeAfter - point.reading.uptimeBefore,
             "userCPUSeconds": point.reading.userSeconds.map { $0 as Any } ?? NSNull(),
             "systemCPUSeconds": point.reading.systemSeconds.map { $0 as Any } ?? NSNull(),
             "callbacks": point.counters.callbacks, "configurations": point.counters.configurations,
             "heightTransactions": point.counters.heightTransactions,
             "travelPoints": point.counters.travelPoints, "offsetY": point.counters.offsetY]
        }
    }
}
