import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let settings = Settings()
    private var statusItem: StatusItemController!
    private var engine: EdgeDragEngine?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = StatusItemController(settings: settings)

        engine = EdgeDragEngine(settings: settings)
        if engine == nil {
            statusItem.unsupportedReason = "Unsupported on this macOS version"
            return
        }

        statusItem.onToggleEnabled = { [weak self] enabled in
            guard let self, let engine = self.engine else { return }
            enabled ? engine.start() : engine.stop()
        }
        statusItem.onSettingsChanged = { [weak self] in
            self?.engine?.refreshSettings()
        }

        // Multitouch callbacks stop firing after sleep and when a trackpad is
        // attached or removed; re-enumerating the devices is the only recovery.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(handleWake),
                                    name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(handleWake),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(handleWake),
                                    name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        requestAccessibilityIfNeeded()

        if settings.isEnabled {
            engine?.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine?.stop()
    }

    @objc private func handleWake() {
        // Give the trackpad driver a moment to come back before re-enumerating.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.engine?.restartDevices()
        }
    }

    /// Posting events to the HID tap requires Accessibility. Without it the app
    /// reads the trackpad fine but the pointer never moves.
    ///
    /// Deliberately never blocks on a modal: an app that greets you with a
    /// dialog on every launch is worse than one that waits quietly. The system
    /// prompt is requested once, and after that the menu carries the warning
    /// until the permission is granted.
    private func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { return }

        let alreadyAsked = "didRequestAccessibilityPrompt"
        guard !UserDefaults.standard.bool(forKey: alreadyAsked) else { return }
        UserDefaults.standard.set(true, forKey: alreadyAsked)

        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}
