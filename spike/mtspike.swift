// M0 spike: validate MultitouchSupport private API on macOS 26 / Apple Silicon.
// Reads raw finger contacts and dumps normalized coordinates + drag-button state.
//
// Deliberately reads the MTTouch struct via explicit byte offsets rather than a
// Swift struct: Swift does not guarantee C-compatible layout for native structs,
// and the whole point of this spike is to verify the layout empirically.

import Foundation
import CoreGraphics

typealias MTDeviceRef = UnsafeMutableRawPointer

let FRAMEWORK = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

guard let handle = dlopen(FRAMEWORK, RTLD_LAZY) else {
    FileHandle.standardError.write("FATAL: dlopen failed: \(String(cString: dlerror()))\n".data(using: .utf8)!)
    exit(1)
}
print("dlopen OK")

func sym(_ name: String) -> UnsafeMutableRawPointer? {
    let p = dlsym(handle, name)
    print("  dlsym \(name): \(p == nil ? "MISSING" : "ok")")
    return p
}

print("resolving symbols:")
let pCreateList   = sym("MTDeviceCreateList")
let pRegister     = sym("MTRegisterContactFrameCallback")
let pStart        = sym("MTDeviceStart")
let pStop         = sym("MTDeviceStop")
let pRelease      = sym("MTDeviceRelease")
let pIsRunning    = sym("MTDeviceIsRunning")
let pIsBuiltIn    = sym("MTDeviceIsBuiltIn")
_ = pStop; _ = pRelease

guard let pCreateList, let pRegister, let pStart else {
    print("FATAL: required symbols missing")
    exit(1)
}

typealias FnCreateList = @convention(c) () -> UnsafeMutableRawPointer?
typealias FnCallback   = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias FnRegister   = @convention(c) (MTDeviceRef, FnCallback) -> Void
typealias FnStart      = @convention(c) (MTDeviceRef, Int32) -> Int32
typealias FnBool       = @convention(c) (MTDeviceRef) -> Bool

let createList = unsafeBitCast(pCreateList, to: FnCreateList.self)
let register   = unsafeBitCast(pRegister,   to: FnRegister.self)
let start      = unsafeBitCast(pStart,      to: FnStart.self)

// ---- MTTouch layout under test (C rules, sizeof == 96) ----
// 0  int   frame
// 8  double timestamp
// 16 int   identifier
// 20 int   state
// 24 int   fingerID
// 28 int   handID
// 32 MTReadout normalized { position{x,y}, velocity{x,y} }  (4 floats)
// 48 float size
// 52 int   zero1
// 56 float angle
// 60 float majorAxis
// 64 float minorAxis
// 68 MTReadout absolute (4 floats, mm)
// 84 int   zero2[2]
// 92 float density
let TOUCH_SIZE = 96

func i32(_ p: UnsafeMutableRawPointer, _ off: Int) -> Int32 { p.load(fromByteOffset: off, as: Int32.self) }
func f32(_ p: UnsafeMutableRawPointer, _ off: Int) -> Float { p.load(fromByteOffset: off, as: Float.self) }
func f64(_ p: UnsafeMutableRawPointer, _ off: Int) -> Double { p.load(fromByteOffset: off, as: Double.self) }

var lastPrint: Double = 0
var frameCount = 0
var lastRateReport = Date().timeIntervalSince1970
var dumpedHex = false
var sawTouchCount = 0

let callback: FnCallback = { _, data, nTouches, timestamp, frame in
    guard let data = data, nTouches > 0 else { return 0 }
    frameCount += 1
    sawTouchCount += 1

    let now = Date().timeIntervalSince1970

    // One-time raw hex dump of the first contact, to eyeball the layout.
    if !dumpedHex {
        dumpedHex = true
        var s = "RAW first touch (96 bytes):\n"
        for row in 0..<6 {
            var line = String(format: "  +%02d  ", row * 16)
            for col in 0..<16 {
                let b = data.load(fromByteOffset: row * 16 + col, as: UInt8.self)
                line += String(format: "%02x ", b)
            }
            s += line + "\n"
        }
        print(s)
    }

    // Frame-rate probe, reported once per second.
    if now - lastRateReport >= 1.0 {
        print(String(format: ">>> frames in last %.2fs: %d  (~%.0f Hz)", now - lastRateReport, frameCount, Double(frameCount) / (now - lastRateReport)))
        frameCount = 0
        lastRateReport = now
    }

    // Throttle per-touch printing to ~10 Hz.
    guard now - lastPrint >= 0.1 else { return 0 }
    lastPrint = now

    // Drag gate under test: does this report the button during a three-finger drag?
    let leftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)

    var line = String(format: "f=%d t=%.3f n=%d btnL=%@ | ", frame, timestamp, nTouches, leftDown ? "DOWN" : "up  ")
    for i in 0..<Int(nTouches) {
        let p = data.advanced(by: i * TOUCH_SIZE)
        let ident = i32(p, 16)
        let state = i32(p, 20)
        let nx = f32(p, 32), ny = f32(p, 36)
        let vx = f32(p, 40), vy = f32(p, 44)
        let size = f32(p, 48)
        line += String(format: "[id=%d st=%d x=%.3f y=%.3f vx=%+.2f vy=%+.2f sz=%.2f] ",
                       ident, state, nx, ny, vx, vy, size)
    }
    print(line)
    return 0
}

guard let listRaw = createList() else {
    print("FATAL: MTDeviceCreateList returned nil")
    exit(1)
}
let list = unsafeBitCast(listRaw, to: CFArray.self)
let count = CFArrayGetCount(list)
print("MT devices found: \(count)")
if count == 0 {
    print("FATAL: no multitouch devices")
    exit(1)
}

for i in 0..<count {
    guard let dev = CFArrayGetValueAtIndex(list, i) else { continue }
    let device = UnsafeMutableRawPointer(mutating: dev)
    var builtIn = "unknown"
    if let pIsBuiltIn {
        builtIn = unsafeBitCast(pIsBuiltIn, to: FnBool.self)(device) ? "built-in" : "external"
    }
    register(device, callback)
    let rc = start(device, 0)
    var running = "unknown"
    if let pIsRunning {
        running = unsafeBitCast(pIsRunning, to: FnBool.self)(device) ? "running" : "NOT running"
    }
    print("device[\(i)] \(builtIn): MTDeviceStart rc=\(rc) -> \(running)")
}

print("--- touch the trackpad now; ^C to stop ---")
fflush(stdout)

// Auto-exit so an unattended run cannot hang forever.
DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
    print("=== 45s elapsed, exiting. total touch frames seen: \(sawTouchCount) ===")
    exit(sawTouchCount > 0 ? 0 : 2)
}

CFRunLoopRun()
