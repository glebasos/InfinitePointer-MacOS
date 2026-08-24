import AppKit
import ApplicationServices

/// Menu bar icon and dropdown. All configuration lives here — there is no
/// preferences window, which keeps the memory footprint down.
final class StatusItemController: NSObject, NSMenuDelegate {

    private let statusItem: NSStatusItem
    private let settings: Settings

    var onToggleEnabled: ((Bool) -> Void)?
    var onSettingsChanged: (() -> Void)?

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
        menu.removeAllItems()

        if let reason = unsupportedReason {
            let item = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(.separator())
            menu.addItem(quitItem())
            return
        }

        let toggle = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = settings.isEnabled ? .on : .off
        menu.addItem(toggle)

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
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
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

    @objc private func toggleEnabled() {
        settings.isEnabled.toggle()
        refreshIcon()
        onToggleEnabled?(settings.isEnabled)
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
        let target = !LoginItem.isEnabled
        if let error = LoginItem.setEnabled(target) {
            let alert = NSAlert()
            alert.messageText = "Could not \(target ? "enable" : "disable") Launch at Login"
            alert.informativeText = error + "\n\nThis usually means the app is not in /Applications."
            alert.runModal()
        }
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func refreshIcon() {
        statusItem.button?.appearsDisabled = !settings.isEnabled
    }
}
