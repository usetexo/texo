import AppKit
import ObjectiveC

/// Bind WebKit's system video window to its original browser tab without
/// adding views or replacing the system playback controls.
@MainActor
final class WebPictureInPictureControls {
    private weak var controller: NSViewController?
    private var returnDelegate: WebPictureInPictureReturn?
    private var returnRequested = false
    var onReturnToTab: (() -> Void)?

    private static var installed = false
    private static var presentation = 0
    private static weak var presentedController: NSViewController?

    func prepare() -> Int {
        Self.install()
        Self.presentedController = nil
        return Self.presentation
    }

    private static func install() {
        if !installed {
            installed = true
            // WebKit does not expose its PiP controller. Record presentations
            // while forwarding every call unchanged. Unsupported OS versions
            // keep the standard system window.
            let bundle = Bundle(path: "/System/Library/PrivateFrameworks/PIP.framework")
            _ = bundle?.load()
            if let cls = NSClassFromString("PIPViewController") {
                let selector = NSSelectorFromString("presentViewControllerAsPictureInPicture:")
                if let method = class_getInstanceMethod(cls, selector) {
                    typealias Present = @convention(c) (AnyObject, Selector, NSViewController) -> Void
                    let original = unsafeBitCast(method_getImplementation(method), to: Present.self)
                    let replacement: @convention(block) (NSViewController, NSViewController) -> Void = { pip, content in
                        MainActor.assumeIsolated { capture(pip) }
                        original(pip, selector, content)
                    }
                    method_setImplementation(method, imp_implementationWithBlock(replacement))
                }
                let completedSelector = NSSelectorFromString("presentViewControllerAsPictureInPicture:completionHandler:")
                if let method = class_getInstanceMethod(cls, completedSelector) {
                    typealias Present = @convention(c) (AnyObject, Selector, NSViewController, AnyObject?) -> Void
                    let original = unsafeBitCast(method_getImplementation(method), to: Present.self)
                    let replacement: @convention(block) (NSViewController, NSViewController, AnyObject?) -> Void = { pip, content, completion in
                        MainActor.assumeIsolated { capture(pip) }
                        original(pip, completedSelector, content, completion)
                    }
                    method_setImplementation(method, imp_implementationWithBlock(replacement))
                }
            }
        }
    }

    private static func capture(_ pip: NSViewController) {
        guard presentedController !== pip else { return }
        presentation += 1
        presentedController = pip
    }

    func attach(after capturedPresentation: Int) {
        // Never bind the return action to a different video's later presentation.
        guard Self.presentation == capturedPresentation + 1,
              let pip = Self.presentedController else { return }
        detach()
        controller = pip
        returnDelegate = WebPictureInPictureReturn.connect(to: pip) { [weak self, weak pip] in
            guard let self, let pip, self.controller === pip, !self.returnRequested else { return }
            self.returnRequested = true
            // Leave PIP.framework's event dispatch before selecting a browser tab
            // and asking WebKit to exit the presentation.
            DispatchQueue.main.async { [weak self, weak pip] in
                guard let self, let pip, self.controller === pip else { return }
                self.onReturnToTab?()
            }
        }
    }

    func detach() {
        returnDelegate?.disconnect()
        returnDelegate = nil
        returnRequested = false
        controller = nil
    }

    var hostedController: NSViewController? { controller }
}
