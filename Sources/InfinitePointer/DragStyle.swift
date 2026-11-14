import Foundation

/// Which dragging gesture the trackpad is configured for, in
/// System Settings ▸ Accessibility ▸ Pointer Control ▸ Trackpad Options.
///
/// Read rather than assumed, because it says which recogniser is in charge.
/// Only `.unused` leaves the gesture free for this app to implement; every
/// other style means macOS is already watching for the same fingers, and two
/// recognisers on one gesture is worse than either alone. The `title` is what
/// the menu shows, so a feature that is switched on but standing down says why
/// instead of looking broken.
enum DragStyle: Equatable {
    /// Double-tap and drag; lifting ends the drag.
    case withoutDragLock
    /// Double-tap and drag; the drag survives the lift and a later tap ends it.
    case withDragLock
    /// Three fingers move the pointer as a drag; lifting ends it.
    case threeFingerDrag
    /// No dragging gesture at all — only a physical click-and-hold, which the
    /// hardware releases immediately and which therefore needs no help.
    case unused

    var title: String {
        switch self {
        case .withoutDragLock: return "Drag without Drag Lock"
        case .withDragLock:    return "Drag with Drag Lock"
        case .threeFingerDrag: return "Three Finger Drag"
        case .unused:          return "Trackpad dragging is off"
        }
    }

    /// Built-in trackpad first, external Magic Trackpad second. Both domains
    /// carry the same three keys, and a laptop with a paired trackpad has both.
    private static let domains = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad",
    ]

    /// Read live rather than cached at launch: the user can change this in
    /// System Settings while the app is running, and there is no notification
    /// for it. Called when the menu opens and at most once a second at the
    /// start of a touch, always on the main thread, so the cost is irrelevant.
    static func current() -> DragStyle {
        var dragging = false
        var dragLock = false
        var threeFinger = false

        for domain in domains {
            // The trackpad daemon writes these; without a synchronize we would
            // keep serving whatever was cached when this process first looked.
            // Once per domain, not once per key.
            CFPreferencesAppSynchronize(domain as CFString)
            dragging    = dragging    || flag("Dragging", in: domain)
            dragLock    = dragLock    || flag("DragLock", in: domain)
            threeFinger = threeFinger || flag("TrackpadThreeFingerDrag", in: domain)
        }

        return style(dragging: dragging, dragLock: dragLock, threeFinger: threeFinger)
    }

    /// Split out from the preference read so the precedence can be exercised
    /// without a trackpad and without touching System Settings.
    ///
    /// Drag lock wins any contradiction. The System Settings control is a
    /// three-way choice so a combination should not arise, but a stale key left
    /// behind by an older macOS can produce one — and of the two ways to be
    /// wrong, declining to end a drag early is the recoverable one.
    static func style(dragging: Bool, dragLock: Bool, threeFinger: Bool) -> DragStyle {
        if dragLock { return .withDragLock }
        if threeFinger { return .threeFingerDrag }
        if dragging { return .withoutDragLock }
        return .unused
    }

    private static func flag(_ key: String, in domain: String) -> Bool {
        guard let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else {
            return false
        }
        return (value as? NSNumber)?.boolValue ?? false
    }
}
