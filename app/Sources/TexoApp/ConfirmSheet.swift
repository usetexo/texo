import AppKit
import SwiftUI
import TexoCore

///
///
@MainActor
final class ConfirmSheetContentView: NSView {
    private let confirmButton: NativeCustomButton

    init(title: String, message: String = "", action: String, cancel: String = "Cancel", destructive: Bool = true, extra: NSView? = nil,
         onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) {
        let confirm = ToolKit.button(action, destructive ? .destructive : .secondary, action: onConfirm)
        self.confirmButton = confirm
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 140))
        var parts: [NSView] = [ToolKit.label(title, size: MacType.list, weight: .semibold, wraps: true)]
        if !message.isEmpty { parts.append(ToolKit.note(message)) }
        if let extra { parts.append(extra) }
        confirm.setAccessibilityIdentifier("confirm-sheet-action")
        let cancelButton = ToolKit.button(cancel, .secondary, action: onCancel)
        cancelButton.setAccessibilityIdentifier("confirm-sheet-cancel")
        let buttons = ToolKit.hstack([ToolKit.spacer(), confirm, cancelButton], spacing: MacSpace.x8)
        let stack = ToolKit.vstack(parts + [buttons], spacing: DesignTokens.Space.small)
        stack.setCustomSpacing(MacSpace.x16, after: parts[parts.count - 1])
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 380),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: MacSpace.x20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -MacSpace.x20),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -MacSpace.x12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func updateConfirm(action: String, destructive: Bool) {
        confirmButton.titleText = L10n.tr(action)
        if destructive {
            confirmButton.titleColor = SidebarInk.stateFailed
            confirmButton.borderStroke = SidebarInk.stateFailed.withAlphaComponent(MacTint.border)
        } else {
            confirmButton.titleColor = NativePanePalette.text
            confirmButton.borderStroke = SidebarInk.hairline
        }
        ToolKit.sizeButton(confirmButton, height: MacControl.regular)
    }

    override func draw(_ dirtyRect: NSRect) {
        SidebarInk.canvas.setFill()
        bounds.fill()
    }
}

@MainActor
final class ArchiveConfirmationExtraView: NSView {
    private var selectedDestinationIndex: Int = 0
    private weak var destinationButton: NativeCustomButton?

    init?(
        pending: WorkspaceModel.SessionConfirmation,
        moveTargets: [MoveTarget] = [],
        onToggleArchiveChildren: @escaping (Bool) -> Void = { _ in },
        onToggleReleasePages: @escaping (Bool) -> Void = { _ in },
        onSelectDocumentDestination: @escaping (WorkspaceModel.ArchiveDocumentDestination) -> Void = { _ in }
    ) {
        guard pending.action == .archive, !pending.childSessions.isEmpty || !pending.documents.isEmpty || pending.pages.count > 0 else {
            return nil
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        var sections: [NSView] = []

        if !pending.childSessions.isEmpty {
            let checkbox = ToolKit.checkbox(pending.archiveChildrenCheckboxLabel, on: pending.archiveChildren) { on in
                onToggleArchiveChildren(on)
            }
            checkbox.setAccessibilityIdentifier("confirm-sheet-archive-children")
            let note = ToolKit.note(pending.archiveChildrenNote)
            sections.append(ToolKit.vstack([checkbox, note], spacing: MacSpace.x4))
        }

        if pending.pages.count > 0 {
            let checkbox = ToolKit.checkbox(pending.releasePagesLabel, on: pending.releasePages) { [weak self] on in
                self?.destinationButton?.isEnabled = !on
                onToggleReleasePages(on)
            }
            checkbox.setAccessibilityIdentifier("confirm-sheet-release-pages")
            sections.append(ToolKit.vstack([checkbox, ToolKit.note(pending.releasePagesNote)], spacing: MacSpace.x4))
        }

        if !pending.documents.isEmpty {
            var entries: [(title: String, destination: WorkspaceModel.ArchiveDocumentDestination)] = [
                (L10n.tr("Keep in Current Group"), .keep),
                (L10n.tr("Move to Top Level"), .move(nil)),
            ]
            for target in moveTargets {
                entries.append((L10n.tr("Move to “%@”", target.label), .move(target.id)))
            }
            selectedDestinationIndex = entries.firstIndex { $0.destination == pending.documentDestination } ?? 0

            let button = NativeCustomButton(frame: .zero)
            destinationButton = button
            button.isEnabled = !pending.releasePages
            button.shapeStyle = .capsule
            button.borderStroke = SidebarInk.hairline
            button.borderWidth = MacLine.hairline
            button.hoverFill = NativePanePalette.surfaceHover
            button.horizontalPadding = MacSpace.x10
            button.titleFont = .systemFont(ofSize: MacType.secondary)
            button.titleColor = NativePanePalette.text
            button.titleText = entries[selectedDestinationIndex].title + " ▾"
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setAccessibilityIdentifier("confirm-sheet-document-destination")
            ToolKit.sizeButton(button, height: MacControl.compact)
            button.onTap = { [weak self, weak button] in
                guard let self, let button else { return }
                let menu = TexoMenu.make()
                for (index, entry) in entries.enumerated() {
                    menu.addActionItem(
                        title: entry.title,
                        checked: index == self.selectedDestinationIndex,
                        enabled: true
                    ) { [weak self, weak button] in
                        guard let self, let button else { return }
                        self.selectedDestinationIndex = index
                        button.titleText = entry.title + " ▾"
                        ToolKit.sizeButton(button, height: MacControl.compact)
                        onSelectDocumentDestination(entry.destination)
                    }
                }
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + MacSpace.x4), in: button)
            }

            let label = ToolKit.label("Move Document To", size: MacType.secondary)
            let row = ToolKit.hstack([label, ToolKit.spacer(), button], spacing: MacSpace.x8)
            let note = ToolKit.note("Moving only changes the document's group; the association with the agent stays.")
            sections.append(ToolKit.vstack([row, note], spacing: MacSpace.x6))
        }

        let stack = ToolKit.vstack(sections, spacing: MacSpace.x10)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

extension View {
    func confirmSheet(
        isPresented: Binding<Bool>,
        title: @escaping @autoclosure () -> String,
        message: @escaping @autoclosure () -> String = "",
        action: String,
        destructive: Bool = true,
        extraView: ((@escaping @MainActor (String, Bool) -> Void) -> NSView?)? = nil,
        perform: @escaping () -> Void
    ) -> some View {
        background(ConfirmSheetBridge(
            shown: isPresented.wrappedValue,
            make: { ConfirmSheet.Request(title: title(), message: message(), action: action, destructive: destructive,
                                         extraBuilder: extraView) },
            onCancel: { isPresented.wrappedValue = false },
            onConfirm: {
                perform()
                if isPresented.wrappedValue { isPresented.wrappedValue = false }
            }))
    }

    func confirmSheet<Item>(
        item: Binding<Item?>,
        title: @escaping (Item) -> String,
        message: @escaping (Item) -> String = { _ in "" },
        action: String,
        destructive: Bool = true,
        perform: @escaping (Item) -> Void
    ) -> some View {
        background(ConfirmSheetBridge(
            shown: item.wrappedValue != nil,
            make: {
                guard let current = item.wrappedValue else { return nil }
                return ConfirmSheet.Request(title: title(current), message: message(current), action: action,
                                            destructive: destructive,
                                            onConfirm: { perform(current) })
            },
            onCancel: { item.wrappedValue = nil },
            onConfirm: { item.wrappedValue = nil }))
    }
}

private struct ConfirmSheetBridge: NSViewRepresentable {
    let shown: Bool
    let make: () -> ConfirmSheet.Request?
    let onCancel: () -> Void
    let onConfirm: () -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.update(shown: shown, make: make, onCancel: onCancel, onConfirm: onConfirm)
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.dismiss()
    }

    final class Anchor: NSView {
        private var panel: NSPanel?
        private var wantsShown = false
        private var scheduled = false
        private var make: (() -> ConfirmSheet.Request?)?
        private var onCancel: (() -> Void)?
        private var onConfirm: (() -> Void)?

        func update(shown: Bool, make: @escaping () -> ConfirmSheet.Request?,
                    onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) {
            self.wantsShown = shown
            self.make = make
            self.onCancel = onCancel
            self.onConfirm = onConfirm
            if shown {
                schedulePresentIfNeeded()
            } else {
                dismiss()
            }
        }

        func dismiss() {
            wantsShown = false
            guard let panel else { return }
            self.panel = nil
            panel.sheetParent?.endSheet(panel)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, wantsShown {
                schedulePresentIfNeeded()
            }
        }

        private func schedulePresentIfNeeded() {
            guard wantsShown, panel == nil, !scheduled else { return }
            scheduled = true
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scheduled = false
                    guard self.wantsShown, self.panel == nil, let window = self.window,
                          let request = self.make?() else { return }
                    let onCancel = self.onCancel
                    let onConfirm = self.onConfirm
                    self.panel = ConfirmSheet.present(request, in: window,
                        onCancel: { [weak self] in
                            self?.panel = nil
                            self?.wantsShown = false
                            onCancel?()
                        },
                        onConfirm: { [weak self] in
                            self?.panel = nil
                            self?.wantsShown = false
                            request.onConfirm?()
                            onConfirm?()
                        })
                }
            }
        }
    }
}

@MainActor
enum ConfirmSheet {
    struct Request {
        let title: String
        var message = ""
        let action: String
        var cancel = "Cancel"
        var destructive = true
        var extra: NSView?
        var extraBuilder: ((@escaping @MainActor (String, Bool) -> Void) -> NSView?)?
        var onConfirm: (() -> Void)?
    }

    private(set) static weak var current: NSPanel?
    static var answerForProbe: ((String) -> Bool)?

    static func ask(
        _ title: String, detail: String = "", action: String, cancel: String = "Cancel", destructive: Bool = true,
        in window: NSWindow? = nil
    ) -> Bool {
        if let answerForProbe { return answerForProbe(title) }
        let parent = host(for: window)
        let panel = makePanel(Request(title: title, message: detail, action: action, cancel: cancel, destructive: destructive),
                              onCancel: { NSApp.stopModal(withCode: .cancel) },
                              onConfirm: { NSApp.stopModal(withCode: .OK) })
        current = panel
        defer { current = nil }
        let response: NSApplication.ModalResponse
        if let parent, parent.isVisible, parent.attachedSheet == nil {
            parent.beginSheet(panel)
            response = NSApp.runModal(for: panel)
            parent.endSheet(panel)
        } else {
            panel.center()
            response = NSApp.runModal(for: panel)
        }
        panel.orderOut(nil)
        return response == .OK
    }

    @discardableResult
    static func present(_ request: Request, in window: NSWindow,
                        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void) -> NSPanel {
        let parent = host(for: window) ?? window
        var panelRef: NSPanel?
        let finish: (Bool) -> Void = { confirmed in
            guard let panel = panelRef else { return }
            panelRef = nil
            if current === panel { current = nil }
            parent.endSheet(panel)
            confirmed ? onConfirm() : onCancel()
        }
        let panel = makePanel(request, onCancel: { finish(false) }, onConfirm: { finish(true) })
        panelRef = panel
        current = panel
        parent.beginSheet(panel) { _ in
            if panelRef === panel { panelRef = nil }
            if current === panel { current = nil }
        }
        return panel
    }

    private static func host(for window: NSWindow?) -> NSWindow? {
        var parent = window ?? NSApp.keyWindow
        while let candidate = parent, !candidate.canBecomeMain, let up = candidate.parent { parent = up }
        if parent?.canBecomeMain != true { parent = NSApp.mainWindow }
        return parent
    }

    private static func makePanel(_ request: Request, onCancel: @escaping () -> Void,
                                  onConfirm: @escaping () -> Void) -> NSPanel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 140),
                          styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.onCancel = onCancel
        weak var contentRef: ConfirmSheetContentView?
        let extra = request.extra ?? request.extraBuilder?({ action, destructive in
            contentRef?.updateConfirm(action: action, destructive: destructive)
        })
        let content = ConfirmSheetContentView(title: request.title, message: request.message, action: request.action,
                                              cancel: request.cancel, destructive: request.destructive, extra: extra,
                                              onCancel: onCancel, onConfirm: onConfirm)
        contentRef = content
        panel.contentView = content
        content.layoutSubtreeIfNeeded()
        panel.setContentSize(content.fittingSize)
        return panel
    }

    private final class Panel: NSPanel {
        var onCancel: (() -> Void)?
        override func cancelOperation(_ sender: Any?) { onCancel?() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 { onCancel?(); return }
            super.keyDown(with: event)
        }
    }
}
