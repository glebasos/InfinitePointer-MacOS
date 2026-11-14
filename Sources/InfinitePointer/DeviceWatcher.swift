import Foundation
import IOKit

/// Says when a multitouch device appears or goes away.
///
/// The multitouch framework only reports on the devices it was holding when it
/// was opened. A Magic Trackpad that connects later — very often the one on a
/// desktop Mac, since Bluetooth comes up after login items launch — is never
/// seen, and one that disconnects leaves nothing behind to say so. The I/O
/// registry does announce both, so this listens there and lets the app
/// re-enumerate.
///
/// Event-driven like everything else: an IOKit notification port on the main
/// run loop, nothing polled.
final class DeviceWatcher {

    /// Called on the main thread, once per device added or removed.
    var onChange: (() -> Void)?

    private var port: IONotificationPortRef?
    private var added: io_iterator_t = 0
    private var removed: io_iterator_t = 0

    init() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            guard let refcon else { return }
            let watcher = Unmanaged<DeviceWatcher>.fromOpaque(refcon).takeUnretainedValue()
            if DeviceWatcher.drain(iterator) { watcher.onChange?() }
        }

        // Each registration consumes its matching dictionary, hence two.
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification,
                                         IOServiceMatching("AppleMultitouchDevice"),
                                         callback, context, &added)
        IOServiceAddMatchingNotification(port, kIOTerminatedNotification,
                                         IOServiceMatching("AppleMultitouchDevice"),
                                         callback, context, &removed)
        // The iterators come back holding the devices already present, and
        // they only arm once emptied. Those are not changes, so no callback.
        DeviceWatcher.drain(added)
        DeviceWatcher.drain(removed)
    }

    deinit {
        if added != 0 { IOObjectRelease(added) }
        if removed != 0 { IOObjectRelease(removed) }
        if let port { IONotificationPortDestroy(port) }
    }

    /// Empties the iterator, which re-arms the notification. Returns whether
    /// it held anything.
    @discardableResult
    private static func drain(_ iterator: io_iterator_t) -> Bool {
        var any = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            IOObjectRelease(service)
            any = true
        }
        return any
    }
}
