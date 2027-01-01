import Testing
@testable import InfinitePointer

@Suite struct TapDragTests {
    let pad = FakePad()
    let pointer = FakePointer()
    let engine: TapDragEngine

    init() {
        engine = TestEngine.tapDrag(pad, pointer, style: .unused)
        engine.start()
    }

    // MARK: The gesture

    @Test func quickReplantDragsAsSoonAsItMoves() {
        pad.tap()
        pad.wait(ms: 90)
        pad.finger(ms: 40, to: (0.55, 0.5))
        #expect(pointer.presses == 1)
        pad.lift()
        #expect(pointer.releases == 1)
    }

    @Test func stillHoldDragsAfterTheSettleTime() {
        pad.tap()
        pad.wait(ms: 180)
        pad.finger(ms: 160)
        #expect(pointer.presses == 0)
        pad.finger(ms: 60)
        #expect(pointer.presses == 1)
    }

    @Test func dragsCanFollowEachOtherImmediately() {
        for expected in 1...3 {
            pad.tap()
            pad.wait(ms: 90)
            pad.finger(ms: 40, to: (0.55, 0.5))
            pad.lift()
            #expect(pointer.presses == expected)
            #expect(pointer.releases == expected)
            pad.wait(ms: 100)
        }
    }

    @Test func doubleTapIsNotADrag() {
        pad.tap()
        pad.wait(ms: 90)
        pad.tap()
        #expect(pointer.presses == 0)
    }

    @Test func clickThenSweepIsNotADrag() {
        pad.tap()
        pad.wait(ms: 150)
        pad.finger(ms: 400, to: (0.8, 0.5))
        #expect(pointer.presses == 0)
    }

    @Test func lateReplantIsNotADrag() {
        pad.tap()
        pad.wait(ms: 400)
        pad.finger(ms: 400)
        #expect(pointer.presses == 0)
    }

    @Test func tailOfAScrollIsNotATap() {
        for _ in 0..<20 { pad.send([touch(0.4, 0.5, id: 1), touch(0.6, 0.5, id: 2)]) }
        pad.finger(ms: 24)
        pad.lift()
        pad.wait(ms: 90)
        pad.finger(ms: 300, to: (0.6, 0.5))
        #expect(pointer.presses == 0)
    }

    // MARK: A rejected contact must not become the next opening tap

    @Test func restOfARejectedSweepIsNotATap() {
        pad.tap()
        pad.wait(ms: 150)
        // A small correction of the pointer: over 1% of the pad, so the hold is
        // given up, and then lifted soon enough to look like a tap itself.
        pad.finger(ms: 120, to: (0.52, 0.5))
        pad.lift()
        pad.wait(ms: 90)
        pad.finger(ms: 80, to: (0.6, 0.5))
        #expect(pointer.presses == 0)
    }

    @Test func restOfAPhysicalClickIsNotATap() {
        pad.finger(ms: 40)
        pointer.isDown = true
        pad.finger(ms: 120)
        pointer.isDown = false
        // The button comes up a few frames before the finger does.
        pad.finger(ms: 48)
        pad.lift()
        pad.wait(ms: 90)
        pad.finger(ms: 80, to: (0.6, 0.5))
        #expect(pointer.presses == 0)
    }

    // MARK: Sharing the button

    @Test func tapToClickOwnPressDoesNotCancelTheGesture() {
        pad.finger(ms: 60)
        pointer.isDown = true
        pad.lift()
        pointer.isDown = false
        pad.wait(ms: 90)
        pad.finger(ms: 40, to: (0.55, 0.5))
        #expect(pointer.presses == 1)
    }

    @Test func physicalReleaseAbandonsTheDragWithoutASecondRelease() {
        pad.tap()
        pad.wait(ms: 90)
        pad.finger(ms: 40, to: (0.55, 0.5))
        pad.finger(ms: 150, from: (0.55, 0.5))
        pointer.isDown = false
        pad.finger(ms: 24, from: (0.55, 0.5))
        pad.lift()
        #expect(pointer.abandons == 1)
        #expect(pointer.releases == 0)
    }

    // MARK: Control

    @Test func stoppingMidDragReleasesTheButton() {
        pad.tap()
        pad.wait(ms: 90)
        pad.finger(ms: 40, to: (0.55, 0.5))
        engine.stop()
        #expect(pointer.releases == 1)
        #expect(!pointer.isDown)
    }

    @Test func firstTapAfterAResetMidScrollStillCounts() {
        pad.send([touch(0.4, 0.5, id: 1), touch(0.6, 0.5, id: 2)])
        // Sleep or a device change: the frame reporting the lift never comes.
        engine.reset()
        pad.wait(ms: 2000)
        pad.tap()
        pad.wait(ms: 90)
        pad.finger(ms: 40, to: (0.55, 0.5))
        #expect(pointer.presses == 1)
    }

    @Test(arguments: [DragStyle.withoutDragLock, .withDragLock, .threeFingerDrag])
    func standsDownWhileMacOSDoesTheDragging(style: DragStyle) {
        let pad = FakePad(), pointer = FakePointer()
        let engine = TestEngine.tapDrag(pad, pointer, style: style)
        engine.start()
        pad.tap()
        pad.wait(ms: 90)
        pad.finger(ms: 300, to: (0.6, 0.5))
        #expect(!engine.isActive)
        #expect(pointer.presses == 0)
    }
}

enum TestEngine {
    static func tapDrag(_ pad: FakePad, _ pointer: FakePointer, style: DragStyle) -> TapDragEngine {
        TapDragEngine(settings: testSettings(), source: pad, writer: pointer,
                      buttonIsDown: { pointer.isDown }, systemStyle: { style })
    }
}
