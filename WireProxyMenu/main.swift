import AppKit

// Plain AppKit entry point. A SwiftUI App shell would load SwiftUI just to
// host an empty Settings scene — ~4–5 MB of footprint, held for the months
// this app stays running.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.mainMenu = makeMainMenu()
app.run()

/// Never displayed (the app is LSUIElement), but text fields in dialogs —
/// the port field, the open panel — only get ⌘X/⌘C/⌘V/⌘A/⌘Z through key
/// equivalents in the main menu. SwiftUI used to supply this menu.
private func makeMainMenu() -> NSMenu {
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit WireProxyMenu",
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        .keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

    let mainMenu = NSMenu()
    for submenu in [appMenu, editMenu] {
        let item = NSMenuItem()
        item.submenu = submenu
        mainMenu.addItem(item)
    }
    return mainMenu
}
