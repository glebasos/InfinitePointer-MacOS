import Foundation
import CoreGraphics

/// The one place drag events are posted.
///
/// Both engines have something to say about where the drag is — the tap-drag
/// engine that a drag is live at all, the edge engine pushing the pointer
/// further than the finger can reach — and they say it about the same frame.
/// Letting each post its own event does not merely duplicate work, it fights:
/// a `CGEvent` carries a cursor position, and the cursor read back after a post
/// has not caught up with it yet, so the second writer computes a delta that
/// undoes the first and drags the pointer back where it started.
///
/// So neither of them posts. The edge engine contributes an offset, the
/// tap-drag engine contributes nothing but the knowledge that a drag is live,
/// and at most one event goes out per frame carrying whatever that came to.
///
/// Uses `CGEvent` posting rather than `CGWarpMouseCursorPosition`: warping moves
/// the cursor without telling the front app that a drag is in progress, so the
/// dragged window/selection would stay behind. Posting a `leftMouseDragged`
/// does both.
///
/// For a drag this app is driving, the finger's own motion is not posted at all
/// — `MotionTap` retypes the system's report of it instead, which keeps the
/// stream down to the one event per frame an app expects. Only the pan, which
/// no system event describes, is still posted here.
///
/// Called from the multitouch thread every frame, and from the main thread
/// when a feature is switched off mid-drag, so its state sits behind a lock.
/// Callers may hold their own lock while calling in; this never calls out to
/// anything that takes theirs.
///
/// All geometry here is in CoreGraphics global display space (top-left origin),
/// which is what `CGDisplayBounds` and `CGEvent.location` already use — so no
/// AppKit coordinate flipping is needed.
final class PointerWriter: DragOutput {

    /// Stamped into every event this app posts. Nothing in the app reads it
    /// back — it is there so an event trace can tell this app's drags apart
    /// from the system's own (see `spike/dragtrace.swift`).
    private static let signature: Int64 = 0x494E_5030_5452_0001

    private let source: CGEventSource?
    private let motionTap = MotionTap(signature: PointerWriter.signature)
    private let lock = UnfairLock()

    /// How long after a posted pan the cursor read back may still be behind
    /// it. A release inside this window goes where the pan was sent instead.
    private static let panSettleNanos: UInt64 = 50_000_000
    private var lastPanAt: UInt64 = 0

    /// Where the drag in progress was last reported to be.
    private var lastDragPoint: CGPoint = .zero
    /// Pan asked for by the edge engine since the last frame was flushed.
    private var panX: Double = 0
    private var panY: Double = 0
    /// Whether this app is the one holding the button down. When it is, motion
    /// has to be reported every frame; when the user is holding a real button,
    /// the system already reports it and only the pan needs posting.
    private var isDriving = false
    /// Whether `MotionTap` is turning the system's own motion into drag events
    /// for this drag. When it is, there is nothing for this to echo. False if
    /// the tap could not be created, and then the echo is what keeps the drag
    /// tracking at all.
    private var isRetyping = false

    init() {
        source = CGEventSource(stateID: .hidSystemState)
        // Without this, every posted event suppresses real trackpad input for
        // ~0.25s, which would make the pointer stutter against the user's own
        // finger movement.
        source?.localEventsSuppressionInterval = 0
    }

    /// Current pointer location in global CG coordinates.
    var location: CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Bounds of every active display, top-left origin, already in the same
    /// space as `location`.
    private var displays: [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    /// Constrain a candidate point to somewhere the pointer can actually exist.
    ///
    /// A point is valid if it lies on *any* display — that is what allows the
    /// pan to cross onto a second monitor. When it doesn't, each axis is
    /// clamped independently, so sliding along a screen edge still works
    /// (e.g. pushing into a corner keeps the vertical component alive even
    /// after the horizontal one is pinned).
    static func constrain(_ candidate: CGPoint, from origin: CGPoint, to screens: [CGRect]) -> CGPoint {
        func isVisible(_ point: CGPoint) -> Bool { screens.contains { $0.contains(point) } }
        guard !screens.isEmpty, !isVisible(candidate) else { return candidate }

        let current = screens.first(where: { $0.contains(origin) }) ?? screens[0]
        let xOnly = CGPoint(x: candidate.x, y: origin.y)
        let yOnly = CGPoint(x: origin.x, y: candidate.y)
        var result = candidate
        // maxX/maxY are exclusive bounds; 1pt inset keeps the pointer onscreen.
        if !isVisible(xOnly) {
            result.x = min(max(candidate.x, current.minX), current.maxX - 1)
        }
        if !isVisible(yOnly) {
            result.y = min(max(candidate.y, current.minY), current.maxY - 1)
        }
        if isVisible(result) { return result }

        // Displays of different sizes leave notches: either axis alone stays on
        // a screen and the two together do not. Keep the one that moved further.
        let movedX = abs(candidate.x - origin.x), movedY = abs(candidate.y - origin.y)
        let choices = movedX >= movedY ? [xOnly, yOnly] : [yOnly, xOnly]
        return choices.first(where: isVisible) ?? origin
    }

    /// Ask for the pointer to be pushed `dx`/`dy` points further this frame.
    ///
    /// Accumulated rather than posted, so that it can be combined with whatever
    /// the finger itself did before a single event goes out.
    func panBy(dx: Double, dy: Double) {
        lock.locked {
            panX += dx
            panY += dy
        }
    }

    /// Post this frame's drag event, if there is anything to say. Called once
    /// per frame after every engine has contributed.
    ///
    /// Usually there is nothing. A pan always needs posting — it moves the
    /// cursor somewhere the finger never went, so no system event describes it.
    /// The finger's own motion needs posting only when `MotionTap` is not
    /// available to retype the system's report of it: a synthetic
    /// `leftMouseDown` leaves the button logically down but does *not* make the
    /// window server call trackpad motion dragging, and with neither the tap
    /// nor an echo a window being moved sits still and only redraws on release.
    func flushDrag() {
        lock.locked { flushDragLocked() }
    }

    private func flushDragLocked() {
        let dx = panX
        let dy = panY
        panX = 0
        panY = 0

        let hasPan = dx != 0 || dy != 0
        let echoesFinger = isDriving && !isRetyping
        guard echoesFinger || hasPan else { return }

        let origin = location
        var target = CGPoint(x: origin.x + dx, y: origin.y + dy)
        if hasPan { target = PointerWriter.constrain(target, from: origin, to: displays) }

        // When echoing, the delta is measured from what was last reported, so
        // it describes the whole movement including the part the finger did.
        // Otherwise the finger is already being reported — by the system for
        // someone else's drag, by the tap for one of ours — and only the pan
        // is left to describe.
        let base = echoesFinger ? lastDragPoint : origin
        let moveX = target.x - base.x
        let moveY = target.y - base.y
        // Nothing moved, or pinned against a screen edge with nowhere to go:
        // stay quiet rather than spamming identical positions.
        guard moveX != 0 || moveY != 0 else { return }

        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseDragged,
                                  mouseCursorPosition: target,
                                  mouseButton: .left) else { return }

        // Apps that track relative motion (canvases, 3D viewports) read these
        // rather than the absolute position.
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(moveX.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(moveY.rounded()))
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        lastDragPoint = target
        if hasPan { lastPanAt = DispatchTime.now().uptimeNanoseconds }
    }

    /// Begin a drag at the current pointer position. The motion that follows is
    /// reported by `flushDrag()`, once per frame.
    @discardableResult
    func pressDrag() -> Bool {
        lock.locked { pressDragLocked() }
    }

    private func pressDragLocked() -> Bool {
        let point = location
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseDown,
                                  mouseCursorPosition: point,
                                  mouseButton: .left) else { return false }

        // A plain single press. Left at 2 this would read as a double-click and
        // a text drag would select by word.
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        lastDragPoint = point
        isDriving = true
        // Ask the tap to take over reporting the finger. If it cannot, the
        // echo in `flushDrag()` covers for it.
        isRetyping = motionTap.beginRetyping()
        return true
    }

    /// End the drag in progress, right where the pointer already is.
    ///
    /// Position matters more than it looks: a release posted anywhere else
    /// would land as a drag to that point first, which for a text selection
    /// means the highlight jumps or collapses at the moment you let go.
    @discardableResult
    func releaseDrag() -> Bool {
        lock.locked { releaseDragLocked() }
    }

    /// Stop driving a drag whose button somebody else has already released —
    /// a physical click in the middle of it. Posting a release of our own
    /// would be a second one, landing on whatever is under the pointer.
    func abandonDrag() {
        lock.locked { stopDriving() }
    }

    private func stopDriving() {
        isDriving = false
        panX = 0
        panY = 0
        // Before any release goes out, so that no motion still in flight can
        // land as a drag on the far side of it.
        if isRetyping {
            motionTap.endRetyping()
            isRetyping = false
        }
    }

    private func releaseDragLocked() -> Bool {
        stopDriving()
        // Right after a pan the cursor read back has not caught up with it,
        // and a release there would drag the selection back first.
        let sincePan = DispatchTime.now().uptimeNanoseconds &- lastPanAt
        let point = sincePan < PointerWriter.panSettleNanos ? lastDragPoint : location
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseUp,
                                  mouseCursorPosition: point,
                                  mouseButton: .left) else { return false }

        // A release that claims to be part of a multi-click sequence can be
        // read as the end of a double-click; this is a plain single release.
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        return true
    }
}
