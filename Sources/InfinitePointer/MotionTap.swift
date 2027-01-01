import Foundation
import CoreGraphics

/// Retypes the system's own pointer motion while this app is the one holding
/// the button down.
///
/// A synthetic `leftMouseDown` leaves the button logically down, but the window
/// server still reports the finger as `mouseMoved` — measured at ~126 Hz, with
/// not one `leftMouseDragged` among them. So the app used to make up the
/// difference by posting a `leftMouseDragged` of its own every frame on top.
///
/// That works, and for a window or a Dock icon it is invisible. But it doubles
/// the stream — ~102 Hz of ours interleaved one-for-one with the system's
/// ~126 Hz — and AppKit only coalesces *adjacent* motion events of the same
/// type. Alternating between two types means nothing ever collapses, and the
/// receiving app has to dequeue all ~225 of them per second.
///
/// A window move shrugs that off; it is one process doing cheap work per event.
/// A drag *session* — a file out of Finder, an image out of Photo Booth — does
/// not. Every event there costs a hit test and a cross-process
/// `draggingUpdated:`, so the session falls behind and the drag image retraces
/// the pointer's path a second or two late while the pointer itself stays
/// perfectly responsive.
///
/// So this does not add a second stream. It edits the one that already exists:
/// an active tap flips `mouseMoved` to `leftMouseDragged` in place, for as long
/// as the drag lasts. One event per frame, one type, coalescable — which is
/// exactly what a real drag looks like.
///
/// Needs no permission the app does not already have: an active tap requires
/// Accessibility, which is the same grant that lets it post events at all.
///
/// The tap lives on its own thread. On the main run loop, one blocking moment —
/// `DragStyle.current()` is a preferences round trip, and it runs on the main
/// thread at the start of a touch sequence — would stall the pointer for every
/// app on the system, and a tap that takes too long is switched off by the
/// window server outright.
final class MotionTap {

    /// Events this app posts carry this, so the tap can leave its own work
    /// alone rather than retyping something already the right type.
    private let signature: Int64

    private let lock = UnfairLock()
    /// Read on the tap's thread, written from the drag. Guards the moment
    /// between a release and the tap actually going quiet: an event already in
    /// flight must not become a drag after the button is up.
    private var retyping = false
    /// Written during `install()` and `discard()`, read on both threads, so
    /// behind the lock like the flag.
    private var tap: CFMachPort?

    init(signature: Int64) {
        self.signature = signature
    }

    /// Begin retyping. Returns whether the tap is live — `false` means the
    /// caller must go on echoing motion itself.
    ///
    /// The tap is created on first use rather than at launch, so that a user
    /// who never drags never gets a thread, and so that granting Accessibility
    /// after launch is picked up on the next drag instead of the next launch.
    func beginRetyping() -> Bool {
        // Twice at most. A tap made under an Accessibility grant that has since
        // been withdrawn stays dead after the grant comes back, and looks the
        // same as a live one until it is asked to switch on.
        for _ in 0..<2 {
            guard let tap = start() else { break }
            lock.locked { retyping = true }
            CGEvent.tapEnable(tap: tap, enable: true)
            if CGEvent.tapIsEnabled(tap: tap) { return true }
            Trace.drag.debug("motion tap is dead — making a new one")
            discard()
        }
        return false
    }

    /// Stop retyping, and take the tap back out of the system's event path.
    /// The flag is cleared first: disabling is not instant, and an event
    /// already on its way must not come out the far side as a drag.
    func endRetyping() {
        let tap = lock.locked { () -> CFMachPort? in
            retyping = false
            return self.tap
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
    }

    // MARK: Tap

    /// Idempotent. Retried on each drag while it keeps failing, since the only
    /// realistic reason to fail is an Accessibility grant that has not arrived.
    private func start() -> CFMachPort? {
        if let tap = lock.locked({ tap }) { return tap }

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            self.install()
            ready.signal()
            // Parked here for as long as the tap lives, waking only to hand an
            // event straight back. There is no timer and nothing polls.
            CFRunLoopRun()
        }
        thread.name = "com.gleb.infinitepointer.motion-tap"
        // This thread sits directly in the pointer's path: anything it waits
        // behind, the whole system's cursor waits behind too.
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return lock.locked { tap }
    }

    /// Invalidating the port also removes it from its thread's run loop, which
    /// then has nothing left to wait for and lets the thread finish.
    private func discard() {
        let dead = lock.locked { () -> CFMachPort? in
            defer { tap = nil; retyping = false }
            return tap
        }
        if let dead { CFMachPortInvalidate(dead) }
    }

    /// Runs on the tap's own thread, which must be the one running its run loop.
    private func install() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            // Far enough downstream that the cursor has already been moved by
            // the time the event arrives — this only ever changes what an app
            // is told the motion *was*, never where the pointer goes.
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: 1 << CGEventType.mouseMoved.rawValue,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<MotionTap>.fromOpaque(refcon).takeUnretainedValue()
                return tap.handle(type, event)
            },
            userInfo: context
        ) else {
            Trace.drag.debug("motion tap could not be created — echoing motion instead")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        // Left disabled: it is switched on for the length of a drag and off
        // again after, so the app is not in the path of every mouse movement
        // on the system for the sake of the occasional drag.
        CGEvent.tapEnable(tap: port, enable: false)
        lock.locked { tap = port }
    }

    /// Runs on the tap's thread, in the pointer's path. Every mouse movement
    /// on the system waits behind this, so it does the least it can.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .mouseMoved:
            guard lock.locked({ retyping }),
                  event.getIntegerValueField(.eventSourceUserData) != signature
            else { break }

            event.type = .leftMouseDragged
            // A drag event names the button that is down and the click that
            // opened it. A `mouseMoved` carries neither, and an app reading
            // those fields back would see no button and no click.
            event.setIntegerValueField(.mouseEventButtonNumber,
                                       value: Int64(CGMouseButton.left.rawValue))
            event.setIntegerValueField(.mouseEventClickState, value: 1)

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The window server switches a tap off if it ever takes too long,
            // and again whenever the user does something drastic. Neither is
            // a reason to stop dragging.
            if let tap = lock.locked({ retyping ? tap : nil }) {
                Trace.drag.debug("motion tap disabled by the system — re-enabling")
                CGEvent.tapEnable(tap: tap, enable: true)
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}
