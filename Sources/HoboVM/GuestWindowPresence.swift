import AppKit

/// How a guest's window comes and goes, the same for a VM's (`VMWindow`) and a simulator's
/// (`SimulatorWindow`): while one shows, the process is a regular app (Dock, ⌘Tab, its own menu
/// bar, full screen); hidden, it goes back to `.accessory`, out of the Dock.
@MainActor
enum GuestWindowPresence {
    /// Shows `window` in front and tries to take focus. A process launchd started can't always
    /// take focus from the active app (cooperative activation), so the window may need a click.
    /// Without `activate` (an integration test's `view`, a restore bringing a window back) it
    /// takes nothing from the person at the Mac: hobo stays out of the Dock and the window goes
    /// behind every other. `menu` is rebuilt by the caller on every show, since its items target
    /// that window.
    static func show(_ window: NSWindow, icon: NSImage?, menu: NSMenu, activate: Bool) {
        // An `.accessory` app never owns the menu bar, so clicking it sent the window behind the
        // active app, and it had no ⌘Tab entry or full-screen Space.
        if activate {
            NSApp.setActivationPolicy(.regular)
            // After the policy change: the Dock keeps the generic icon if this is set before it.
            NSApp.applicationIconImage = icon
        }
        NSApp.mainMenu = menu
        if activate {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            NSApp.activate()
        } else if !window.isVisible {
            window.orderBack(nil)
        }
    }

    /// Takes the window off screen and the process out of the Dock.
    static func withdraw(_ window: NSWindow) {
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    /// A menu bar of `menus`, then the standard Window menu.
    static func menuBar(_ menus: [NSMenu]) -> NSMenu {
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreen = windowMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        NSApp.windowsMenu = windowMenu

        let bar = NSMenu()
        for submenu in menus + [windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            bar.addItem(item)
        }
        return bar
    }
}
