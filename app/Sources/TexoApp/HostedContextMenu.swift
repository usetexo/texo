import AppKit
import SwiftUI

///
///
///
extension View {
    func hostedContextMenu<Items: View>(
        @ViewBuilder _ items: @escaping () -> Items
    ) -> some View {
        overlay { HostedContextMenu(items: items, catchAll: false) }
    }

    ///
    func hostedNativeContextMenu(_ make: @escaping () -> NSMenu) -> some View {
        overlay { NativeHostedContextMenu(make: make, catchAll: false) }
    }

    func hostedNativeContextMenuCatchAll(_ make: @escaping () -> NSMenu) -> some View {
        overlay { NativeHostedContextMenu(make: make, catchAll: true) }
    }

    func hostedContextMenuCatchAll<Items: View>(
        @ViewBuilder _ items: @escaping () -> Items
    ) -> some View {
        overlay { HostedContextMenu(items: items, catchAll: true) }
    }
}

private struct HostedContextMenu<Items: View>: NSViewRepresentable {
    let items: () -> Items
    let catchAll: Bool

    func makeNSView(context: Self.Context) -> ContextMenuIsland {
        let view = ContextMenuIsland()
        view.catchAll = catchAll
        view.build = { SnapshotMenu(of: NSHostingMenu(rootView: items())) }
        return view
    }

    func updateNSView(_ view: ContextMenuIsland, context: Self.Context) {
        view.build = { SnapshotMenu(of: NSHostingMenu(rootView: items())) }
    }
}

private struct NativeHostedContextMenu: NSViewRepresentable {
    let make: () -> NSMenu
    let catchAll: Bool

    func makeNSView(context: Self.Context) -> ContextMenuIsland {
        let view = ContextMenuIsland()
        view.catchAll = catchAll
        view.build = make
        return view
    }

    func updateNSView(_ view: ContextMenuIsland, context: Self.Context) {
        view.build = make
    }
}

final class ContextMenuIsland: NSView {
    var build: () -> NSMenu = { NSMenu() }
    var catchAll = false

    @MainActor
    static var present: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @MainActor
    private(set) static var registered = NSHashTable<ContextMenuIsland>.weakObjects()

    @MainActor
    static var currentEvent: () -> NSEvent? = { NSApp.currentEvent }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { Self.registered.add(self) } else { Self.registered.remove(self) }
    }

    /// AppKit lists that build their own row menus (`menu(for:)`). The catch-all
    /// island lets context clicks over them fall through to the row underneath.
    @MainActor
    static let nativeOwners = NSHashTable<NSView>.weakObjects()

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = Self.currentEvent(), Self.isContextClick(event) else { return nil }
        if catchAll, let window {
            for owner in Self.nativeOwners.allObjects where owner.window === window && !owner.isHiddenOrHasHiddenAncestor {
                if owner.bounds.contains(owner.convert(event.locationInWindow, from: nil)) { return nil }
            }
        }
        return super.hitTest(point)
    }

    static func isContextClick(_ event: NSEvent) -> Bool {
        switch event.type {
        case .rightMouseDown: true
        case .leftMouseDown: event.modifierFlags.contains(.control)
        default: false
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        event.map(Self.isContextClick) ?? false
    }

    override func rightMouseDown(with event: NSEvent) {
        let owner = target(for: event)
        Self.present(owner.build(), event, owner)
    }

    override func menu(for event: NSEvent) -> NSMenu? { target(for: event).build() }

    ///
    private func target(for event: NSEvent) -> ContextMenuIsland {
        guard catchAll, let window else { return self }
        let point = event.locationInWindow
        for island in Self.registered.allObjects
        where island !== self && !island.catchAll && island.window === window
            && !island.isHiddenOrHasHiddenAncestor
        {
            if island.bounds.contains(island.convert(point, from: nil)) { return island }
        }
        return self
    }
}

///
///
final class SnapshotMenu: NSMenu {
    let source: NSMenu

    init(of source: NSMenu) {
        self.source = source
        super.init(title: source.title)
        autoenablesItems = false
        for item in source.items { addItem(Self.copy(item)) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("不走 nib") }

    private static func copy(_ item: NSMenuItem) -> NSMenuItem {
        if item.isSeparatorItem { return .separator() }
        if item.isSectionHeader { return .sectionHeader(title: item.title) }
        let copy = NSMenuItem(title: item.title, action: nil, keyEquivalent: item.keyEquivalent)
        if let submenu = item.submenu {
            let sub = NSMenu(title: submenu.title)
            sub.autoenablesItems = false
            for child in submenu.items { sub.addItem(self.copy(child)) }
            copy.submenu = sub
        } else {
            copy.target = item.target
            copy.action = item.action
        }
        copy.keyEquivalentModifierMask = item.keyEquivalentModifierMask
        copy.attributedTitle = item.attributedTitle
        copy.image = item.image
        copy.state = item.state
        copy.onStateImage = item.onStateImage
        copy.offStateImage = item.offStateImage
        copy.mixedStateImage = item.mixedStateImage
        copy.isEnabled = item.isEnabled
        copy.isHidden = item.isHidden
        copy.isAlternate = item.isAlternate
        copy.indentationLevel = item.indentationLevel
        copy.toolTip = item.toolTip
        copy.subtitle = item.subtitle
        copy.tag = item.tag
        copy.identifier = item.identifier
        copy.representedObject = item.representedObject
        copy.badge = item.badge
        return copy
    }
}


@MainActor
final class MenuAnchor {
    weak var view: NSView?

    /// See [`ContextMenuIsland.present`].
    @MainActor
    static var present: (NSMenu, NSView) -> Void = { menu, view in
        menu.minimumWidth = view.bounds.width
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    func popUp(_ menu: NSMenu) {
        guard let view else { return }
        Self.present(menu, view)
    }
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    final class Flipped: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Self.Context) -> Flipped {
        let view = Flipped()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: Flipped, context: Self.Context) {
        anchor.view = nsView
    }
}

///
///
struct HostedMenuButton<Label: View, Items: View>: View {
    @ViewBuilder let label: () -> Label
    @ViewBuilder let items: () -> Items
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button {
            anchor.popUp(SnapshotMenu(of: NSHostingMenu(rootView: items())))
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(anchor: anchor))
    }
}
