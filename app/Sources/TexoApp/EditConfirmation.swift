import AppKit
import TexoCore

@MainActor
enum EditConfirmation {
    static func clearTouched(_ session: Session) -> Bool {
        ask(L10n.tr("Clear change history for “%@”?", session.displayName), detail: L10n.tr("This clears the recorded file list. Files on disk are preserved."), action: "Clear")
    }

    static func ask(_ title: String, detail: String, action: String) -> Bool {
        ConfirmSheet.ask(title, detail: detail, action: action)
    }
}
