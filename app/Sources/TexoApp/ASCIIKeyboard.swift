import AppKit
import Carbon
import SwiftUI

///
///
///
///
///
///
@MainActor
enum ASCIIKeyboard {
    private(set) static var requests = 0

    static func engage() {
        requests += 1
        guard NSApp.isActive else { return }
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            !isASCIICapable(current),
            let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue()
        else { return }
        _ = TISSelectInputSource(ascii)
    }

    ///
    static func isASCIICapable(_ source: TISInputSource) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable)
        else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
    }
}

extension View {
    ///
    func asciiKeyboard(whenFocused focused: Bool) -> some View {
        onAppear { if focused { ASCIIKeyboard.engage() } }
            .onChange(of: focused) { _, now in if now { ASCIIKeyboard.engage() } }
    }
}
