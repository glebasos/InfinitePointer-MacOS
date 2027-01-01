import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let settings = Settings()
    private let writer = PointerWriter()
    private var statusItem: StatusItemController!
    private var source: TrackpadSource?
    private var edgeDrag: EdgeDragEngine?
    private var tapDrag: TapDragEngine?
    private var deviceWatcher: DeviceWatcher?
    /// The one restart scheduled by the most recent wake or device change. A
    /// normal wake posts two or three notifications in quick succession, and
    /// each used to schedule its own re-enumeration.
    private var pendingRestart: DispatchWorkItem?
    private var signalSources: [DispatchSourceSignal] = []
    /// False while another user is at the machine. The trackpad still reports
    /// to this process then, and their gestures are not ours to act on.
    private var sessionIsActive = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies — the installed app and a dev build, say — would each
        // press, release and pan, and every drag would happen twice.
        if anotherInstanceIsRunning() {
            NSApp.terminate(nil)
            return
        }

        statusItem = StatusItemController(settings: settings)

        guard let source = TrackpadSource() else {
            statusItem.unsupportedReason = "Unsupported on this macOS version"
            return
        }
        self.source = source
        // One drag event per frame, after both engines have contributed to it.
        source.afterFrame = { [writer] in writer.flushDrag() }

        let edgeDrag = EdgeDragEngine(settings: settings, source: source, writer: writer)
        let tapDrag = TapDragEngine(settings: settings, source: source, writer: writer)
        self.edgeDrag = edgeDrag
        self.tapDrag = tapDrag

        statusItem.onToggleEdgeDrag = { enabled in
            enabled ? edgeDrag.start() : edgeDrag.stop()
        }
        statusItem.onToggleDragging = { enabled in
            enabled ? tapDrag.start() : tapDrag.stop()
        }
        statusItem.onSettingsChanged = { [weak self] in
            self?.edgeDrag?.refreshSettings()
            self?.tapDrag?.refreshSettings()
        }
        statusItem.trackpadIsMissing = { [weak source] in !(source?.isRunning ?? true) }
        statusItem.onMenuWillOpen = { [weak self] style in
            self?.tapDrag?.refresh(style: style)
        }

        // Multitouch callbacks stop firing after sleep and when a trackpad is
        // attached or removed; re-enumerating the devices is the only recovery.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(handleWake),
                                    name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(handleWake),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(handleSleep),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(sessionBecameActive),
                                    name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(sessionResignedActive),
                                    name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        quitCleanlyOnSignals()

        let watcher = DeviceWatcher()
        watcher.onChange = { [weak self] in self?.scheduleRestart(after: 1.0) }
        deviceWatcher = watcher

        // Posted whenever the Accessibility list changes. The grant itself
        // takes a moment to land after the notification, hence the delay.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSNotification.Name("com.apple.accessibility.api"), object: nil)

        requestAccessibilityIfNeeded()

        if settings.isEnabled { edgeDrag.start() }
        if settings.handlesDragging { tapDrag.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        edgeDrag?.stop()
        tapDrag?.stop()
    }

    @objc private func handleWake() {
        // Give the trackpad driver a moment to come back before re-enumerating.
        scheduleRestart(after: 1.5)
    }

    /// The lift is not reported to a sleeping app, so a drag still running here
    /// would hold the button down until the next touch after waking.
    @objc private func handleSleep() {
        tapDrag?.reset()
    }

    @objc private func sessionResignedActive() {
        sessionIsActive = false
        pendingRestart?.cancel()
        pendingRestart = nil
        tapDrag?.reset()
        source?.suspend()
    }

    @objc private func sessionBecameActive() {
        sessionIsActive = true
        handleWake()
    }

    /// `kill`, `pkill` and `make install` end a process without asking it, and
    /// ending in the middle of a drag leaves the mouse button held down.
    private func quitCleanlyOnSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Let the last notification of a burst be the one that re-enumerates.
    private func scheduleRestart(after delay: TimeInterval) {
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionIsActive else { return }
            self.pendingRestart = nil
            // Re-enumerating can swallow the frame that reports a lift, and
            // a drag waiting for it would hold the button down until the
            // next touch. A drag that survives a restart is not worth that.
            self.tapDrag?.reset()
            self.source?.restart()
            self.edgeDrag?.reset()
            self.tapDrag?.refresh()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func accessibilityChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.statusItem?.refreshIcon()
        }
    }

    private func anotherInstanceIsRunning() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    /// Both features need Accessibility to post events at all: one to move the
    /// pointer, the other to press and release the button. Without it the app
    /// reads the trackpad fine and nothing else happens.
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
