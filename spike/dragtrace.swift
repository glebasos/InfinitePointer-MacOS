// Where does the drag delay actually live?
//
// Prints one timeline of finger-count changes and left-button events, so the
// gap between "fingers left the pad" and "the system was willing to start a new
// drag" can be read directly instead of guessed at.
//
// NOTE: the event half of this needs Input Monitoring, not just Accessibility
// — a listen-only tap is created successfully without it and then silently
// receives nothing. Grant it to whichever app runs this, or use the app's own
// trace instead, which rides on the Accessibility grant it already has:
//
//   log stream --predicate 'subsystem == "com.gleb.infinitepointer"' --style compact
//
// Run it, do the thing that fails, ^C.
//
//   swiftc -O spike/dragtrace.swift -o spike/dragtrace && ./spike/dragtrace

import Foundation
import CoreGraphics
import AppKit
import IOKit.hid

// MARK: Multitouch

typealias MTDeviceRef = UnsafeMutableRawPointer
let FRAMEWORK = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
guard let handle = dlopen(FRAMEWORK, RTLD_LAZY) else {
    print("could not load MultitouchSupport"); exit(1)
}
typealias FnCreateList = @convention(c) () -> UnsafeMutableRawPointer?
typealias FnCallback   = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias FnRegister   = @convention(c) (MTDeviceRef, FnCallback) -> Void
typealias FnStart      = @convention(c) (MTDeviceRef, Int32) -> Int32

let createList = unsafeBitCast(dlsym(handle, "MTDeviceCreateList")!, to: FnCreateList.self)
let register   = unsafeBitCast(dlsym(handle, "MTRegisterContactFrameCallback")!, to: FnRegister.self)
let deviceStart = unsafeBitCast(dlsym(handle, "MTDeviceStart")!, to: FnStart.self)

let TOUCH_STRIDE = 96
let OFF_STATE = 20
let OFF_SIZE  = 48

// MARK: Shared timeline

let started = ProcessInfo.processInfo.systemUptime
func stamp() -> String { String(format: "%7.3f", ProcessInfo.processInfo.systemUptime - started) }
func button() -> String { CGEventSource.buttonState(.combinedSessionState, button: .left) ? "DOWN" : "up  " }

final class Trace: @unchecked Sendable {
    let lock = NSLock()
    var lastContacts = -1
    var liftAt: Double?
    var eventCount = 0

    func log(_ kind: String, _ detail: String) {
        lock.lock(); defer { lock.unlock() }
        print("\(stamp())  button=\(button())  \(kind.padding(toLength: 6, withPad: " ", startingAt: 0))  \(detail)")
        fflush(stdout)
    }
}
let T = Trace()

/// Same value InfinitePointer stamps into everything it posts.
let INFINITE_POINTER_SIGNATURE: Int64 = 0x494E_5030_5452_0001

// MARK: Frames

let frameCallback: FnCallback = { _, data, n, _, _ in
    var contacts = 0
    if let data, n > 0 {
        for i in 0..<Int(n) {
            let p = data.advanced(by: i * TOUCH_STRIDE)
            let state = p.load(fromByteOffset: OFF_STATE, as: Int32.self)
            let size = p.load(fromByteOffset: OFF_SIZE, as: Float.self)
            if state == 4 && size >= 0.30 { contacts += 1 }
        }
    }
    guard contacts != T.lastContacts else { return 0 }
    let previous = T.lastContacts
    T.lastContacts = contacts

    if contacts == 0 && previous > 0 {
        T.lock.lock(); T.liftAt = ProcessInfo.processInfo.systemUptime; T.lock.unlock()
        T.log("TOUCH", "pad clear  (all fingers lifted)")
    } else if previous <= 0 && contacts > 0 {
        T.log("TOUCH", "\(contacts) finger\(contacts == 1 ? "" : "s") down")
    } else {
        T.log("TOUCH", "\(contacts) contact\(contacts == 1 ? "" : "s")")
    }
    return 0
}

guard let raw = createList() else { print("no trackpad"); exit(1) }
let list = unsafeBitCast(raw, to: CFArray.self)
for i in 0..<CFArrayGetCount(list) {
    guard let ptr = CFArrayGetValueAtIndex(list, i) else { continue }
    let device = UnsafeMutableRawPointer(mutating: ptr)
    register(device, frameCallback)
    _ = deviceStart(device, 0)
}

// MARK: Events

func name(_ t: CGEventType) -> String {
    switch t {
    case .leftMouseDown: return "leftMouseDown"
    case .leftMouseUp: return "leftMouseUp"
    case .leftMouseDragged: return "leftMouseDragged"
    default: return "type \(t.rawValue)"
    }
}

let mask: CGEventMask =
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue)

// A listen-only tap is created successfully without Input Monitoring and then
// receives absolutely nothing, which reads exactly like "no events happened".
// Say so up front instead of letting a whole run go to waste.
let canListen = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
if !canListen {
    print("""
    ---------------------------------------------------------------------------
    NO EVENT CAPTURE: this process does not have Input Monitoring, so the button
    events below will be missing entirely. Finger tracing still works.

    For the full picture use the app's own trace instead — it runs on the
    Accessibility grant InfinitePointer already has:

      /usr/bin/log stream --predicate 'subsystem == "com.gleb.infinitepointer"' --level debug --style compact
    ---------------------------------------------------------------------------

    """)
}

guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                  place: .tailAppendEventTap,
                                  options: .listenOnly,
                                  eventsOfInterest: mask,
                                  callback: { _, type, event, _ in
    T.eventCount += 1
    let ours = event.getIntegerValueField(.eventSourceUserData) == INFINITE_POINTER_SIGNATURE
    var detail = name(type) + (ours ? "   [posted by InfinitePointer]" : "")

    // The number that matters: how long after the fingers left the pad the
    // system was finally willing to say the button had moved.
    T.lock.lock()
    if let lift = T.liftAt {
        let gap = (ProcessInfo.processInfo.systemUptime - lift) * 1000
        detail += String(format: "   (%.0f ms after lift)", gap)
        if type == .leftMouseDown { T.liftAt = nil }
    }
    T.lock.unlock()

    T.log("EVENT", detail)
    return Unmanaged.passUnretained(event)
}, userInfo: nil) else {
    print("""
    event tap refused — the process running this needs Accessibility.
    Grant it to Terminal (or whichever app is running this) and try again.
    """)
    exit(1)
}
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

print("""
tracing — trackpad frames and left-button events on one clock.

  1. drag a window, let go, then immediately try to drag it again
  2. select some text, let go, then immediately click to deselect

^C when done.

  time   button state   what
""")
signal(SIGINT) { _ in
    print("\n\(T.eventCount) button events seen." +
          (T.eventCount == 0 ? "  None at all — the tap saw nothing." : ""))
    exit(0)
}
CFRunLoopRun()
