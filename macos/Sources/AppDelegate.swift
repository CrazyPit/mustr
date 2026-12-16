import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var main: MainWindowController!
    private lazy var settings = SettingsWindowController()

    @objc func showSettings(_ sender: Any?) { settings.showWindow(nil) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        main = MainWindowController()
        NSApp.mainMenu = makeMenu()
        main.start()
        Mustr.shared.setUpCommand()
        NSApp.activate(ignoringOtherApps: true)
        #if DEBUG
            TestDriver.start(main)
        #endif
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        main.showWindow(nil)
        return true
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        let (count, busy) = (main.runningSessions, main.busySessions)
        guard count > 0, !isLoggingOut else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Quitting stops 1 agent" : "Quitting stops \(count) agents"
        alert.informativeText =
            (busy > 0 ? "In the middle of a turn: \(busy). " : "")
            + "Hide mustr instead and they keep running; its Dock icon brings the window back."
        // Return must never stop an agent, so quitting is not the default.
        alert.addButton(withTitle: "Hide")
        alert.addButton(withTitle: "Quit and Stop").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: app.hide(nil)
        case .alertSecondButtonReturn: return .terminateNow
        default: break
        }
        return .terminateCancel
    }

    /// The system gives a reason only when the session ends: log out, restart, shut
    /// down. The user has confirmed that already, and a dialog would hold it up.
    private var isLoggingOut: Bool {
        NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }

    func applicationWillTerminate(_ notification: Notification) { main.stopAll() }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            item.submenu = NSMenu(title: title)
            items.forEach(item.submenu!.addItem)
            bar.addItem(item)
        }
        /// Without a target, an item goes to whatever has the focus.
        func item(
            _ title: String, _ action: Selector, _ key: String = "",
            _ mods: NSEvent.ModifierFlags = .command, to target: AnyObject? = nil, tag: Int = 0
        ) -> NSMenuItem {
            // Under a Russian layout AppKit matches a lowercase "w" with a shift
            // mask to plain ⌘W; an uppercase letter is unambiguous.
            let key = mods.contains(.shift) ? key.uppercased() : key
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = target
            item.tag = tag
            return item
        }
        typealias Main = MainWindowController
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)

        menu("mustr", [
            item("About mustr", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ",", to: self),
            .separator(),
            item("Hide mustr", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            item("Quit mustr", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("File", [
            item("New Workspace…", #selector(Main.newWorkspace(_:)), "n", to: main),
            item("New Project…", #selector(Main.newProject(_:)), "n", [.command, .shift], to: main),
            item("Add Source Folder…", #selector(Main.addSource(_:)), "o", [.command, .shift], to: main),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ])
        menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        menu("View", [
            item("Bigger Text", #selector(TerminalView.biggerText(_:)), "="),
            item("Smaller Text", #selector(TerminalView.smallerText(_:)), "-"),
            item("Actual Size", #selector(TerminalView.actualSize(_:)), "0"),
            .separator(),
            item("Clear Screen", #selector(TerminalView.clearScreen(_:)), "k"),
            .separator(),
            item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "b", to: main.split),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        menu("Workspace", [
            item("Next Workspace", #selector(Main.nextWorkspace(_:)), down, [.command, .option], to: main),
            item("Previous Workspace", #selector(Main.previousWorkspace(_:)), up, [.command, .option], to: main),
            item("Next Needing Attention", #selector(Main.nextAttention(_:)), "j", to: main),
            .separator(),
            item("Rename", #selector(Main.renameWorkspace(_:)), "r", [.command, .shift], to: main),
            item("Edit Description…", #selector(Main.describeWorkspace(_:)), to: main),
            item("Show in Finder", #selector(Main.revealWorkspace(_:)), "f", [.command, .shift], to: main),
            item("Copy Path", #selector(Main.copyPath(_:)), "c", [.command, .option], to: main),
            item("Move to Trash…", #selector(Main.trashWorkspace(_:)), to: main),
            .separator(),
        ] + (1...9).map {
            item("Workspace \($0)", #selector(Main.goToWorkspace(_:)), "\($0)", to: main, tag: $0)
        })
        menu("Agent", [
            item("Open Agent", #selector(Main.openAgent(_:)), "\r", to: main),
            item("Close Agent", #selector(Main.closeAgent(_:)), "w", to: main),
            .separator(),
            item("New Agent…", #selector(Main.newAgent(_:)), "t", to: main),
            item("Next Agent", #selector(Main.nextAgent(_:)), "]", [.command, .shift], to: main),
            item("Rename Agent", #selector(Main.renameAgent(_:)), to: main),
            item("Remove Agent", #selector(Main.removeAgent(_:)), to: main),
        ])
        let window = NSMenuItem()
        window.submenu = NSMenu(title: "Window")
        window.submenu!.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        bar.addItem(window)
        NSApp.windowsMenu = window.submenu
        return bar
    }
}
