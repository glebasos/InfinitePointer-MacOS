import Foundation

/// UserDefaults-backed preferences. Deliberately tiny — there is no settings
/// window, everything is driven from the menu bar dropdown.
final class Settings {

    /// Raw values are stable across the rename that shifted every tier one step
    /// slower: what used to be Normal is now Fast, and a new slowest tier was
    /// added at the bottom. A stored `1` therefore keeps meaning "Normal" while
    /// now delivering a genuinely moderate speed.
    enum Speed: Int, CaseIterable {
        case slow = 0, normal = 1, fast = 2, extreme = 3

        var title: String {
            switch self {
            case .slow: return "Slow"
            case .normal: return "Normal"
            case .fast: return "Fast"
            case .extreme: return "Extreme"
            }
        }
        /// Points per second at maximum edge penetration.
        var maxPointsPerSecond: Double {
            switch self {
            case .slow: return 350
            case .normal: return 600
            case .fast: return 1100
            case .extreme: return 1900
            }
        }
    }

    enum EdgeSensitivity: Int, CaseIterable {
        case narrow = 0, normal = 1, wide = 2

        var title: String {
            switch self {
            case .narrow: return "Narrow"
            case .normal: return "Normal"
            case .wide: return "Wide"
            }
        }
        /// Width of the trigger band, in normalized trackpad units.
        var margin: Float {
            switch self {
            case .narrow: return 0.04
            case .normal: return 0.06
            case .wide: return 0.10
            }
        }
    }

    private enum Key {
        /// Named before there was a second feature; still the edge-drag switch,
        /// and kept under the old key so existing installs stay as they were.
        static let enabled = "enabled"
        static let speed = "speed"
        static let edge = "edgeSensitivity"
        static let dragging = "handlesDragging"
        static let dragWindow = "dragWindow"
    }

    private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.speed: Speed.normal.rawValue,
            Key.edge: EdgeSensitivity.normal.rawValue,
            Key.dragging: true,
            Key.dragWindow: 0.25,
        ])
    }

    /// Edge-drag continuation.
    var isEnabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// How long after a tap a fresh contact may still turn into a drag.
    ///
    /// The one number worth exposing. Too generous and an ordinary click
    /// followed by moving the pointer becomes an accidental drag — which is
    /// most obvious in text and terminals, where a stray drag selects
    /// something. Too tight and the gesture stops answering.
    ///
    /// Clamped on the way in and out, so a hand-edited defaults value cannot
    /// leave the gesture impossible to perform or impossible to avoid.
    var dragWindow: Double {
        get { Settings.clampDragWindow(defaults.double(forKey: Key.dragWindow)) }
        set { defaults.set(Settings.clampDragWindow(newValue), forKey: Key.dragWindow) }
    }

    static let dragWindowRange: ClosedRange<Double> = 0.08...0.50

    private static func clampDragWindow(_ value: Double) -> Double {
        guard value > 0 else { return 0.25 }
        return min(max(value, dragWindowRange.lowerBound), dragWindowRange.upperBound)
    }

    /// Recognise the drag gesture in the app rather than letting macOS do it.
    /// Only has an effect while the system's own dragging is switched off.
    var handlesDragging: Bool {
        get { defaults.bool(forKey: Key.dragging) }
        set { defaults.set(newValue, forKey: Key.dragging) }
    }

    var speed: Speed {
        get { Speed(rawValue: defaults.integer(forKey: Key.speed)) ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: Key.speed) }
    }

    var edgeSensitivity: EdgeSensitivity {
        get { EdgeSensitivity(rawValue: defaults.integer(forKey: Key.edge)) ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: Key.edge) }
    }
}
