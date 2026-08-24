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
    }

    private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: [
            Key.enabled: true,
            Key.speed: Speed.normal.rawValue,
            Key.edge: EdgeSensitivity.normal.rawValue,
            Key.dragging: true,
        ])
    }

    /// Edge-drag continuation.
    var isEnabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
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
