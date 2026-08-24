import AppKit
import ApplicationServices

/// Menu bar icon and dropdown. All configuration lives here — there is no
/// preferences window, which keeps the memory footprint down.
final class StatusItemController: NSObject, NSMenuDelegate {

    private let statusItem: NSStatusItem
    private let settings: Settings
    /// Live readout beside the slider. Rebuilt with the menu each time it opens.
    private weak var dragWindowValue: NSTextField?

    var onToggleEdgeDrag: ((Bool) -> Void)?
    var onToggleDragging: ((Bool) -> Void)?
    var onSettingsChanged: (() -> Void)?
    /// Opening the menu is the one moment the user is definitely looking, so it
    /// is also when anything that may have been refused earlier — the event
    /// tap, the drag style — is worth re-checking.
    var onMenuWillOpen: (() -> Void)?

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
        onMenuWillOpen?()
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
            let style = DragStyle.current()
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
            } else {
                menu.addItem(dragWindowItem())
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

    /// A slider rather than another submenu of fixed steps: this is the one
    /// setting where the right value is whatever suits the user's hands, and
    /// finding it means nudging and trying, not picking from a list.
    private func dragWindowItem() -> NSMenuItem {
        let width: CGFloat = 236
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 46))

        let title = NSTextField(labelWithString: "Drag window")
        title.font = .menuFont(ofSize: 13)
        title.frame = NSRect(x: 21, y: 25, width: 120, height: 16)
        container.addSubview(title)

        let value = NSTextField(labelWithString: "")
        value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.alignment = .right
        value.frame = NSRect(x: width - 90, y: 26, width: 70, height: 14)
        container.addSubview(value)
        dragWindowValue = value

        let slider = NSSlider(value: settings.dragWindow * 1000,
                              minValue: Settings.dragWindowRange.lowerBound * 1000,
                              maxValue: Settings.dragWindowRange.upperBound * 1000,
                              target: self,
                              action: #selector(dragWindowChanged(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.frame = NSRect(x: 20, y: 4, width: width - 40, height: 18)
        container.addSubview(slider)

        refreshDragWindowValue()

        let item = NSMenuItem()
        item.view = container
        return item
    }

    @objc private func dragWindowChanged(_ sender: NSSlider) {
        settings.dragWindow = sender.doubleValue / 1000
        refreshDragWindowValue()
        onSettingsChanged?()
    }

    private func refreshDragWindowValue() {
        dragWindowValue?.stringValue = "\(Int((settings.dragWindow * 1000).rounded())) ms"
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

    private func refreshIcon() {
        let anythingOn = settings.isEnabled || settings.handlesDragging
        statusItem.button?.appearsDisabled = !anythingOn
    }
}
