import Foundation
import CoreGraphics

/// Performs the drag gesture itself, instead of asking macOS to.
///
/// Measured on this machine: after your fingers leave the pad, macOS will not
/// begin another drag for ~600–750 ms. Identical tap-and-hold gestures are
/// accepted at 598 ms and ignored at 412 ms. That window is timed from the
/// physical lift and is indifferent to the mouse button, which is why
/// synthesising an early release — the trick every tool in this space uses —
/// does not shorten it by a millisecond. The cooldown belongs to the trackpad
/// driver's gesture recogniser, upstream of every event API there is.
///
/// The only way past it is to not use that recogniser. With "Use trackpad for
/// dragging" switched off in Accessibility, this watches the raw contact stream
/// for tap → gap → hold and drives the drag directly: press on the hold,
/// release the instant the pad clears, and nothing in between — pointer motion
/// is still the system's own. A synthetic `leftMouseDown` leaves the button
/// logically down, but the window server goes on reporting the finger as
/// `mouseMoved` rather than `leftMouseDragged`, so `MotionTap` retypes those in
/// place for the length of the drag.
///
/// Nothing to wait for, so a drag can start again immediately.
///
/// It stands down the moment macOS's own dragging is switched back on, so the
/// two can never both be recognising the same gesture.
final class TapDragEngine {

    private enum K {
        /// Deliberately far below the edge engine's 0.30: that one is rejecting
        /// a knuckle leaning on the rim, whereas a quick deliberate tap can read
        /// as little as 0.2, and missing it loses the whole gesture. Palm
        /// rejection here comes from the tap-then-hold shape instead.
        static let minContactSize: Float = 0.10
        /// Longest a contact may last and still count as the opening tap.
        static let tapMaxDuration: Double = 0.30
        /// In normalized pad units — about 4 mm on a built-in trackpad.
        static let tapMaxTravel: Float = 0.03
        // The gap between the tap lifting and the hold landing is the one
        // threshold the user can set — see `Settings.dragWindow`.
        /// How long the hold must last before it becomes a drag. Comfortably
        /// longer than the tap-to-click threshold, so a quick double-tap stays a
        /// double-click rather than turning into a zero-length drag.
        static let holdToDrag: Double = 0.18
        /// …or how far it must travel, whichever comes first. A drag that opens
        /// with movement should not have to wait out the hold timer.
        static let moveToDrag: Float = 0.010
        /// How long someone else's button press must last before this stands
        /// aside for it. Tap-to-click posts its own press and release about
        /// 19 ms apart — at 125 Hz that is sampled often enough to land on it,
        /// and treating it as a real click-and-hold would abandon the gesture
        /// that this app's own opening tap just started.
        static let foreignClickHold: Double = 0.05
        /// Least time between two reads of the drag-style preferences.
        static let styleRecheck: Double = 1.0
    }

    private enum Phase {
        case idle
        /// A contact that has earned nothing yet, and may become the opening tap.
        case touch
        /// The opening tap has lifted. A hold landing soon becomes a drag.
        case armed
        /// The hold is down, waiting to qualify.
        case hold
        case dragging
    }

    private let source: TrackpadSource
    private let writer: PointerWriter
    private let settings: Settings
    private var token: TrackpadSource.Token?

    /// Cached from settings so the hot path never touches UserDefaults.
    private var tapGap: Double = 0.25

    // MARK: Multitouch-thread state

    private var phase: Phase = .idle
    private var phaseSince: Double = 0
    private var originX: Float = 0
    private var originY: Float = 0
    private var travel: Float = 0
    private var armedAt: Double = 0
    private var lastContacts = 0
    private var lastStyleCheck: Double = 0
    private var buttonDownSince: Double = 0
    /// Whether more than one finger has been on the pad since it was last
    /// clear. Fingers do not leave together at the end of a two-finger scroll,
    /// so the tail of one looks exactly like a short stationary tap — and
    /// without this, scrolling and then moving the pointer starts a drag.
    private var sawMultipleContacts = false

    // MARK: Shared with the main thread

    private let lock = UnfairLock()
    private var systemDraggingIsOff = false

    /// Whether the app is currently the one recognising drags. False whenever
    /// macOS is configured to do it, which is when this must not interfere.
    var isActive: Bool { lock.locked { systemDraggingIsOff } }

    var isRunning: Bool { token != nil }

    init(settings: Settings, source: TrackpadSource, writer: PointerWriter) {
        self.settings = settings
        self.source = source
        self.writer = writer
        refreshSettings()
    }

    func refreshSettings() {
        tapGap = settings.dragWindow
    }

    // MARK: Control

    func start() {
        guard token == nil else { return }
        refreshStyle()
        Trace.drag.debug("started — \(self.isActive ? "active" : "standing down, macOS is doing the dragging", privacy: .public)")
        token = source.subscribe { [weak self] touches, timestamp in
            self?.handle(touches, at: timestamp)
        }
    }

    func stop() {
        if case .dragging = phase { endDrag() }
        if let token { source.unsubscribe(token) }
        token = nil
        phase = .idle
    }

    /// Re-read the configuration. Cheap, and worth doing whenever the user is
    /// demonstrably present — waking the machine, opening the menu.
    func refresh() {
        refreshStyle()
    }

    private func refreshStyle() {
        let off = DragStyle.current() == .unused
        let changed = lock.locked { () -> Bool in
            let was = systemDraggingIsOff
            systemDraggingIsOff = off
            return was != off
        }
        if changed {
            Trace.drag.debug("system dragging \(off ? "off — taking over" : "on — standing down", privacy: .public)")
        }
    }

    // MARK: Frame handling — multitouch thread, ~125 Hz

    private func handle(_ touches: [Touch], at timestamp: Double) {
        var count = 0
        var x: Float = 0
        var y: Float = 0
        for touch in touches where touch.isTouching && touch.size >= K.minContactSize {
            count += 1
            x += touch.x
            y += touch.y
        }
        if count > 0 {
            x /= Float(count)
            y /= Float(count)
        }
        if count > 1 { sawMultipleContacts = true }
        defer { if count == 0 { sawMultipleContacts = false } }

        // Reading preferences is an IPC round trip and must not happen on this
        // thread. Hand it to the main thread, only when a touch sequence starts,
        // and at most once a second — the answer only changes when the user has
        // been to System Settings.
        if count > 0, lastContacts == 0, timestamp - lastStyleCheck > K.styleRecheck {
            lastStyleCheck = timestamp
            DispatchQueue.main.async { [weak self] in self?.refreshStyle() }
        }
        lastContacts = count

        guard isActive else {
            if case .dragging = phase { endDrag() }
            phase = .idle
            return
        }

        if case .dragging = phase {
            if count == 0 {
                endDrag()
                phase = .idle
            }
            // The motion itself is reported by the writer's per-frame flush,
            // which also folds in whatever the edge engine asked for. Posting
            // it here as well would fight that.
            return
        }

        // Someone else's button press outranks this — but only once it has
        // lasted long enough to be a real one. See `foreignClickHold`.
        if CGEventSource.buttonState(.combinedSessionState, button: .left) {
            if buttonDownSince == 0 { buttonDownSince = timestamp }
            if timestamp - buttonDownSince > K.foreignClickHold {
                phase = .idle
                return
            }
        } else {
            buttonDownSince = 0
        }

        switch phase {
        case .idle:
            if count == 1 { enter(.touch, at: timestamp, x: x, y: y) }

        case .touch:
            if count == 0 {
                let held = timestamp - phaseSince
                // A gesture is only over when the pad is empty, not when it is
                // down to its last finger.
                let wasTap = held <= K.tapMaxDuration
                    && travel <= K.tapMaxTravel
                    && !sawMultipleContacts
                let verdict = wasTap ? "armed"
                    : sawMultipleContacts ? "not a tap (tail of a multi-finger gesture)"
                    : "not a tap"
                Trace.drag.debug("tap ended after \(Int(held * 1000)) ms, travel \(self.travel) → \(verdict, privacy: .public)")
                phase = wasTap ? .armed : .idle
                armedAt = timestamp
            } else if count > 1 {
                phase = .idle
            } else {
                travel = max(travel, distance(x, y))
            }

        case .armed:
            // Frames stop entirely while the pad is clear, so the gap can only
            // be judged when the next contact actually arrives.
            if count == 1 {
                if timestamp - armedAt <= tapGap {
                    enter(.hold, at: timestamp, x: x, y: y)
                } else {
                    enter(.touch, at: timestamp, x: x, y: y)
                }
            } else if count > 1 {
                phase = .idle
            }

        case .hold:
            guard count == 1 else { phase = .idle; break }
            travel = max(travel, distance(x, y))
            if timestamp - phaseSince >= K.holdToDrag || travel >= K.moveToDrag {
                beginDrag(at: timestamp)
            }

        case .dragging:
            break
        }
    }

    private func enter(_ next: Phase, at timestamp: Double, x: Float, y: Float) {
        Trace.drag.debug("\(String(describing: next), privacy: .public)")
        phase = next
        phaseSince = timestamp
        originX = x
        originY = y
        travel = 0
    }

    private func distance(_ x: Float, _ y: Float) -> Float {
        let dx = x - originX
        let dy = y - originY
        return (dx * dx + dy * dy).squareRoot()
    }

    private func beginDrag(at timestamp: Double) {
        let posted = writer.pressDrag()
        Trace.drag.debug("drag start posted=\(posted)")
        guard posted else { phase = .idle; return }
        phase = .dragging
        phaseSince = timestamp
    }

    private func endDrag() {
        let posted = writer.releaseDrag()
        Trace.drag.debug("drag end posted=\(posted)")
        buttonDownSince = 0
    }
}
