import AppKit
import TexoCore

///
///
@MainActor
final class SidebarNewEntryView: NSView {
    private static let buttonHeight: CGFloat = 28
    private static let openWidth: CGFloat = 32
    static let height: CGFloat = buttonHeight + 8

    let newButton = NativeCustomButton(frame: .zero)
    let openButton = NativeCustomButton(frame: .zero)

    init(model: WorkspaceModel, window: WindowState) {
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: Self.height))
        translatesAutoresizingMaskIntoConstraints = false

        newButton.translatesAutoresizingMaskIntoConstraints = false
        newButton.iconImage = NativePanePalette.symbol("plus", size: MacType.list, weight: .medium)
        newButton.titleText = L10n.tr("New")
        newButton.titleFont = .systemFont(ofSize: MacType.list)
        newButton.titleColor = SidebarInk.text
        newButton.shapeStyle = .rounded(MacRadius.medium)
        newButton.horizontalPadding = SidebarNativeMetrics.lead
        newButton.spacing = 8
        newButton.toolTip = L10n.tr("New session, terminal, or web tab: goes into the selected project, otherwise below the groups")
        newButton.accessibilityCustomLabel = L10n.tr("New")
        newButton.setAccessibilityIdentifier("sidebar-new")
        newButton.onTap = { [weak model, weak window] in
            guard let model, let window else { return }
            model.promptForNewSession(in: model.projectDestinationFolder(in: window), window: window)
        }

        openButton.translatesAutoresizingMaskIntoConstraints = false
        openButton.iconImage = NativePanePalette.symbol("folder.badge.plus", size: MacType.list)
        openButton.accessibilityCustomLabel = L10n.tr("Open Project")
        openButton.titleColor = SidebarInk.muted
        openButton.hoverTitleColor = SidebarInk.text
        openButton.shapeStyle = .rounded(MacRadius.medium)
        openButton.toolTip = L10n.tr("Open a project folder (⌘O). Groups not bound to a folder: ⌘⇧N or right-click empty space")
        openButton.setAccessibilityIdentifier("sidebar-open-project")
        openButton.onTap = { [weak model] in model?.openProject() }

        for button in [newButton, openButton] {
            button.normalFill = SidebarInk.text.withAlphaComponent(0.07)
            button.hoverFill = SidebarInk.text.withAlphaComponent(0.06)
            addSubview(button)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            newButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarNativeMetrics.inset),
            newButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            newButton.heightAnchor.constraint(equalToConstant: Self.buttonHeight),
            newButton.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -4),
            openButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SidebarNativeMetrics.inset),
            openButton.centerYAnchor.constraint(equalTo: newButton.centerYAnchor),
            openButton.heightAnchor.constraint(equalToConstant: Self.buttonHeight),
            openButton.widthAnchor.constraint(equalToConstant: Self.openWidth),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
