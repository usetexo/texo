import AppKit
import TexoCore

///
///
///
@MainActor
enum TexoMenu {
    static func make(_ title: String = "") -> NativeActionHoldingMenu {
        let menu = NativeActionHoldingMenu(title: title)
        menu.autoenablesItems = false
        return menu
    }
}

extension NativeActionHoldingMenu {
    @discardableResult
    func addSection(_ title: String) -> NSMenuItem {
        let item = NSMenuItem.sectionHeader(title: title)
        addItem(item)
        return item
    }

    ///
    @discardableResult
    func addSection(_ title: String, _ body: () -> Void) -> Bool {
        let header = addSection(title)
        let before = numberOfItems
        body()
        guard numberOfItems > before else {
            removeItem(header)
            return false
        }
        return true
    }

    ///
    func tidySections() {
        let headers = items.filter(\.isSectionHeader)
        guard headers.count == 1, let lone = headers.first else { return }
        removeItem(lone)
    }

    ///
    @discardableResult
    func addSubmenu(
        _ title: String,
        toolTip: String? = nil,
        _ build: (NativeActionHoldingMenu) -> Void
    ) -> NSMenuItem {
        let sub = TexoMenu.make(title)
        build(sub)
        targets.append(contentsOf: sub.targets)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let toolTip { item.toolTip = toolTip }
        item.submenu = sub
        addItem(item)
        return item
    }
}
