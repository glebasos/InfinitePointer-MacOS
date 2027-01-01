import Testing
@testable import InfinitePointer

@Suite struct EdgeDragTests {
    let pad = FakePad()
    let pointer = FakePointer()
    let engine: EdgeDragEngine

    init() {
        let pointer = pointer
        engine = EdgeDragEngine(settings: testSettings(), source: pad, writer: pointer,
                                buttonIsDown: { pointer.isDown })
        engine.start()
        pointer.isDown = true
    }

    @Test func holdingTheRightEdgePansRight() {
        pad.finger(ms: 200, to: (1.0, 0.5))
        pad.finger(ms: 1000, from: (1.0, 0.5))
        // Normal speed is 600 pt/s, less the 60 ms dwell.
        #expect(pointer.panX > 500 && pointer.panX < 650)
        #expect(abs(pointer.panY) < 1)
    }

    @Test func topEdgePansUpTheScreen() {
        pad.finger(ms: 200, to: (0.5, 1.0))
        pad.finger(ms: 500, from: (0.5, 1.0))
        #expect(pointer.panY < -200)
        #expect(abs(pointer.panX) < 1)
    }

    @Test func diagonalApproachKeepsItsHeadingAndItsSpeed() {
        // 45° on the surface: the pad is 1.6 times as wide as it is tall.
        pad.finger(ms: 200, from: (0.7, 0.3), to: (1.0, 0.78))
        pad.finger(ms: 1000, from: (1.0, 0.78))
        #expect(pointer.panX > 0 && pointer.panY < 0)
        #expect(abs(abs(pointer.panY / pointer.panX) - 1) < 0.05)
        let length = (pointer.panX * pointer.panX + pointer.panY * pointer.panY).squareRoot()
        #expect(length > 500 && length < 650)
    }

    @Test func headingUsesTheShapeOfThePadInUse() {
        // The same 45°, on a squarer pad that only now started being touched.
        pad.surfaceAspect = 1.2
        pad.finger(ms: 200, from: (0.7, 0.3), to: (1.0, 0.66))
        pad.finger(ms: 1000, from: (1.0, 0.66))
        #expect(abs(abs(pointer.panY / pointer.panX) - 1) < 0.05)
    }

    @Test func nothingMovesWithoutTheButton() {
        pointer.isDown = false
        pad.finger(ms: 200, to: (1.0, 0.5))
        pad.finger(ms: 500, from: (1.0, 0.5))
        #expect(pointer.panX == 0)
    }

    @Test func clickLandingOnTheRimDoesNotDrift() {
        pad.finger(ms: 1000, from: (0.98, 0.5))
        #expect(pointer.panX == 0)
    }

    @Test func pushingOutwardFromTheRimArmsIt() {
        pad.finger(ms: 200, from: (0.955, 0.5), to: (0.995, 0.5))
        pad.finger(ms: 500, from: (0.995, 0.5))
        #expect(pointer.panX > 100)
    }

    @Test func grazeIsIgnored() {
        pad.finger(ms: 100, to: (0.9, 0.5))
        for _ in 0..<60 { pad.send([touch(1.0, 0.5, size: 0.14)]) }
        #expect(pointer.panX == 0)
    }

    @Test func stoppedEngineIsSilent() {
        engine.stop()
        pad.finger(ms: 200, to: (1.0, 0.5))
        pad.finger(ms: 500, from: (1.0, 0.5))
        #expect(pointer.panX == 0)
    }
}
