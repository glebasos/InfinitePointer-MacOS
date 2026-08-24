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
    }

    /// One finger's smoothed motion, in normalized pad units per second.
    private struct ContactMotion {
        let identifier: Int32
        var x: Float
        var y: Float
        var vx: Double
        var vy: Double
        var lastSeen: UInt64
    }

    private let source: TrackpadSource
    private let writer: PointerWriter
    private let settings: Settings
    private var token: TrackpadSource.Token?

    /// Cached from settings so the hot path never touches UserDefaults.
    private var maxSpeed: Double = Settings.Speed.normal.maxPointsPerSecond
    private var margin: Float = Settings.EdgeSensitivity.normal.margin
    /// Cached from the device for the same reason.
    private var aspect: Double = MultitouchBridge.defaultSurfaceAspect

    // Hot-path state. Only ever touched on the multitouch thread.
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

    init(settings: Settings, source: TrackpadSource, writer: PointerWriter) {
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
        token = source.subscribe { [weak self] touches, timestamp in
            self?.handle(touches, at: timestamp)
        }
        aspect = source.surfaceAspect
    }

    /// Stop completely. If nothing else is listening the source closes the
    /// devices too, so a disabled app genuinely does nothing at all.
    func stop() {
        if let token { source.unsubscribe(token) }
        token = nil
        resetPan()
    }

    /// Called after the source re-enumerates: a different trackpad may now be
    /// driving, with a different shape.
    func refreshDevice() {
        guard token != nil else { return }
        aspect = source.surfaceAspect
        resetPan()
    }

    func refreshSettings() {
        maxSpeed = settings.speed.maxPointsPerSecond
        margin = settings.edgeSensitivity.margin
    }

    // MARK: Frame handling

    private func handle(_ touches: [Touch], at timestamp: Double) {
        var dt = timestamp - lastFrameTime
        lastFrameTime = timestamp
        if dt < K.minDeltaTime || dt > K.maxDeltaTime { dt = K.nominalDeltaTime }

        // Unconditional, and deliberately ahead of every gate: the motion worth
        // remembering happens well before a finger is anywhere near an edge.
        trackContacts(touches, dt: dt)

        // Gate 1: is a drag actually in progress? Verified to be true for
        // ordinary click-drags *and* three-finger drags, and it costs nothing —
        // no event tap, no Input Monitoring permission.
        guard CGEventSource.buttonState(.combinedSessionState, button: .left) else {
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
                contacts.append(ContactMotion(identifier: touch.identifier,
                                              x: touch.x, y: touch.y,
                                              vx: 0, vy: 0,
                                              lastSeen: frameCounter))
                continue
            }
            let instantX = Double(touch.x - contacts[i].x) / dt
            let instantY = Double(touch.y - contacts[i].y) / dt
            contacts[i].vx += (instantX - contacts[i].vx) * alpha
            contacts[i].vy += (instantY - contacts[i].vy) * alpha
            contacts[i].x = touch.x
            contacts[i].y = touch.y
            contacts[i].lastSeen = frameCounter
        }
        // Fingers that have lifted. Removed in place, so the storage is reused.
        contacts.removeAll { $0.lastSeen != frameCounter }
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
