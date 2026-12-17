import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatInput: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var placeholderColor: Color = AppTheme.mutedText
    var onSubmit: () -> Void
    var contentHeight: Binding<CGFloat>? = nil
    var isVisible: Bool = true
    var fontSize: CGFloat = 13
    var typeface: AgentTypeface = .system
    var onPasteImage: ((Data, String, String) -> Void)? = nil
    var onPasteFiles: (([URL]) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled

    static func probePastingSubclassWorks() -> Bool {
        PastingTextView.scrollableTextView().documentView is PastingTextView
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NativeChatInputView {
        let view = NativeChatInputView(frame: .zero)
        bindCallbacks(to: view)
        view.configure(
            text: text,
            placeholder: placeholder,
            placeholderColor: NSColor(placeholderColor),
            fontSize: fontSize,
            typeface: typeface,
            isVisible: isVisible,
            isEditable: isEnabled,
            onPasteImage: onPasteImage,
            onPasteFiles: onPasteFiles
        )
        return view
    }

    func updateNSView(_ view: NativeChatInputView, context: NSViewRepresentableContext<Self>) {
        bindCallbacks(to: view)
        view.configure(
            text: text,
            placeholder: placeholder,
            placeholderColor: NSColor(placeholderColor),
            fontSize: fontSize,
            typeface: typeface,
            isVisible: isVisible,
            isEditable: isEnabled,
            onPasteImage: onPasteImage,
            onPasteFiles: onPasteFiles
        )
    }

    private func bindCallbacks(to view: NativeChatInputView) {
        let textBinding = $text
        let heightBinding = contentHeight
        let submit = onSubmit
        view.onTextChange = { next in
            if textBinding.wrappedValue != next {
                textBinding.wrappedValue = next
            }
        }
        view.onHeightChange = { h in
            guard let heightBinding else { return }
            DispatchQueue.main.async {
                if heightBinding.wrappedValue != h {
                    heightBinding.wrappedValue = h
                }
            }
        }
        view.onSubmit = submit
    }
}

final class PastingTextView: NSTextView {
    var onPasteImage: ((Data, String, String) -> Void)?
    var onPasteFiles: (([URL]) -> Void)?
    var onMarkedTextChange: ((Bool) -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChange?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChange?(hasMarkedText())
    }

    override func paste(_ sender: Any?) {
        if let onPasteFiles,
           let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            onPasteFiles(urls)
            return
        }
        if let onPasteImage, let (data, name, mime) = Self.imageOnPasteboard(NSPasteboard.general) {
            onPasteImage(data, name, mime)
            return
        }
        super.paste(sender)
    }

    static func imageOnPasteboard(_ pasteboard: NSPasteboard) -> (Data, String, String)? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first,
           let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
           let data = try? Data(contentsOf: url) {
            return (data, url.lastPathComponent, type.preferredMIMEType ?? "application/octet-stream")
        }
        if let data = pasteboard.data(forType: .png) {
            return (data, "粘贴的图片.png", "image/png")
        }
        if let data = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: data),
           let png = rep.representation(using: .png, properties: [:]) {
            return (png, "粘贴的图片.png", "image/png")
        }
        return nil
    }
}
