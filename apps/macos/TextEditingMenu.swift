import AppKit

@MainActor
enum TextEditingMenu {
    static func makeItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L10n.tr("edit.menu", default: "Edit"))
        menu.addItem(withTitle: L10n.tr("edit.undo", default: "Undo"), action: #selector(UndoManager.undo), keyEquivalent: "z")
        let redoItem = NSMenuItem(
            title: L10n.tr("edit.redo", default: "Redo"),
            action: #selector(UndoManager.redo),
            keyEquivalent: "Z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redoItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: L10n.tr("edit.cut", default: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: L10n.tr("edit.copy", default: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: L10n.tr("edit.paste", default: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: L10n.tr("edit.selectAll", default: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        item.submenu = menu
        return item
    }
}
