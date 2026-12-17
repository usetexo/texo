import Foundation

/// Diagnostic trajectory and validation, independent of AppKit or display callbacks.
struct ScrollScheduledMotion {
    static let warmupSteps = 120
    static let measuredSteps = 240
    static let hz = 60.0
    let span: Double

    func offset(step: Int) -> Double {
        let position = step % Self.warmupSteps
        return Double(position < 60 ? position + 1 : 119 - position) / 60 * span
    }

    func matches(actual: [Double], travel: Double) -> Bool {
        guard span.isFinite, span > 0, actual.count == Self.measuredSteps,
              travel.isFinite,
              abs(travel - span * 4) < 1 else { return false }
        return actual.enumerated().allSatisfy { index, value in
            value.isFinite && abs(value - offset(step: Self.warmupSteps + index)) < 1
        }
    }

    static func cpuDelta(from start: ScrollProbeCPUPhases.Reading,
                         to end: ScrollProbeCPUPhases.Reading) -> Double? {
        guard start.valid, end.valid, end.uptimeBefore > start.uptimeAfter,
              let userStart = start.userSeconds, let userEnd = end.userSeconds,
              let systemStart = start.systemSeconds, let systemEnd = end.systemSeconds,
              userEnd >= userStart, systemEnd >= systemStart else { return nil }
        return userEnd - userStart + systemEnd - systemStart
    }
}
