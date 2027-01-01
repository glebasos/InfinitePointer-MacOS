import Foundation
@testable import InfinitePointer

/// A trackpad that exists only as the frames a test plays into it.
final class FakePad: FrameSource {
    var surfaceAspect = 1.6
    private(set) var time = 100.0
    private var observers: [Int: TrackpadSource.Observer] = [:]
    private var nextID = 0

    /// The real frame interval.
    static let frame = 0.008

    func subscribe(_ observer: @escaping TrackpadSource.Observer) -> TrackpadSource.Token {
        nextID += 1
        observers[nextID] = observer
        return TrackpadSource.Token(id: nextID)
    }

    func unsubscribe(_ token: TrackpadSource.Token) { observers[token.id] = nil }

    func send(_ touches: [Touch]) {
        time += FakePad.frame
        for body in observers.values { body(touches, time) }
    }

    /// The pad is untouched, so no frames at all arrive.
    func wait(ms: Double) { time += ms / 1000 }

    /// One finger for `ms`, moving in a straight line, without lifting.
    func finger(ms: Double, from start: (Float, Float) = (0.5, 0.5), to end: (Float, Float)? = nil,
                id: Int32 = 1) {
        let end = end ?? start
        let frames = max(Int((ms / 1000 / FakePad.frame).rounded()), 1)
        for i in 0..<frames {
            let t = frames == 1 ? 0 : Float(i) / Float(frames - 1)
            send([touch(start.0 + (end.0 - start.0) * t, start.1 + (end.1 - start.1) * t, id: id)])
        }
    }

    func lift() { send([]) }

    func tap(ms: Double = 60) { finger(ms: ms); lift() }
}

func touch(_ x: Float, _ y: Float, id: Int32 = 1, size: Float = 0.8) -> Touch {
    Touch(identifier: id, state: 4, x: x, y: y, vx: 0, vy: 0, size: size)
}

/// Records what the engines decided. Also plays the part of the mouse button,
/// which the engines read back: a press of ours puts it down, as the real one does.
final class FakePointer: DragOutput {
    var isDown = false
    var presses = 0, releases = 0, abandons = 0
    var panX = 0.0, panY = 0.0

    func panBy(dx: Double, dy: Double) { panX += dx; panY += dy }
    func pressDrag() -> Bool { presses += 1; isDown = true; return true }
    func releaseDrag() -> Bool { releases += 1; isDown = false; return true }
    func abandonDrag() { abandons += 1 }
}

/// Registered defaults only: nothing here reads or writes the real app's.
func testSettings() -> Settings {
    let name = "InfinitePointerTests." + UUID().uuidString
    return Settings(defaults: UserDefaults(suiteName: name)!)
}
