import CoreGraphics
import Testing
@testable import InfinitePointer

@Suite struct ConstrainTests {
    /// A laptop with a shorter display to its right, tops aligned.
    let screens = [CGRect(x: 0, y: 0, width: 1500, height: 1000),
                   CGRect(x: 1500, y: 0, width: 1000, height: 600)]

    private func constrain(_ x: Double, _ y: Double, from: (Double, Double)) -> CGPoint {
        PointerWriter.constrain(CGPoint(x: x, y: y), from: CGPoint(x: from.0, y: from.1), to: screens)
    }

    @Test func crossesOntoTheNextDisplay() {
        #expect(constrain(1510, 300, from: (1495, 300)) == CGPoint(x: 1510, y: 300))
    }

    @Test func slidesAlongAnEdge() {
        #expect(constrain(-10, 310, from: (2, 300)) == CGPoint(x: 0, y: 310))
        #expect(constrain(1510, 810, from: (1495, 800)) == CGPoint(x: 1499, y: 810))
    }

    @Test func pinsInACorner() {
        #expect(constrain(-10, 1010, from: (2, 995)) == CGPoint(x: 0, y: 999))
    }

    @Test func neverEndsUpInTheNotchBetweenDisplays() {
        // Right alone is on the second display, down alone is on the first,
        // and both together are on neither.
        let point = constrain(1510, 620, from: (1495, 595))
        #expect(screens.contains { $0.contains(point) })
        #expect(point == CGPoint(x: 1495, y: 620))
    }
}

@Suite struct DeviceArbiterTests {
    private let ms: UInt64 = 1_000_000

    @Test func onlyTheDeviceBeingTouchedIsHeard() {
        var arbiter = DeviceArbiter()
        #expect(arbiter.claim(1, isClear: false, now: 0) == .deliver)
        #expect(arbiter.claim(2, isClear: true, now: 8 * ms) == .drop)
        #expect(arbiter.claim(2, isClear: false, now: 8 * ms) == .drop)
        #expect(arbiter.claim(1, isClear: true, now: 16 * ms) == .deliver)
        #expect(arbiter.owner == nil)
        #expect(arbiter.claim(2, isClear: false, now: 24 * ms) == .deliver)
        #expect(arbiter.owner == 2)
    }

    @Test func aDeviceThatVanishesIsReplaced() {
        var arbiter = DeviceArbiter()
        _ = arbiter.claim(1, isClear: false, now: 0)
        #expect(arbiter.claim(2, isClear: false, now: 300 * ms) == .handOver)
        #expect(arbiter.owner == 2)
    }
}

@Suite struct InputTests {
    @Test func garbageContactsAreRejected() {
        #expect(touch(0.5, 0.5).isPlausible)
        #expect(touch(1.02, -0.01).isPlausible)
        #expect(!touch(.nan, 0.5).isPlausible)
        #expect(!touch(0.5, .infinity).isPlausible)
        #expect(!touch(4096, 0.5).isPlausible)
        #expect(!touch(0.5, 0.5, size: .nan).isPlausible)
    }

    @Test func dragStylePrecedence() {
        #expect(DragStyle.style(dragging: false, dragLock: false, threeFinger: false) == .unused)
        #expect(DragStyle.style(dragging: true, dragLock: false, threeFinger: false) == .withoutDragLock)
        #expect(DragStyle.style(dragging: true, dragLock: true, threeFinger: true) == .withDragLock)
        #expect(DragStyle.style(dragging: true, dragLock: false, threeFinger: true) == .threeFingerDrag)
    }
}
