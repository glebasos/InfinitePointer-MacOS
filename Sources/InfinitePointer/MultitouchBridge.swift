import Foundation
import IOKit

/// A single finger contact on the trackpad surface.
struct Touch {
    let identifier: Int32
    let state: Int32
    /// 0…1, left → right.
    let x: Float
    /// 0…1, **bottom → top** (opposite of screen coordinates).
    let y: Float
    let vx: Float
    let vy: Float
    /// Contact area. A firm fingertip reads ~0.6–1.1; a grazing touch reads < 0.2.
    let size: Float

    /// State 4 == fully touching. Other states are make/break/hover transitions.
    var isTouching: Bool { state == 4 }

    /// Whether this could be a real contact at all. The memory layout it is read
    /// from is private and undocumented: if a macOS update shifts it, the values
    /// turn to garbage, and garbage must not press buttons or move the pointer.
    var isPlausible: Bool {
        let range: ClosedRange<Float> = -0.5...1.5
        return range.contains(x) && range.contains(y) && size.isFinite && size >= 0
    }
}

/// Thin `dlopen` shim over the private MultitouchSupport framework.
///
/// Loaded dynamically rather than linked: the framework ships only inside the
/// dyld shared cache (no on-disk binary), and dynamic loading lets the app
/// degrade to a clear "unsupported" state instead of failing to launch if a
/// future macOS drops these symbols.
///
/// Struct layout below was verified empirically against macOS 26.6 on Apple
/// Silicon — see spike/mtspike.swift and the hex dump it produces.
final class MultitouchBridge {

    // MARK: C function types

    private typealias MTDeviceRef   = UnsafeMutableRawPointer
    private typealias FnCreateList  = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias FnCallback    = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias FnRegister    = @convention(c) (MTDeviceRef, FnCallback) -> Void
    private typealias FnUnregister  = @convention(c) (MTDeviceRef, FnCallback) -> Void
    private typealias FnStart       = @convention(c) (MTDeviceRef, Int32) -> Int32
    private typealias FnStop        = @convention(c) (MTDeviceRef) -> Int32
    private typealias FnBool        = @convention(c) (MTDeviceRef) -> Bool
    private typealias FnDimensions  = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias FnDeviceID    = @convention(c) (MTDeviceRef, UnsafeMutablePointer<UInt64>) -> Int32

    // MARK: MTTouch layout (C rules, stride 96 bytes)

    private static let touchStride = 96
    private enum Off {
        static let identifier = 16
        static let state      = 20
        static let posX       = 32
        static let posY       = 36
        static let velX       = 40
        static let velY       = 44
        static let size       = 48
    }

    // MARK: Loaded symbols

    private let handle: UnsafeMutableRawPointer
    private let createList: FnCreateList
    private let register: FnRegister
    private let unregister: FnUnregister?
    private let deviceStart: FnStart
    private let deviceStop: FnStop?
    private let isBuiltIn: FnBool?
    private let surfaceDimensions: FnDimensions?
    private let deviceID: FnDeviceID?

    private var devices: [MTDeviceRef] = []
    private(set) var isRunning = false

    /// Physical width ÷ height of each open device's surface. Contact positions are
    /// normalized to 0…1 on *both* axes, so without this there is no way to
    /// tell how slanted a diagonal finger movement really was: on a pad half as
    /// tall as it is wide, a physical 45° drag reads as 63°.
    ///
    /// Keyed by the same value the frame handler is given. A Magic Trackpad is
    /// noticeably squarer than a built-in pad, so one answer does not fit both.
    private(set) var surfaceAspects: [Int: Double] = [:]

    /// Used when the framework declines to report a size. Every Apple trackpad
    /// is a landscape rectangle in roughly this proportion — a built-in Apple
    /// Silicon pad measures 142.7 × 85.1 mm, or 1.68.
    static let defaultSurfaceAspect: Double = 1.6

    /// Called on the multitouch thread (~125 Hz while any finger is in
    /// contact, plus a final empty frame once the last one lifts).
    /// Must be fast and must not block.
    ///
    /// The first argument says which device the frame came from. With more
    /// than one device open their frames arrive through this one callback,
    /// interleaved, and an empty frame from one says nothing about the other.
    static var frameHandler: ((Int, [Touch], Double) -> Void)?

    // MARK: Lifecycle

    init?() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_LAZY) else { return nil }
        handle = h

        func required<T>(_ name: String, _ type: T.Type) -> T? {
            guard let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let cl = required("MTDeviceCreateList", FnCreateList.self),
              let rg = required("MTRegisterContactFrameCallback", FnRegister.self),
              let st = required("MTDeviceStart", FnStart.self)
        else { return nil }

        createList    = cl
        register      = rg
        deviceStart   = st
        unregister    = required("MTUnregisterContactFrameCallback", FnUnregister.self)
        deviceStop    = required("MTDeviceStop", FnStop.self)
        isBuiltIn     = required("MTDeviceIsBuiltIn", FnBool.self)
        surfaceDimensions = required("MTDeviceGetSensorSurfaceDimensions", FnDimensions.self)
        deviceID      = required("MTDeviceGetDeviceID", FnDeviceID.self)
    }

    /// The C trampoline. Cannot capture context, so it routes through the static
    /// `frameHandler`.
    private static let trampoline: FnCallback = { device, data, count, timestamp, _ in
        guard let handler = MultitouchBridge.frameHandler else { return 0 }

        // An empty frame is not noise to be filtered out — it is the report
        // that the pad is now clear, which is what ends a drag. The contact
        // pointer may be null when the count is zero, so both are checked.
        var touches: [Touch] = []
        if let data, count > 0 {
            touches.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let p = data.advanced(by: i * MultitouchBridge.touchStride)
                let touch = Touch(
                    identifier: p.load(fromByteOffset: Off.identifier, as: Int32.self),
                    state:      p.load(fromByteOffset: Off.state,      as: Int32.self),
                    x:          p.load(fromByteOffset: Off.posX,       as: Float.self),
                    y:          p.load(fromByteOffset: Off.posY,       as: Float.self),
                    vx:         p.load(fromByteOffset: Off.velX,       as: Float.self),
                    vy:         p.load(fromByteOffset: Off.velY,       as: Float.self),
                    size:       p.load(fromByteOffset: Off.size,       as: Float.self)
                )
                if touch.isPlausible { touches.append(touch) }
            }
        }
        handler(Int(bitPattern: device), touches, timestamp)
        return 0
    }

    /// Enumerate trackpads and begin delivering frames. Idempotent.
    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        // The list is created +1 and deliberately never released: it is what
        // keeps the device references below alive, and they are used for as
        // long as the devices stay open. One small list per restart.
        guard let raw = createList() else { return false }
        let list = unsafeBitCast(raw, to: CFArray.self)

        var candidates: [MTDeviceRef] = []
        for i in 0..<CFArrayGetCount(list) {
            guard let ptr = CFArrayGetValueAtIndex(list, i) else { continue }
            candidates.append(UnsafeMutableRawPointer(mutating: ptr))
        }

        // Every trackpad is driven, built in or not: a laptop on a desk is often
        // used through a Magic Trackpad. `TrackpadSource` lets only one of them
        // speak at a time.
        //
        // A Magic Mouse also enumerates as a multitouch device, and must be left
        // out. Its surface is where the clicking finger rests, so its rim would
        // start pans during an ordinary click-drag. The framework does not say
        // what a device is, but the I/O registry names it, keyed by the same ID
        // — and failing that, a mouse is taller than it is wide and no trackpad
        // is. Built-in devices are never doubted.
        let mice = MultitouchBridge.mouseIDs()
        candidates.removeAll { device in
            if isBuiltIn?(device) ?? false { return false }
            var id: UInt64 = 0
            if let deviceID, deviceID(device, &id) == 0, mice.contains(id) { return true }
            if let ratio = surfaceRatio(of: device), ratio < 1 { return true }
            return false
        }

        for device in candidates {
            register(device, MultitouchBridge.trampoline)
            guard deviceStart(device, 0) == 0 else {
                // Otherwise the callback stays attached to a device that is
                // never stopped, and a later restart attaches it a second time
                // — every frame from it then arrives twice.
                unregister?(device, MultitouchBridge.trampoline)
                continue
            }
            devices.append(device)
            // Anything outside the range of a plausible landscape pad means the
            // signature has drifted and the numbers are garbage.
            if let ratio = surfaceRatio(of: device), ratio > 1, ratio < 3 {
                surfaceAspects[Int(bitPattern: device)] = ratio
            }
        }

        isRunning = !devices.isEmpty
        return isRunning
    }

    /// Tear down all devices. Safe to call repeatedly.
    func stop() {
        for device in devices {
            unregister?(device, MultitouchBridge.trampoline)
            _ = deviceStop?(device)
            // Deliberately not calling MTDeviceRelease: the devices come from a
            // list we do not own, and an over-release here would crash on the
            // wake-from-sleep restart path. Leaking a handful of bytes per wake
            // is the cheaper mistake.
        }
        devices.removeAll()
        surfaceAspects.removeAll()
        isRunning = false
    }

    /// Width ÷ height as the framework reports it, in hundredths of a
    /// millimetre, or nil if it will not say.
    private func surfaceRatio(of device: MTDeviceRef) -> Double? {
        var width: Int32 = 0, height: Int32 = 0
        guard let surfaceDimensions,
              surfaceDimensions(device, &width, &height) == 0,
              width > 0, height > 0 else { return nil }
        return Double(width) / Double(height)
    }

    /// Multitouch IDs of every device the I/O registry names as a mouse.
    private static func mouseIDs() -> Set<UInt64> {
        var ids = Set<UInt64>()
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("AppleMultitouchDevice"),
                                           &iterator) == KERN_SUCCESS else { return ids }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let product = IORegistryEntryCreateCFProperty(
                      service, "Product" as CFString, nil, 0)?.takeRetainedValue() as? String,
                  product.localizedCaseInsensitiveContains("mouse"),
                  let id = IORegistryEntryCreateCFProperty(
                      service, "Multitouch ID" as CFString, nil, 0)?.takeRetainedValue() as? NSNumber
            else { continue }
            ids.insert(id.uint64Value)
        }
        return ids
    }
}
