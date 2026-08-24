import Foundation
import CoreGraphics

/// The actual behaviour: while a drag is in progress and a finger is parked at
/// the physical edge of the trackpad, keep the pointer travelling that way.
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
        /// Fallback when frame timestamps look unusable (125 Hz nominal).
        static let nominalDeltaTime: Double = 0.008
    }

    private let bridge: MultitouchBridge
    private let writer = PointerWriter()
    private let settings: Settings

    /// Cached from settings so the hot path never touches UserDefaults.
    private var maxSpeed: Double = Settings.Speed.normal.maxPointsPerSecond
    private var margin: Float = Settings.EdgeSensitivity.normal.margin

    // Hot-path state. Only ever touched on the multitouch thread.
    private var dwellSince: Double = 0
    private var lastFrameTime: Double = 0
    private var carryX: Double = 0
    private var carryY: Double = 0

    var isAvailable: Bool { true }

    init?(settings: Settings) {
        guard let bridge = MultitouchBridge() else { return nil }
        self.bridge = bridge
        self.settings = settings
        refreshSettings()
    }

    // MARK: Control

    /// Begin receiving trackpad frames.
    func start() {
        MultitouchBridge.frameHandler = { [weak self] touches, timestamp in
            self?.handle(touches, at: timestamp)
        }
        bridge.start()
    }

    /// Stop completely — the callback is unregistered and the devices are
    /// released, so a disabled app genuinely does nothing at all.
    func stop() {
        bridge.stop()
        MultitouchBridge.frameHandler = nil
        resetPan()
    }

    /// Multitouch callbacks die silently across sleep and device changes.
    func restartDevices() {
        guard bridge.isRunning else { return }
        bridge.restart()
    }

    func refreshSettings() {
        maxSpeed = settings.speed.maxPointsPerSecond
        margin = settings.edgeSensitivity.margin
    }

    // MARK: Frame handling

    private func handle(_ touches: [Touch], at timestamp: Double) {
        // Gate 1: is a drag actually in progress? Verified to be true for
        // ordinary click-drags *and* three-finger drags, and it costs nothing —
        // no event tap, no Input Monitoring permission.
        guard CGEventSource.buttonState(.combinedSessionState, button: .left) else {
            resetPan()
            lastFrameTime = timestamp
            return
        }

        // Gate 2: is a real finger inside the edge band? Use whichever contact
        // is pushing hardest, so a resting thumb elsewhere cannot win.
        var edgeX: Float = 0
        var edgeY: Float = 0
        var strongest: Float = 0
        for touch in touches where touch.isTouching && touch.size >= K.minContactSize {
            let px = penetration(touch.x)
            let py = penetration(touch.y)
            let magnitude = max(abs(px), abs(py))
            if magnitude > strongest {
                strongest = magnitude
                edgeX = px
                edgeY = py
            }
        }
        guard strongest > 0 else {
            resetPan()
            lastFrameTime = timestamp
            return
        }

        // Gate 3: dwell.
        if dwellSince == 0 {
            dwellSince = timestamp
            lastFrameTime = timestamp
            return
        }
        guard timestamp - dwellSince >= K.dwellSeconds else {
            lastFrameTime = timestamp
            return
        }

        var dt = timestamp - lastFrameTime
        lastFrameTime = timestamp
        if dt <= 0 || dt > K.maxDeltaTime { dt = K.nominalDeltaTime }

        // Trackpad Y is measured from the bottom; screen Y grows downward.
        let vx = speed(for: edgeX)
        let vy = -speed(for: edgeY)

        // Carry the sub-pixel remainder between frames, otherwise slow ramps
        // round to zero every frame and the pointer never starts moving.
        let moveX = vx * dt + carryX
        let moveY = vy * dt + carryY
        let stepX = moveX.rounded(.towardZero)
        let stepY = moveY.rounded(.towardZero)
        carryX = moveX - stepX
        carryY = moveY - stepY

        if stepX != 0 || stepY != 0 {
            writer.moveDrag(dx: stepX, dy: stepY)
        }
    }

    private func resetPan() {
        dwellSince = 0
        carryX = 0
        carryY = 0
    }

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
