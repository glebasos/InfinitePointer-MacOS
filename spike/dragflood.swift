// What does the event stream actually look like while a drag is running?
//
// The dragged item lagging behind the pointer in Finder / Photo Booth — but not
// when moving a window or a Dock icon — points at the *stream*, not at the
// positions in it: a drag session that has to chew through more events than it
// can render replays the pointer's path a few hundred milliseconds late.
//
// This is a listen-only tap. It answers three questions:
//
//   1. how many motion events per second reach an app while a drag is live,
//   2. how many of those are InfinitePointer's echo vs. the system's own —
//      i.e. is every frame being reported twice, and
//   3. how stale each one is by the time it is delivered (now − its own
//      timestamp), which is where a backlog shows up directly.
//
// NOTE: needs Input Monitoring, not just Accessibility. A listen-only tap is
// created successfully without it and then silently receives nothing.
//
//   swiftc -O spike/dragflood.swift -o spike/dragflood && ./spike/dragflood
//
// Run it, do the drag that lags, ^C.

import Foundation
import CoreGraphics
import IOKit.hid

/// Same value InfinitePointer stamps into everything it posts.
let SIGNATURE: Int64 = 0x494E_5030_5452_0001

/// `CGEventTimestamp` is nanoseconds since boot — the same clock as
/// `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)`, and *not* mach absolute ticks,
/// which on Apple silicon run at 24 MHz and would read ~42x too large.
func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
func seconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1e9 }

final class Window {
    var start = 0.0
    var ours = 0
    var system = 0
    /// Broken out by type, because whether the system reports the finger as
    /// `mouseMoved` or as `leftMouseDragged` decides the whole fix.
    var oursDragged = 0
    var oursMoved = 0
    var systemDragged = 0
    var systemMoved = 0
    /// Longest run of consecutive same-type events. AppKit only coalesces
    /// adjacent motion events of one type, so a stream that alternates between
    /// two types cannot collapse and the app must dequeue every single one.
    var lastType: CGEventType?
    var run = 0
    var runSum = 0.0
    var runs = 0
    var runMax = 0
    var ageSum = 0.0
    var ageMax = 0.0
    var lastPoint = CGPoint.zero
    var travel = 0.0
    /// How far behind the newest system position ours claimed to be. If the
    /// echo is posting a stale cursor read, this is where it shows.
    var behindSum = 0.0
    var behindMax = 0.0

    func reset(at t: Double) {
        start = t; ours = 0; system = 0; ageSum = 0; ageMax = 0; travel = 0
        behindSum = 0; behindMax = 0
        oursDragged = 0; oursMoved = 0; systemDragged = 0; systemMoved = 0
        lastType = nil; run = 0; runSum = 0; runs = 0; runMax = 0
    }

    /// Call with every motion event, in arrival order.
    func note(run type: CGEventType) {
        if type == lastType {
            run += 1
        } else {
            if run > 0 { runSum += Double(run); runs += 1; runMax = max(runMax, run) }
            lastType = type
            run = 1
        }
    }
    var count: Int { ours + system }

    func report(at t: Double) {
        guard count > 0 else { return }
        let span = t - start
        let rate = Double(count) / span
        let echoes = max(ours, 1)
        if run > 0 { runSum += Double(run); runs += 1; runMax = max(runMax, run) }
        print(String(format:
            "  %5.0f Hz   ours %3d (%d dragged, %d moved)   system %3d (%d dragged, %d moved)",
            rate, ours, oursDragged, oursMoved, system, systemDragged, systemMoved))
        print(String(format:
            "            same-type run avg %4.1f  max %3d   delivery lag avg %5.1f ms  max %5.1f ms" +
            "   echo behind avg %4.1f pt   moved %5.0f pt",
            runs > 0 ? runSum / Double(runs) : 0, runMax,
            ageSum / Double(count) * 1000, ageMax * 1000,
            behindSum / Double(echoes), travel))
        fflush(stdout)
        reset(at: t)
    }
}

let window = Window()
var dragging = false
var dragStart = 0.0
var lastSystemPoint = CGPoint.zero
var totals = (ours: 0, system: 0)

func handle(_ type: CGEventType, _ event: CGEvent) {
    let t = now()
    let age = t - seconds(event.timestamp)
    let mine = event.getIntegerValueField(.eventSourceUserData) == SIGNATURE
    let point = event.location

    switch type {
    case .leftMouseDown:
        dragging = true
        dragStart = t
        totals = (0, 0)
        window.reset(at: t)
        window.lastPoint = point
        lastSystemPoint = point
        print("\ndown \(mine ? "(InfinitePointer)" : "(system)")  at \(Int(point.x)),\(Int(point.y))")
        fflush(stdout)

    case .leftMouseUp:
        window.report(at: t)
        let span = t - dragStart
        print(String(format: "up   after %.2f s — %d motion events (%d ours, %d system), %.0f Hz overall",
                     span, totals.ours + totals.system, totals.ours, totals.system,
                     Double(totals.ours + totals.system) / max(span, 0.001)))
        fflush(stdout)
        dragging = false

    case .leftMouseDragged, .mouseMoved:
        guard dragging else { return }
        window.note(run: type)
        if mine {
            window.ours += 1
            totals.ours += 1
            if type == .leftMouseDragged { window.oursDragged += 1 } else { window.oursMoved += 1 }
            let behind = hypot(point.x - lastSystemPoint.x, point.y - lastSystemPoint.y)
            window.behindSum += behind
            window.behindMax = max(window.behindMax, behind)
        } else {
            window.system += 1
            totals.system += 1
            if type == .leftMouseDragged { window.systemDragged += 1 } else { window.systemMoved += 1 }
            lastSystemPoint = point
        }
        window.ageSum += age
        window.ageMax = max(window.ageMax, age)
        window.travel += hypot(point.x - window.lastPoint.x, point.y - window.lastPoint.y)
        window.lastPoint = point
        if t - window.start >= 0.5 { window.report(at: t) }

    default:
        break
    }
}

guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
    print("""
    Input Monitoring is not granted to whatever is running this, so the tap \
    would receive nothing at all. Grant it in System Settings → Privacy & \
    Security → Input Monitoring (for Terminal, if that is what you ran this from).
    """)
    exit(1)
}

let mask: CGEventMask =
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue) |
    (1 << CGEventType.leftMouseDragged.rawValue) |
    (1 << CGEventType.mouseMoved.rawValue)

// .cgAnnotatedSessionEventTap is the closest listening point to where an app
// actually receives its events, which is the whole question here.
guard let tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap,
                                  place: .tailAppendEventTap,
                                  options: .listenOnly,
                                  eventsOfInterest: mask,
                                  callback: { _, type, event, _ in
                                      handle(type, event)
                                      return Unmanaged.passUnretained(event)
                                  },
                                  userInfo: nil) else {
    print("could not create the tap"); exit(1)
}

let loopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), loopSource, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

print("watching. drag something in Finder, then ^C.")
fflush(stdout)
CFRunLoopRun()
