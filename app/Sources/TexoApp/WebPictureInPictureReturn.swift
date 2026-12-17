import AppKit

/// Receive the original system PiP return button before WebKit's asynchronous
/// fullscreen/visibility round trip. All other messages keep their original target.
@MainActor
final class WebPictureInPictureReturn: NSObject {
    private weak var controller: NSViewController?
    nonisolated(unsafe) private weak var original: NSObject?
    private var onReturn: (() -> Void)?

    static func connect(to controller: NSViewController, onReturn: @escaping () -> Void) -> WebPictureInPictureReturn? {
        let getter = NSSelectorFromString("delegate")
        let setter = NSSelectorFromString("setDelegate:")
        guard controller.responds(to: getter), controller.responds(to: setter),
              let original = controller.perform(getter)?.takeUnretainedValue() as? NSObject,
              original.responds(to: NSSelectorFromString("pipShouldClose:")) else { return nil }
        let bridge = WebPictureInPictureReturn()
        bridge.controller = controller
        bridge.original = original
        bridge.onReturn = onReturn
        controller.perform(setter, with: bridge)
        return bridge
    }

    func disconnect() {
        onReturn = nil
        if let controller,
           controller.perform(NSSelectorFromString("delegate"))?.takeUnretainedValue() === self {
            controller.perform(NSSelectorFromString("setDelegate:"), with: original)
        }
        controller = nil
        original = nil
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }

    @objc(pipActionRestore:)
    func restore(_ source: NSViewController) { requestReturn(source) }

    @objc(pipActionReturn:)
    func returnToTab(_ source: NSViewController) { requestReturn(source) }

    @objc(pipShouldClose:)
    func shouldClose(_ source: NSViewController) -> Bool {
        requestReturn(source)
        // The owner reveals the original page and exits via its existing API.
        return false
    }

    private func requestReturn(_ source: NSViewController) {
        guard source === controller else { return }
        onReturn?()
    }
}
