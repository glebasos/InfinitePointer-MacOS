// M0 part 2: edge calibration + drag-gate validation.
// Runs until killed. Prints a rolling summary every 2s so it can be read at
// any moment without stopping the run.

import Foundation
import CoreGraphics
import AppKit

typealias MTDeviceRef = UnsafeMutableRawPointer
let FRAMEWORK = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
guard let handle = dlopen(FRAMEWORK, RTLD_LAZY) else { exit(1) }

typealias FnCreateList = @convention(c) () -> UnsafeMutableRawPointer?
typealias FnCallback   = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias FnRegister   = @convention(c) (MTDeviceRef, FnCallback) -> Void
typealias FnStart      = @convention(c) (MTDeviceRef, Int32) -> Int32

let createList = unsafeBitCast(dlsym(handle, "MTDeviceCreateList")!, to: FnCreateList.self)
let register   = unsafeBitCast(dlsym(handle, "MTRegisterContactFrameCallback")!, to: FnRegister.self)
let start      = unsafeBitCast(dlsym(handle, "MTDeviceStart")!, to: FnStart.self)

let TOUCH = 96
func i32(_ p: UnsafeMutableRawPointer, _ o: Int) -> Int32 { p.load(fromByteOffset: o, as: Int32.self) }
func f32(_ p: UnsafeMutableRawPointer, _ o: Int) -> Float { p.load(fromByteOffset: o, as: Float.self) }

final class Stats: @unchecked Sendable {
    var minX: Float = 9, maxX: Float = -9, minY: Float = 9, maxY: Float = -9
    var dMinX: Float = 9, dMaxX: Float = -9, dMinY: Float = 9, dMaxY: Float = -9
    var cgDown = 0, nsDown = 0, total = 0, dragFrames = 0
    var maxFingers: Int32 = 0
    var edgeSizes: [Float] = []
    var fingersDuringDrag: Int32 = 0
}
let S = Stats()

let cb: FnCallback = { _, data, n, _, _ in
    guard let data, n > 0 else { return 0 }
    S.total += 1
    S.maxFingers = max(S.maxFingers, n)

    let cg = CGEventSource.buttonState(.combinedSessionState, button: .left)
    let ns = (NSEvent.pressedMouseButtons & 0x1) != 0
    if cg { S.cgDown += 1 }
    if ns { S.nsDown += 1 }
    let dragging = cg || ns
    if dragging { S.dragFrames += 1; S.fingersDuringDrag = max(S.fingersDuringDrag, n) }

    for i in 0..<Int(n) {
        let p = data.advanced(by: i * TOUCH)
        guard i32(p, 20) == 4 else { continue }
        let x = f32(p, 32), y = f32(p, 36), sz = f32(p, 48)
        S.minX = min(S.minX, x); S.maxX = max(S.maxX, x)
        S.minY = min(S.minY, y); S.maxY = max(S.maxY, y)
        if dragging {
            S.dMinX = min(S.dMinX, x); S.dMaxX = max(S.dMaxX, x)
            S.dMinY = min(S.dMinY, y); S.dMaxY = max(S.dMaxY, y)
        }
        if x > 0.93 || x < 0.07 || y > 0.93 || y < 0.07 { S.edgeSizes.append(sz) }
    }
    return 0
}

guard let raw = createList() else { exit(1) }
let list = unsafeBitCast(raw, to: CFArray.self)
for i in 0..<CFArrayGetCount(list) {
    guard let d = CFArrayGetValueAtIndex(list, i) else { continue }
    let dev = UnsafeMutableRawPointer(mutating: d)
    register(dev, cb)
    _ = start(dev, 0)
}

func rng(_ a: Float, _ b: Float) -> String {
    a > 8 ? "  (none)      " : String(format: "%.3f … %.3f", a, b)
}

let timer = DispatchSource.makeTimerSource(queue: .global())
timer.schedule(deadline: .now() + 2, repeating: 2)
timer.setEventHandler {
    var s = "---- SUMMARY ----\n"
    s += "frames=\(S.total)  dragFrames=\(S.dragFrames)  (cg=\(S.cgDown) ns=\(S.nsDown))  maxFingers=\(S.maxFingers)  maxFingersDuringDrag=\(S.fingersDuringDrag)\n"
    s += "free  : x \(rng(S.minX, S.maxX))   y \(rng(S.minY, S.maxY))\n"
    s += "drag  : x \(rng(S.dMinX, S.dMaxX))   y \(rng(S.dMinY, S.dMaxY))\n"
    if S.edgeSizes.isEmpty {
        s += "edge  : never reached edge band\n"
    } else {
        let avg = S.edgeSizes.reduce(0, +) / Float(S.edgeSizes.count)
        s += String(format: "edge  : n=%d avg-size=%.2f min=%.2f max=%.2f\n", S.edgeSizes.count, avg, S.edgeSizes.min()!, S.edgeSizes.max()!)
    }
    print(s); fflush(stdout)
}
timer.resume()

print("running — drag away, tell Claude when to stop"); fflush(stdout)
CFRunLoopRun()
