import AppKit
import SwiftUI

///
///
///
enum FloatingToggleKeys {
    static let terminal = KeyboardShortcut("`", modifiers: .control)
    static let browser = KeyboardShortcut("~", modifiers: .control)

    static let graveKeyCode: UInt16 = 50

    static func isTerminal(_ event: NSEvent) -> Bool {
        event.keyCode == graveKeyCode && modifiers(event) == .control
    }

    static func isBrowser(_ event: NSEvent) -> Bool {
        event.keyCode == graveKeyCode && modifiers(event) == [.control, .shift]
    }

    private static func modifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.control, .command, .option, .shift])
    }
}
