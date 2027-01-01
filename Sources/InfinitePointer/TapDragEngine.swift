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
        // The outer bound on the gap between the tap lifting and the hold
        // landing is `Settings.dragWindow`, 250 ms, which is no longer in the
        // menu — `deliberateGap` below took over the job it was there for.
        /// How long the hold must last before it becomes a drag. Comfortably
        /// longer than the tap-to-click threshold, so a quick double-tap stays a
        /// double-click rather than turning into a zero-length drag.
        static let holdToDrag: Double = 0.18
        /// …or how far it must travel, whichever comes first. A drag that opens
        /// with movement should not have to wait out the hold timer — but only
        /// when the gap before it says the movement was meant as a drag. See
        /// `deliberateGap`.
        static let moveToDrag: Float = 0.010
        /// How soon after the tap a re-plant has to land to be read as part of
        /// the same gesture.
        ///
        /// Measured on this machine: across 11 deliberate tap-drags every
        /// re-plant landed 80–128 ms after the tap lifted, and across 6
        /// click-then-move-the-pointer-away gestures every one landed at
        /// 136 ms or later. Nothing else separated them — the two overlap
        /// almost exactly on opening speed (0.32–0.84 pad/s deliberate against
        /// 0.20–2.66 accidental), so how fast the finger leaves says nothing
        /// about what it meant.
        ///
        /// Frames arrive every 8 ms, so that is one frame of margin, which is
        /// far too little to hang a yes/no on. It is not one: a gap past this
        /// does not forbid a drag, it only means movement no longer starts one
        /// and the finger has to sit still for `holdToDrag` instead. Landing on
        /// the wrong side of it costs 180 ms, not the gesture.
        static let deliberateGap: Double = 0.130
        /// How long someone else's button press must last before this stands
        /// aside for it. Tap-to-click posts its own press and release about
        /// 19 ms apart — at 125 Hz that is sampled often enough to land on it,
        /// and treating it as a real click-and-hold would abandon the gesture
        /// that this app's own opening tap just started.
        static let foreignClickHold: Double = 0.05
        /// How long after this app's own press before the button reading up
        /// means someone else released it. A posted event takes a moment to
        /// reach the window server, and until it does the state still says up.
        static let pressSettle: Double = 0.10
        /// Least time between two reads of the drag-style preferences.
        static let styleRecheck: Double = 1.0

        /// Points in the opening of a hold at which its travel is recorded, for
        /// tuning the rule that has to tell a drag being planted apart from the
        /// pointer being swept away from something just clicked. See
        /// `logOpening`. Measurement only — nothing reads these to decide.
        static let openCheckpoints: [Double] = [0.020, 0.040, 0.060, 0.100]
        /// Frames whose timestamps are this close together say nothing useful
        /// about speed; dividing by the interval would report a wild one.
        static let minSampleTime: Double = 0.004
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
        /// A gesture was given up with a finger still down. Nothing new may
        /// start until the pad clears, or the rest of that contact could be
        /// read as a fresh opening tap.
        case spent
    }

    private let source: FrameSource
    private let writer: DragOutput
    private let buttonIsDown: () -> Bool
    private let systemStyle: () -> DragStyle
    private let settings: Settings
    private var token: TrackpadSource.Token?

    /// Cached from settings so the hot path never touches UserDefaults.
    private var tapGap: Double = 0.25

    // MARK: Multitouch-thread state

    /// Held for the whole of each frame, and by every control below that
    /// touches the state the frames use. Control comes from the main thread —
    /// switching the feature off, a wake — and without this it could end a
    /// drag at the same moment a frame was ending or continuing it. Only
    /// contended when that actually happens.
    private let frameLock = UnfairLock()
    /// Whether frames should be acted on. A frame already in flight when the
    /// feature is switched off still arrives after the unsubscribe.
    private var isLive = false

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

    // MARK: Opening-motion measurement

    /// Travel at each of `K.openCheckpoints`, -1 for one not reached. Fixed
    /// size so the hot path never allocates.
    private var openTravel = [Float](repeating: -1, count: K.openCheckpoints.count)
    private var openReached = 0
    private var openPeakSpeed: Double = 0
    private var openGap: Double = 0
    private var lastHoldX: Float = 0
    private var lastHoldY: Float = 0
    private var lastHoldTime: Double = 0

    // MARK: Shared with the main thread

    private let lock = UnfairLock()
    private var systemDraggingIsOff = false

    /// Whether the app is currently the one recognising drags. False whenever
    /// macOS is configured to do it, which is when this must not interfere.
    var isActive: Bool { lock.locked { systemDraggingIsOff } }

    var isRunning: Bool { token != nil }

    init(settings: Settings, source: FrameSource, writer: DragOutput,
         buttonIsDown: @escaping () -> Bool = leftButtonIsDown,
         systemStyle: @escaping () -> DragStyle = DragStyle.current) {
        self.buttonIsDown = buttonIsDown
        self.systemStyle = systemStyle
        self.settings = settings
        self.source = source
        self.writer = writer
        refreshSettings()
    }

    func refreshSettings() {
        let gap = settings.dragWindow
        frameLock.locked { tapGap = gap }
    }

    // MARK: Control

    func start() {
        guard token == nil else { return }
        refreshStyle()
        Trace.drag.debug("started — \(self.isActive ? "active" : "standing down, macOS is doing the dragging", privacy: .public)")
        frameLock.locked {
            phase = .idle
            isLive = true
        }
        token = source.subscribe { [weak self] touches, timestamp in
            self?.handle(touches, at: timestamp)
        }
    }

    func stop() {
        frameLock.locked {
            isLive = false
            cancelLocked()
        }
        if let token { source.unsubscribe(token) }
        token = nil
    }

    /// End any drag in progress and start over. For the moment before the
    /// trackpad is re-enumerated: the frame that would have reported the
    /// lift may never come, and the button must not stay down waiting for it.
    func reset() {
        frameLock.locked { cancelLocked() }
    }

    private func cancelLocked() {
        if case .dragging = phase { endDrag() }
        phase = .idle
        // The frame that would have cleared these may never come, and a stale
        // "several fingers" would disqualify the first tap afterwards.
        sawMultipleContacts = false
        lastContacts = 0
        buttonDownSince = 0
    }

    /// Re-read the configuration. Cheap, and worth doing whenever the user is
    /// demonstrably present — waking the machine, opening the menu.
    ///
    /// Includes the drag window, which nothing in the menu writes any more: a
    /// hand-edited `defaults write` is now the only way it changes, and picking
    /// it up on the next menu open beats making someone relaunch the app.
    func refresh(style: DragStyle? = nil) {
        refreshStyle(style)
        refreshSettings()
    }

    private func refreshStyle(_ style: DragStyle? = nil) {
        let off = (style ?? systemStyle()) == .unused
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
        frameLock.locked {
            guard isLive else { return }
            handleLocked(touches, at: timestamp)
        }
    }

    private func handleLocked(_ touches: [Touch], at timestamp: Double) {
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
                return
            }
            // A physical click in the middle of the drag: its release has
            // already lifted the button this drag was holding. Carrying on
            // would report drag motion with no button down, and the release
            // on lift would be a stray second one.
            if timestamp - phaseSince > K.pressSettle,
               !buttonIsDown() {
                Trace.drag.debug("drag abandoned — button released elsewhere")
                writer.abandonDrag()
                buttonDownSince = 0
                phase = .spent
            }
            // The motion itself is reported by the writer's per-frame flush,
            // which also folds in whatever the edge engine asked for. Posting
            // it here as well would fight that.
            return
        }

        // Ahead of the foreign-press check below, which would otherwise send
        // a spent contact back to idle while it is still on the pad.
        if case .spent = phase {
            if count == 0 { phase = .idle }
            return
        }

        // Someone else's button press outranks this — but only once it has
        // lasted long enough to be a real one. See `foreignClickHold`.
        if buttonIsDown() {
            if buttonDownSince == 0 { buttonDownSince = timestamp }
            if timestamp - buttonDownSince > K.foreignClickHold {
                // The button usually comes up a few frames before the finger
                // does, and those few frames would pass for an opening tap.
                phase = count == 0 ? .idle : .spent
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
                    openGap = timestamp - armedAt
                    enter(.hold, at: timestamp, x: x, y: y)
                } else {
                    enter(.touch, at: timestamp, x: x, y: y)
                }
            } else if count > 1 {
                phase = .idle
            }

        case .hold:
            guard count == 1 else {
                logOpening("abandoned, pad changed", at: timestamp)
                phase = .idle
                break
            }
            travel = max(travel, distance(x, y))
            sampleOpening(x, y, at: timestamp)

            // A finger that has sat still this long is holding something, and
            // how it got here no longer matters.
            if timestamp - phaseSince >= K.holdToDrag {
                beginDrag(at: timestamp)
                break
            }
            guard travel >= K.moveToDrag else { break }

            // Movement this early is either a drag being pushed or the pointer
            // being swept away from whatever the tap just clicked. The gap
            // before it is the only thing measured that tells them apart.
            if openGap <= K.deliberateGap {
                beginDrag(at: timestamp)
            } else {
                logOpening("abandoned, read as a pointer sweep", at: timestamp)
                // Not idle: what is left of a short sweep looks like a tap,
                // and would arm a drag for the next touch.
                phase = .spent
            }

        case .dragging, .spent:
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
        if case .hold = next {
            for i in openTravel.indices { openTravel[i] = -1 }
            openReached = 0
            openPeakSpeed = 0
            lastHoldX = x
            lastHoldY = y
            lastHoldTime = timestamp
        }
    }

    // MARK: Opening-motion measurement

    /// Record how the hold opened: how far it had travelled at each checkpoint,
    /// and the fastest it moved between two frames.
    ///
    /// Costs a square root and a couple of comparisons per frame, and decides
    /// nothing. It is here because the rule that tells a planted drag from a
    /// pointer sweep is worth deriving from real gestures rather than guessed
    /// at, the way every other constant in this file was.
    private func sampleOpening(_ x: Float, _ y: Float, at timestamp: Double) {
        let dt = timestamp - lastHoldTime
        if dt >= K.minSampleTime {
            let dx = Double(x - lastHoldX)
            let dy = Double(y - lastHoldY)
            openPeakSpeed = max(openPeakSpeed, (dx * dx + dy * dy).squareRoot() / dt)
            lastHoldX = x
            lastHoldY = y
            lastHoldTime = timestamp
        }
        let held = timestamp - phaseSince
        while openReached < K.openCheckpoints.count, held >= K.openCheckpoints[openReached] {
            openTravel[openReached] = travel
            openReached += 1
        }
    }

    /// One line per hold, whichever way it went. Speeds are in pad widths per
    /// second, the same unit the edge engine measures headings in — 0.20 there
    /// is about 3 cm/s, so 1.0 is roughly 15 cm/s.
    private func logOpening(_ verdict: String, at timestamp: Double) {
        guard case .hold = phase else { return }
        let profile = K.openCheckpoints.indices
            .map { openTravel[$0] < 0 ? "  --  " : String(format: "%.3f", openTravel[$0]) }
            .joined(separator: " ")
        let line = String(format: "opening: gap %3d ms  travel@20/40/60/100ms %@  peak %5.2f pad/s  -> %@ after %d ms",
                          Int((openGap * 1000).rounded()), profile, openPeakSpeed,
                          verdict, Int(((timestamp - phaseSince) * 1000).rounded()))
        Trace.drag.debug("\(line, privacy: .public)")
    }

    private func distance(_ x: Float, _ y: Float) -> Float {
        let dx = x - originX
        let dy = y - originY
        return (dx * dx + dy * dy).squareRoot()
    }

    private func beginDrag(at timestamp: Double) {
        logOpening("drag", at: timestamp)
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
