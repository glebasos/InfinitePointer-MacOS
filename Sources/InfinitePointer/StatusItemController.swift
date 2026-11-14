import AppKit
import ApplicationServices

/// Menu bar icon and dropdown. All configuration lives here — there is no
/// preferences window, which keeps the memory footprint down.
final class StatusItemController: NSObject, NSMenuDelegate {

    private let statusItem: NSStatusItem
    private let settings: Settings

    var onToggleEdgeDrag: ((Bool) -> Void)?
    var onToggleDragging: ((Bool) -> Void)?
    var onSettingsChanged: (() -> Void)?
    /// Opening the menu is the one moment the user is definitely looking, so it
    /// is also when anything that may have been refused earlier — the event
    /// tap, the drag style — is worth re-checking.
    ///
    /// Handed the drag style the menu is about to show, so that it is read
    /// once per opening rather than once by each of them.
    var onMenuWillOpen: ((DragStyle) -> Void)?

    /// Set when the multitouch framework could not be loaded, so the menu can
    /// say so plainly instead of the app looking broken.
    var unsupportedReason: String?

    init(settings: Settings) {
        self.settings = settings
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                   accessibilityDescription: "InfinitePointer")
            button.image?.isTemplate = true
            if button.image == nil { button.title = "IP" }   // pre-SF-Symbols fallback
            button.toolTip = "InfinitePointer"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()
    }

    // MARK: Menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        let style = DragStyle.current()
        onMenuWillOpen?(style)
        refreshIcon()
        menu.removeAllItems()

        if let reason = unsupportedReason {
            let item = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(.separator())
            menu.addItem(quitItem())
            return
        }

        let edge = NSMenuItem(title: "Edge Drag Continuation",
                              action: #selector(toggleEdgeDrag), keyEquivalent: "")
        edge.target = self
        edge.state = settings.isEnabled ? .on : .off
        menu.addItem(edge)

        let dragging = NSMenuItem(title: "Trackpad Dragging",
                                  action: #selector(toggleDragging), keyEquivalent: "")
        dragging.target = self
        dragging.state = settings.handlesDragging ? .on : .off
        menu.addItem(dragging)

        // This one only works while macOS's own dragging is off, and that is
        // configured elsewhere — so say plainly which of the two is in charge
        // rather than leaving a switched-on feature looking broken.
        if settings.handlesDragging {
            let status = NSMenuItem(
                title: style == .unused
                    ? "Active — tap, then hold to drag"
                    : "⚠︎  Standing down — macOS is set to \(style.title)",
                action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)

            if style != .unused {
                let fix = NSMenuItem(title: "Open Trackpad Options…",
                                     action: #selector(openDraggingSettings), keyEquivalent: "")
                fix.target = self
                menu.addItem(fix)
            }
        }

        // Accessibility is what lets the app move the pointer. Without it the
        // app runs but silently does nothing, so surface it prominently.
        if !AXIsProcessTrusted() {
            menu.addItem(.separator())
            let warning = NSMenuItem(title: "⚠︎  Needs Accessibility permission", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
            let fix = NSMenuItem(title: "Open Accessibility Settings…",
                                 action: #selector(openAccessibilitySettings), keyEquivalent: "")
            fix.target = self
            menu.addItem(fix)
        }

        menu.addItem(.separator())
        menu.addItem(submenu(title: "Speed",
                             options: Settings.Speed.allCases.map { ($0.title, $0.rawValue) },
                             selected: settings.speed.rawValue,
                             action: #selector(selectSpeed(_:))))
        menu.addItem(submenu(title: "Edge Sensitivity",
                             options: Settings.EdgeSensitivity.allCases.map { ($0.title, $0.rawValue) },
                             selected: settings.edgeSensitivity.rawValue,
                             action: #selector(selectEdge(_:))))

        menu.addItem(.separator())
        // macOS can park the login item in a "needs approval" state that
        // shows as switched off here and cannot be switched on by asking
        // again. Say so, and let the click go to the place that can fix it.
        let login = NSMenuItem(title: LoginItem.needsApproval
                                   ? "Launch at Login (needs approval in System Settings…)"
                                   : "Launch at Login",
                               action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(quitItem())
    }

    private func submenu(title: String, options: [(String, Int)], selected: Int, action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (label, tag) in options {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = (tag == selected) ? .on : .off
            sub.addItem(item)
        }
        parent.submenu = sub
        return parent
    }

    private func quitItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Quit InfinitePointer", action: #selector(quit), keyEquivalent: "q")
        item.target = self
        return item
    }

    // MARK: Actions

    @objc private func toggleEdgeDrag() {
        settings.isEnabled.toggle()
        refreshIcon()
        onToggleEdgeDrag?(settings.isEnabled)
    }

    @objc private func toggleDragging() {
        settings.handlesDragging.toggle()
        refreshIcon()
        onToggleDragging?(settings.handlesDragging)
    }

    @objc private func selectSpeed(_ sender: NSMenuItem) {
        settings.speed = Settings.Speed(rawValue: sender.tag) ?? .normal
        onSettingsChanged?()
    }

    @objc private func selectEdge(_ sender: NSMenuItem) {
        settings.edgeSensitivity = Settings.EdgeSensitivity(rawValue: sender.tag) ?? .normal
        onSettingsChanged?()
    }

    @objc private func toggleLoginItem() {
        if LoginItem.needsApproval {
            LoginItem.openApprovalSettings()
            return
        }
        let target = !LoginItem.isEnabled
        if let error = LoginItem.setEnabled(target) {
            let alert = NSAlert()
            alert.messageText = "Could not \(target ? "enable" : "disable") Launch at Login"
            alert.informativeText = error + "\n\nThis usually means the app is not in /Applications."
            alert.runModal()
        }
    }

    /// Accessibility ▸ Pointer Control, where "Use trackpad for dragging" lives.
    @objc private func openDraggingSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?Seeing_Pointer")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// Dimmed whenever the app is doing nothing: both features off, or no
    /// Accessibility grant, which leaves everything switched on but inert.
    /// The second used to look exactly like a working app.
    func refreshIcon() {
        let anythingOn = settings.isEnabled || settings.handlesDragging
        let trusted = AXIsProcessTrusted()
        statusItem.button?.appearsDisabled = !anythingOn || !trusted
        statusItem.button?.toolTip = trusted
            ? "InfinitePointer"
            : "InfinitePointer — needs Accessibility permission"
    }
}
