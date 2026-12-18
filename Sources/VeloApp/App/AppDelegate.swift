import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: VeloWindowController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        _ = VeloConfigManager.shared
        CommandRegistry.shared.syncCustomActions(from: VeloConfigManager.shared.config)

        NSApp.mainMenu = buildMainMenu()

        var initialDir = FileManager.default.homeDirectoryForCurrentUser
        for arg in CommandLine.arguments.dropFirst() {
            if arg.hasPrefix("-") { continue }
            let expanded = (arg as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                let u = URL(fileURLWithPath: expanded, isDirectory: isDir.boolValue)
                initialDir = isDir.boolValue ? u : u.deletingLastPathComponent()
                break
            }
        }

        let wc = VeloWindowController(initialDirectory: initialDir)
        self.mainWindowController = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Pre-warm recursive home index from LZ4 .velocache (<40ms) + silent background refresh
        VeloSubtreeIndexCache.shared.prewarmHomeIndex()
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        var isDir: ObjCBool = false
        let target: URL
        if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) {
            target = isDir.boolValue ? first : first.deletingLastPathComponent()
        } else {
            target = first
        }
        mainWindowController?.openDirectory(target)
        mainWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    public func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    // MARK: - Native Menu Bar

    private func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        // 1. VeloFS App Menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "VeloFS")
        appMenu.addItem(withTitle: "About VeloFS", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem("Preferences Studio...", commandID: "app.preferences", key: ",", mods: [.command]))
        appMenu.addItem(makeMenuItem("Command Palette...", commandID: "app.commandPalette", key: "k", mods: [.command]))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide VeloFS", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit VeloFS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // 2. File Menu
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(makeMenuItem("New Tab", commandID: "tab.new", key: "t", mods: [.command]))
        fileMenu.addItem(makeMenuItem("Close Tab", commandID: "tab.close", key: "w", mods: [.command]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeMenuItem("New Folder...", commandID: "file.mkdir", key: "n", mods: [.command, .shift]))
        fileMenu.addItem(makeMenuItem("Open", commandID: "file.open", key: "o", mods: [.command]))
        fileMenu.addItem(makeMenuItem("Inline Rename", commandID: "file.rename", key: "", mods: []))
        fileMenu.addItem(makeMenuItem("Batch Rename...", commandID: "file.batchRename", key: "", mods: []))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeMenuItem("Move to Trash", commandID: "file.trash", key: "\u{8}", mods: [.command]))
        fileItem.submenu = fileMenu

        // 3. Edit Menu
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(makeMenuItem("Undo File Operation", commandID: "file.undo", key: "z", mods: [.command]))
        editMenu.addItem(makeMenuItem("Redo File Operation", commandID: "file.redo", key: "Z", mods: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(makeMenuItem("Copy / Yank", commandID: "file.copy", key: "c", mods: [.command]))
        editMenu.addItem(makeMenuItem("Cut", commandID: "file.cut", key: "x", mods: [.command]))
        editMenu.addItem(makeMenuItem("Paste (APFS Clonefile)", commandID: "file.pasteClone", key: "v", mods: [.command]))
        editMenu.addItem(makeMenuItem("Move Items Here", commandID: "file.movePaste", key: "v", mods: [.command, .option]))
        editMenu.addItem(.separator())
        editMenu.addItem(makeMenuItem("Search File Contents...", commandID: "app.contentSearch", key: "F", mods: [.command, .shift]))
        editItem.submenu = editMenu

        // 4. View Menu
        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(makeMenuItem("Outline Tree", commandID: "layout.outline", key: "1", mods: [.command]))
        viewMenu.addItem(makeMenuItem("Miller Columns", commandID: "layout.miller", key: "2", mods: [.command]))
        viewMenu.addItem(makeMenuItem("Dual-Pane Commander", commandID: "layout.dualPane", key: "3", mods: [.command]))
        viewMenu.addItem(makeMenuItem("Metal Thumbnail Grid", commandID: "layout.grid", key: "4", mods: [.command]))
        viewMenu.addItem(.separator())
        viewMenu.addItem(makeMenuItem("Toggle Dual-Pane Split", commandID: "pane.toggleDual", key: "d", mods: [.command]))
        viewMenu.addItem(makeMenuItem("Toggle Places Sidebar", commandID: "sidebar.toggle", key: "s", mods: [.command, .control]))
        viewMenu.addItem(makeMenuItem("Toggle Universal Preview", commandID: "preview.toggle", key: "p", mods: [.command, .option]))
        viewMenu.addItem(makeMenuItem("Toggle Deep Inspector", commandID: "inspector.toggle", key: "i", mods: [.command, .option]))
        viewMenu.addItem(makeMenuItem("Toggle Hidden Files", commandID: "view.toggleHidden", key: ".", mods: [.command, .shift]))
        viewItem.submenu = viewMenu

        // 5. Go Menu
        let goItem = NSMenuItem()
        mainMenu.addItem(goItem)
        let goMenu = NSMenu(title: "Go")
        goMenu.addItem(makeMenuItem("Back", commandID: "nav.back", key: "[", mods: [.command]))
        goMenu.addItem(makeMenuItem("Forward", commandID: "nav.forward", key: "]", mods: [.command]))
        goMenu.addItem(makeMenuItem("Enclosing Folder", commandID: "nav.up", key: String(UnicodeScalar(NSUpArrowFunctionKey)!), mods: [.command]))
        goMenu.addItem(makeMenuItem("Edit Location Path", commandID: "nav.goToPath", key: "l", mods: [.command]))
        goMenu.addItem(.separator())
        goMenu.addItem(makeMenuItem("Home", commandID: "nav.home", key: "H", mods: [.command, .shift]))
        goMenu.addItem(makeMenuItem("Root (/)", commandID: "nav.root", key: "", mods: []))
        goItem.submenu = goMenu

        // 6. Tools Menu
        let toolsItem = NSMenuItem()
        mainMenu.addItem(toolsItem)
        let toolsMenu = NSMenu(title: "Tools")
        toolsMenu.addItem(makeMenuItem("Merge / Conflict Matrix...", commandID: "file.mergeFolders", key: "", mods: []))
        toolsMenu.addItem(makeMenuItem("Atomic Swap Two Items", commandID: "file.swapAtomic", key: "", mods: []))
        toolsMenu.addItem(makeMenuItem("Copy BLAKE3 Hash", commandID: "forensics.copyBlake3", key: "", mods: []))
        toolsMenu.addItem(makeMenuItem("Open Terminal Here", commandID: "forensics.openTerminalHere", key: "", mods: []))
        toolsMenu.addItem(makeMenuItem("Background Jobs & History", commandID: "app.fileJobs", key: "", mods: []))
        toolsItem.submenu = toolsMenu

        // 7. Window Menu
        let winItem = NSMenuItem()
        mainMenu.addItem(winItem)
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = winMenu
        winItem.submenu = winMenu

        return mainMenu
    }

    private func makeMenuItem(_ title: String, commandID: String, key: String, mods: NSEvent.ModifierFlags) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(dispatchMenuCommand(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.representedObject = commandID
        item.target = self
        return item
    }

    @objc private func dispatchMenuCommand(_ sender: NSMenuItem) {
        guard let cmdID = sender.representedObject as? String else { return }
        mainWindowController?.executeCommand(id: cmdID, explicitSelection: nil)
    }
}
