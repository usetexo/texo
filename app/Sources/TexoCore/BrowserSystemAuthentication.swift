import Foundation
import LocalAuthentication

/// Same policy and no-passcode semantics as PasswordsSection.SystemAuth. Only
/// explicit password-page actions call this; background browser filling does not.
public enum BrowserSystemAuthentication {
    public static let unlockWindow:TimeInterval = 5 * 60
    public static func ask(_ reason:String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication,error:&error) else {
            return (error as? LAError)?.code == .passcodeNotSet
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication,localizedReason:reason) { ok,_ in continuation.resume(returning:ok) }
        }
    }
}
