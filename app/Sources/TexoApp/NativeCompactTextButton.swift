import AppKit
import TexoCore

@MainActor
final class NativeCompactTextButton: NSButton {
    var onPress: (() -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        font = .systemFont(ofSize: DesignTokens.TypeScale.caption)
        contentTintColor = SidebarInk.muted
        target = self
        action = #selector(activate)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: max(DesignTokens.minimumTarget, size.width),
                      height: max(DesignTokens.minimumTarget, size.height))
    }

    @objc private func activate() { onPress?() }
}
