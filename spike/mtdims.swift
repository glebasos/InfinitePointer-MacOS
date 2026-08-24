// M1: does MultitouchSupport report the physical surface size?
//
// Needed because trackpad coordinates are normalized 0…1 on *both* axes, so a
// physically diagonal drag reads as a steeper slope than it really is unless
// the pad's aspect ratio is known. Prints whatever the framework will admit to.

import Foundation

typealias MTDeviceRef = UnsafeMutableRawPointer
let FRAMEWORK = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
guard let handle = dlopen(FRAMEWORK, RTLD_LAZY) else { print("no framework"); exit(1) }

typealias FnCreateList = @convention(c) () -> UnsafeMutableRawPointer?
typealias FnSurface    = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
typealias FnSensors    = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
typealias FnBool       = @convention(c) (MTDeviceRef) -> Bool

func sym<T>(_ n: String, _ t: T.Type) -> T? {
    guard let p = dlsym(handle, n) else { print("  (missing symbol \(n))"); return nil }
    return unsafeBitCast(p, to: T.self)
}

let createList = unsafeBitCast(dlsym(handle, "MTDeviceCreateList")!, to: FnCreateList.self)
let surface = sym("MTDeviceGetSensorSurfaceDimensions", FnSurface.self)
let sensors = sym("MTDeviceGetSensorDimensions", FnSensors.self)
let builtIn = sym("MTDeviceIsBuiltIn", FnBool.self)

guard let raw = createList() else { print("no devices"); exit(1) }
let list = unsafeBitCast(raw, to: CFArray.self)
print("devices: \(CFArrayGetCount(list))")

for i in 0..<CFArrayGetCount(list) {
    guard let ptr = CFArrayGetValueAtIndex(list, i) else { continue }
    let dev = UnsafeMutableRawPointer(mutating: ptr)
    print("--- device \(i)  builtIn=\(builtIn?(dev) ?? false)")
    if let surface {
        var w: Int32 = 0, h: Int32 = 0
        let rc = surface(dev, &w, &h)
        print(String(format: "  surface rc=%d  w=%d h=%d  -> %.1f x %.1f mm  aspect=%.3f",
                     rc, w, h, Double(w) / 100, Double(h) / 100,
                     h != 0 ? Double(w) / Double(h) : 0))
    }
    if let sensors {
        var r: Int32 = 0, c: Int32 = 0
        let rc = sensors(dev, &r, &c)
        print(String(format: "  sensors rc=%d  a=%d b=%d  aspect=%.3f",
                     rc, r, c, r != 0 ? Double(c) / Double(r) : 0))
    }
}
