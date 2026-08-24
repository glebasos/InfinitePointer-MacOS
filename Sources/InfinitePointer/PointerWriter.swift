import Foundation
import CoreGraphics

/// Synthesises the pointer events the two engines need: the drag steps that
/// keep an edge pan moving, and the early release that ends a drag on lift.
///
///
/// Uses `CGEvent` posting rather than `CGWarpMouseCursorPosition`: warping moves
/// the cursor without telling the front app that a drag is in progress, so the
/// dragged window/selection would stay behind. Posting a `leftMouseDragged`
/// does both.
///
/// All geometry here is in CoreGraphics global display space (top-left origin),
/// which is what `CGDisplayBounds` and `CGEvent.location` already use — so no
/// AppKit coordinate flipping is needed.
final class PointerWriter {

    /// Stamped into every event this app posts. Nothing in the app reads it
    /// back — it is there so an event trace can tell this app's drags apart
    /// from the system's own (see `spike/dragtrace.swift`).
    private static let signature: Int64 = 0x494E_5030_5452_0001

    private let source: CGEventSource?

    /// Where the drag in progress was last reported to be. Shared by both
    /// engines on purpose: whichever of them posts, the other can tell that the
    /// position has already been delivered and skip a duplicate.
    private var lastDragPoint: CGPoint = .zero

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
    private func constrain(_ candidate: CGPoint, from origin: CGPoint) -> CGPoint {
        let screens = displays
        guard !screens.isEmpty else { return candidate }
        if screens.contains(where: { $0.contains(candidate) }) { return candidate }

        let current = screens.first(where: { $0.contains(origin) }) ?? screens[0]
        var result = candidate

        let xOnly = CGPoint(x: candidate.x, y: origin.y)
        if !screens.contains(where: { $0.contains(xOnly) }) {
            // maxX/maxY are exclusive bounds; 1pt inset keeps the pointer onscreen.
            result.x = min(max(candidate.x, current.minX), current.maxX - 1)
        }
        let yOnly = CGPoint(x: origin.x, y: candidate.y)
        if !screens.contains(where: { $0.contains(yOnly) }) {
            result.y = min(max(candidate.y, current.minY), current.maxY - 1)
        }
        return result
    }

    /// Offset the pointer by `dx`/`dy` points, keeping the current drag alive.
    /// Returns true if the pointer actually moved.
    @discardableResult
    func moveDrag(dx: Double, dy: Double) -> Bool {
        guard dx != 0 || dy != 0 else { return false }

        let origin = location
        let candidate = CGPoint(x: origin.x + dx, y: origin.y + dy)
        let target = constrain(candidate, from: origin)

        let realDx = target.x - origin.x
        let realDy = target.y - origin.y
        // Pinned against a screen edge with nowhere to go: stop posting rather
        // than spamming identical positions.
        guard realDx != 0 || realDy != 0 else { return false }

        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseDragged,
                                  mouseCursorPosition: target,
                                  mouseButton: .left) else { return false }

        // Apps that track relative motion (canvases, 3D viewports) read these
        // rather than the absolute position.
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(realDx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(realDy.rounded()))
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        lastDragPoint = target
        return true
    }

    /// Report the pointer's current position as part of the drag in progress.
    ///
    /// Necessary because a synthetic `leftMouseDown` does not make the window
    /// server treat trackpad motion as dragging — the press and the release
    /// arrive and nothing in between, so a window being moved only redraws once
    /// you let go. Echoing back the motion the system has already applied to the
    /// cursor fixes that while keeping Apple's pointer acceleration, since the
    /// cursor itself is still being moved by the system and never by this.
    ///
    /// Returns false when the pointer has not moved since the last report.
    @discardableResult
    func dragToCurrentLocation() -> Bool {
        let point = location
        let dx = point.x - lastDragPoint.x
        let dy = point.y - lastDragPoint.y
        guard dx != 0 || dy != 0 else { return false }

        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseDragged,
                                  mouseCursorPosition: point,
                                  mouseButton: .left) else { return false }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        lastDragPoint = point
        return true
    }

    /// Begin a drag at the current pointer position. The motion that follows
    /// has to be reported with `dragToCurrentLocation()`.
    @discardableResult
    func pressDrag() -> Bool {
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
        return true
    }

    /// End the drag in progress, right where the pointer already is.
    ///
    /// Position matters more than it looks: a release posted anywhere else
    /// would land as a drag to that point first, which for a text selection
    /// means the highlight jumps or collapses at the moment you let go.
    @discardableResult
    func releaseDrag() -> Bool {
        guard let event = CGEvent(mouseEventSource: source,
                                  mouseType: .leftMouseUp,
                                  mouseCursorPosition: location,
                                  mouseButton: .left) else { return false }

        // A release that claims to be part of a multi-click sequence can be
        // read as the end of a double-click; this is a plain single release.
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventSourceUserData, value: PointerWriter.signature)
        event.post(tap: .cghidEventTap)
        return true
    }
}
