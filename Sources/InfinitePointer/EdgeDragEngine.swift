import Foundation
import CoreGraphics

/// The actual behaviour: while a drag is in progress and a finger is parked at
/// the physical edge of the trackpad, keep the pointer travelling that way.
///
/// "That way" is not just the edge normal. Every contact's recent motion is
/// smoothed as it moves, so by the time a finger reaches the rim the app
/// already knows which way it was heading — and a drag that ran diagonally into
/// the right edge carries on diagonally instead of snapping to straight right.
///
/// A finger only counts as parked at the edge if it got there by travelling:
/// one that touched down inside the edge band and stayed there is a tap or a
/// click that landed near the rim, and gets no pan until it pushes outward.
///
/// The multitouch frame callback *is* the clock. It fires at ~125 Hz while any
/// finger is in contact and stops entirely when the pad is untouched, so there
/// is no timer and no polling anywhere — idle cost is zero scheduled work.
final class EdgeDragEngine {

    // Tuning constants, derived from measured trackpad data (see spike/).
    private enum K {
        /// Contact area below this is a graze or a resting knuckle, not a push.
        /// Measured: firm edge contacts averaged 0.83; grazes went as low as 0.14.
        static let minContactSize: Float = 0.30
        /// How long a finger must sit in the edge band before panning starts.
        /// Without this, any fast flick that ends near the rim causes a lurch.
        static let dwellSeconds: Double = 0.060
        /// Shapes the ramp: gentle just inside the band, full speed at the rim.
        static let responseCurve: Double = 1.6
        /// A stalled callback must not teleport the pointer.
        static let maxDeltaTime: Double = 0.032
        /// Nor may a duplicated frame timestamp: dividing a finger's movement by
        /// a near-zero interval would report a wild velocity.
        static let minDeltaTime: Double = 0.002
        /// Fallback when frame timestamps look unusable (125 Hz nominal).
        static let nominalDeltaTime: Double = 0.008

        /// Time constant of the per-finger velocity smoother. Long enough to
        /// ride out sensor jitter, short enough that the remembered heading
        /// describes only the last few centimetres of travel.
        static let headingTau: Double = 0.045
        /// A finger creeping slower than this — in pad widths per second, so
        /// roughly 3 cm/s — was not really going anywhere, and the direction it
        /// reports is noise. Below it the plain edge normal is used instead.
        static let minHeadingSpeed: Double = 0.20
        /// How far the remembered heading may pull the pan away from the edge
        /// normal. Past this the finger was travelling nearly parallel to the
        /// rim, which says little about where it wanted to go.
        static let maxHeadingAngle: Double = 60 * .pi / 180
        static let maxHeadingCos: Double = cos(maxHeadingAngle)
        static let maxHeadingSin: Double = sin(maxHeadingAngle)

        /// A finger that has never been anywhere but the edge band never asked
        /// to pan: a click or a double-click that happens to land near the rim
        /// is exactly that, and today it drifts. So a contact only earns the
        /// right to drive by being seen outside the band, or by being pushed
        /// this much further out than the innermost point it has held — in pad
        /// widths, so a little over 4 mm. Large enough to clear the centroid
        /// creep of a finger flattening as it lands, small enough to be an
        /// unremarkable nudge when a drag really did start at the rim.
        static let armPush: Float = 0.03
    }

    /// One finger's smoothed motion, in normalized pad units per second, plus
    /// whether it has done anything to deserve driving a pan.
    private struct ContactMotion {
        let identifier: Int32
        var x: Float
        var y: Float
        var vx: Double
        var vy: Double
        var lastSeen: UInt64
        /// Has this contact either been outside the edge band, or pushed
        /// outward from where it settled? Until then it cannot pan.
        var armed: Bool
        /// The innermost the contact has been on each axis, as distance from
        /// the middle of the pad. The baseline an outward push is measured
        /// against, so a finger that backs off and pushes again re-arms.
        var anchorInsetX: Float
        var anchorInsetY: Float
    }

    private let source: FrameSource
    private let writer: DragOutput
    private let buttonIsDown: () -> Bool
    private let settings: Settings
    private var token: TrackpadSource.Token?

    /// Cached from settings so the hot path never touches UserDefaults.
    private var maxSpeed: Double = Settings.Speed.normal.maxPointsPerSecond
    private var margin: Float = Settings.EdgeSensitivity.normal.margin
    /// Shape of the pad being touched, read once per touch sequence.
    private var aspect: Double = MultitouchBridge.defaultSurfaceAspect {
        didSet { armPushY = EdgeDragEngine.pushThresholdY(aspect: aspect) }
    }
    /// `K.armPush` again, in normalized *height* units: the pad is wider than
    /// it is tall, so the same physical push covers more of the y axis.
    private var armPushY: Float =
        EdgeDragEngine.pushThresholdY(aspect: MultitouchBridge.defaultSurfaceAspect)

    /// Held for each frame and by the controls below, which run on the main
    /// thread. Uncontended unless a setting changes mid-frame.
    private let frameLock = UnfairLock()
    /// Whether frames should be acted on — one already in flight still
    /// arrives after the unsubscribe.
    private var isLive = false

    // Hot-path state. Touched on the multitouch thread, under `frameLock`.
    private var dwellSince: Double = 0
    private var lastFrameTime: Double = 0
    private var carryX: Double = 0
    private var carryY: Double = 0
    private var contacts: [ContactMotion] = []
    private var frameCounter: UInt64 = 0
    /// Direction of travel captured when the driving finger entered the band,
    /// in screen orientation. Nil when it arrived too slowly to have one.
    private var heading: (x: Double, y: Double)?

    var isRunning: Bool { token != nil }

    init(settings: Settings, source: FrameSource, writer: DragOutput,
         buttonIsDown: @escaping () -> Bool = leftButtonIsDown) {
        self.buttonIsDown = buttonIsDown
        self.settings = settings
        self.source = source
        self.writer = writer
        refreshSettings()
    }

    // MARK: Control

    /// Begin receiving trackpad frames. The source opens the hardware on the
    /// first subscriber, so this is also what turns the trackpad on.
    func start() {
        guard token == nil else { return }
        frameLock.locked {
            resetPan()
            contacts.removeAll()
            isLive = true
        }
        token = source.subscribe { [weak self] touches, timestamp in
            self?.handle(touches, at: timestamp)
        }
    }

    /// Stop completely. If nothing else is listening the source closes the
    /// devices too, so a disabled app genuinely does nothing at all.
    func stop() {
        frameLock.locked {
            isLive = false
            resetPan()
        }
        if let token { source.unsubscribe(token) }
        token = nil
    }

    /// Called after the source re-enumerates: a new device numbers its
    /// contacts afresh, so nothing remembered about the old ones applies.
    func reset() {
        frameLock.locked {
            resetPan()
            contacts.removeAll()
        }
    }

    func refreshSettings() {
        let speed = settings.speed.maxPointsPerSecond
        let margin = settings.edgeSensitivity.margin
        frameLock.locked {
            maxSpeed = speed
            self.margin = margin
        }
    }

    // MARK: Frame handling

    private func handle(_ touches: [Touch], at timestamp: Double) {
        frameLock.locked {
            guard isLive else { return }
            handleLocked(touches, at: timestamp)
        }
    }

    private func handleLocked(_ touches: [Touch], at timestamp: Double) {
        var dt = timestamp - lastFrameTime
        lastFrameTime = timestamp
        if dt < K.minDeltaTime || dt > K.maxDeltaTime { dt = K.nominalDeltaTime }

        // A new touch sequence may be on a different pad from the last one.
        if contacts.isEmpty, !touches.isEmpty {
            let current = source.surfaceAspect
            if current != aspect { aspect = current }
        }

        // Unconditional, and deliberately ahead of every gate: the motion worth
        // remembering happens well before a finger is anywhere near an edge.
        trackContacts(touches, dt: dt)

        // Gate 1: is a drag actually in progress? Verified to be true for
        // ordinary click-drags *and* three-finger drags, and it costs nothing —
        // no event tap, no Input Monitoring permission.
        guard buttonIsDown() else {
            resetPan()
            return
        }

        // Gate 2: is a real finger inside the edge band? Use whichever contact
        // is pushing hardest, so a resting thumb elsewhere cannot win.
        var edgeX: Float = 0
        var edgeY: Float = 0
        var strongest: Float = 0
        var driver: Int32 = -1
        for touch in touches where touch.isTouching && touch.size >= K.minContactSize {
            // A finger that has only ever sat in the band is a tap or a click
            // that happened to land near the rim, not a drag asking to carry on.
            guard isArmed(touch.identifier) else { continue }
            let px = penetration(touch.x)
            let py = penetration(touch.y)
            let magnitude = max(abs(px), abs(py))
            if magnitude > strongest {
                strongest = magnitude
                edgeX = px
                edgeY = py
                driver = touch.identifier
            }
        }
        guard strongest > 0 else {
            resetPan()
            return
        }

        // Gate 3: dwell. This first in-band frame is also the last moment the
        // approach is still legible — a finger pressed against the rim has
        // stopped moving, and by the end of the dwell its smoothed velocity has
        // decayed away. So the heading is taken here and then held for the rest
        // of the pan, rather than chasing the finger's twitches at the edge.
        if dwellSince == 0 {
            dwellSince = timestamp
            heading = travelDirection(of: driver)
            return
        }
        guard timestamp - dwellSince >= K.dwellSeconds else { return }

        // Trackpad Y is measured from the bottom; screen Y grows downward.
        let baseX = speed(for: edgeX)
        let baseY = -speed(for: edgeY)
        let rate = (baseX * baseX + baseY * baseY).squareRoot()

        // The edge normal sets how fast; the remembered heading, where it is
        // trustworthy, sets which way. Speed is taken from the magnitude before
        // aiming, so turning the pan diagonal does not also make it faster.
        var dirX = baseX / rate
        var dirY = baseY / rate
        if let heading {
            (dirX, dirY) = aim(dirX, dirY, toward: heading)
        }

        // Carry the sub-pixel remainder between frames, otherwise slow ramps
        // round to zero every frame and the pointer never starts moving.
        let moveX = dirX * rate * dt + carryX
        let moveY = dirY * rate * dt + carryY
        let stepX = moveX.rounded(.towardZero)
        let stepY = moveY.rounded(.towardZero)
        carryX = moveX - stepX
        carryY = moveY - stepY

        if stepX != 0 || stepY != 0 {
            // Contributed, not posted. The frame's single drag event is sent
            // once every engine has had its say — see `PointerWriter`.
            writer.panBy(dx: stepX, dy: stepY)
        }
    }

    private func resetPan() {
        dwellSince = 0
        carryX = 0
        carryY = 0
        heading = nil
    }

    // MARK: Heading

    /// Keep a smoothed velocity for every finger on the pad, near an edge or
    /// not. Cheap — a handful of contacts at most, no allocation once the array
    /// has grown once — and it is the only record of the gesture that led up to
    /// the edge, which is exactly the part that says whether the drag was
    /// diagonal.
    private func trackContacts(_ touches: [Touch], dt: Double) {
        frameCounter &+= 1
        let alpha = dt / (K.headingTau + dt)

        for touch in touches where touch.isTouching {
            guard let i = contacts.firstIndex(where: { $0.identifier == touch.identifier }) else {
                // Born outside the band: it can only reach an edge by travelling
                // there, so it is trusted from the start. Born inside it, and it
                // has to earn the pan by pushing outward.
                let outside = penetration(touch.x) == 0 && penetration(touch.y) == 0
                contacts.append(ContactMotion(identifier: touch.identifier,
                                              x: touch.x, y: touch.y,
                                              vx: 0, vy: 0,
                                              lastSeen: frameCounter,
                                              armed: outside,
                                              anchorInsetX: abs(touch.x - 0.5),
                                              anchorInsetY: abs(touch.y - 0.5)))
                continue
            }
            let instantX = Double(touch.x - contacts[i].x) / dt
            let instantY = Double(touch.y - contacts[i].y) / dt
            contacts[i].vx += (instantX - contacts[i].vx) * alpha
            contacts[i].vy += (instantY - contacts[i].vy) * alpha
            contacts[i].x = touch.x
            contacts[i].y = touch.y
            contacts[i].lastSeen = frameCounter
            if !contacts[i].armed { updateArming(&contacts[i]) }
        }
        // Fingers that have lifted. Removed in place, so the storage is reused.
        contacts.removeAll { $0.lastSeen != frameCounter }
    }

    /// Promote a contact that started life in the edge band, once it has shown
    /// intent: either it left the band altogether — in which case any later
    /// arrival at an edge is real travel — or it has been pushed `armPush`
    /// further out than the innermost point it has held. The anchor follows the
    /// finger inward, so backing off and pressing again always re-arms; that is
    /// the way out for a drag that genuinely began hard against the rim, where
    /// there is no room left to push.
    private func updateArming(_ contact: inout ContactMotion) {
        if penetration(contact.x) == 0 && penetration(contact.y) == 0 {
            contact.armed = true
            return
        }
        let insetX = abs(contact.x - 0.5)
        let insetY = abs(contact.y - 0.5)
        if insetX - contact.anchorInsetX >= K.armPush
            || insetY - contact.anchorInsetY >= armPushY {
            contact.armed = true
            return
        }
        contact.anchorInsetX = min(contact.anchorInsetX, insetX)
        contact.anchorInsetY = min(contact.anchorInsetY, insetY)
    }

    private func isArmed(_ identifier: Int32) -> Bool {
        contacts.first(where: { $0.identifier == identifier })?.armed ?? false
    }

    private static func pushThresholdY(aspect: Double) -> Float {
        Float(Double(K.armPush) * aspect)
    }

    /// Which way the given finger was travelling, as a unit vector in screen
    /// orientation — or nil if it was barely moving, in which case its
    /// direction means nothing.
    private func travelDirection(of identifier: Int32) -> (x: Double, y: Double)? {
        guard let contact = contacts.first(where: { $0.identifier == identifier }) else { return nil }

        // Pad coordinates are normalized per axis on a surface far wider than it
        // is tall, so a physically 45° drag reads much steeper than 45° until
        // the aspect ratio is divided back out. Y also runs upward here.
        let x = contact.vx
        let y = -contact.vy / aspect
        let speed = (x * x + y * y).squareRoot()
        guard speed >= K.minHeadingSpeed else { return nil }
        return (x / speed, y / speed)
    }

    /// Rotate the unit vector `base` towards the unit vector `heading`, by at
    /// most `K.maxHeadingAngle`. Within that cone the heading is followed
    /// exactly; outside it the pan is aimed at the edge of the cone.
    private func aim(_ baseX: Double, _ baseY: Double,
                     toward heading: (x: Double, y: Double)) -> (Double, Double) {
        let dot = baseX * heading.x + baseY * heading.y
        if dot >= K.maxHeadingCos { return (heading.x, heading.y) }

        // Sign of the cross product picks the short way round.
        let cross = baseX * heading.y - baseY * heading.x
        let sine = cross < 0 ? -K.maxHeadingSin : K.maxHeadingSin
        return (baseX * K.maxHeadingCos - baseY * sine,
                baseX * sine + baseY * K.maxHeadingCos)
    }

    // MARK: Edge geometry

    /// Signed penetration into the edge band: 0 outside it, ±1 hard against the
    /// rim. Negative means the low edge (left / bottom).
    private func penetration(_ value: Float) -> Float {
        if value > 1 - margin { return min((value - (1 - margin)) / margin, 1) }
        if value < margin { return max((value - margin) / margin, -1) }
        return 0
    }

    private func speed(for penetration: Float) -> Double {
        guard penetration != 0 else { return 0 }
        let magnitude = pow(Double(abs(penetration)), K.responseCurve)
        return (penetration < 0 ? -1 : 1) * maxSpeed * magnitude
    }
}
