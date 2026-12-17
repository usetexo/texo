import Foundation
import IOKit.pwr_mgt

///
///
@MainActor
final class SystemSleepAssertion {
    static let shared = SystemSleepAssertion()

    private var assertion = IOPMAssertionID(0)
    private(set) var active = false

    func set(_ enabled: Bool) {
        guard enabled != active else { return }
        if enabled {
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Texo: Settings > Agent > Power keeps this Mac awake while Texo runs" as CFString,
                &id
            )
            guard result == kIOReturnSuccess else {
                NSLog("防止系统休眠失败：IOPMAssertionCreateWithName 返回 \(result)")
                return
            }
            assertion = id
            active = true
        } else {
            IOPMAssertionRelease(assertion)
            assertion = IOPMAssertionID(0)
            active = false
        }
    }
}
