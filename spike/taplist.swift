// Lists the event taps currently installed on this system.
//
// Used to confirm that InfinitePointer's drag-release tap is actually live —
// CGEvent.tapCreate fails silently (returns nil) when Accessibility has not
// been granted, so "the app launched" is not evidence that the tap exists.
//
//   swiftc -O spike/taplist.swift -o spike/taplist && ./spike/taplist

import CoreGraphics
import AppKit
import Foundation

var count: UInt32 = 0
guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else {
    print("no event taps")
    exit(0)
}

var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
guard CGGetEventTapList(count, &taps, &count) == .success else {
    print("could not read tap list")
    exit(1)
}

func name(of pid: pid_t) -> String {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return "pid \(pid)" }
    return app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)"
}

func maskDescription(_ mask: UInt64) -> String {
    let known: [(CGEventType, String)] = [
        (.leftMouseDown, "leftMouseDown"),
        (.leftMouseUp, "leftMouseUp"),
        (.leftMouseDragged, "leftMouseDragged"),
        (.rightMouseDown, "rightMouseDown"),
        (.mouseMoved, "mouseMoved"),
        (.keyDown, "keyDown"),
        (.scrollWheel, "scrollWheel"),
    ]
    let hits = known.filter { mask & (1 << $0.0.rawValue) != 0 }.map(\.1)
    return hits.isEmpty ? String(format: "0x%llx", mask) : hits.joined(separator: ", ")
}

for tap in taps.prefix(Int(count)) {
    print("""
    \(name(of: pid_t(tap.tappingProcess)))
      enabled:  \(tap.enabled)
      point:    \(tap.tapPoint.rawValue)
      events:   \(maskDescription(tap.eventsOfInterest))
      latency:  avg \(tap.avgUsecLatency) µs / max \(tap.maxUsecLatency) µs
    """)
}
