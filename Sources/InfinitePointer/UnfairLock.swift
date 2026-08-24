import os

/// Minimal mutex around the handful of values shared between the multitouch
/// thread and the main run loop.
///
/// `os_unfair_lock` cannot be stored directly in a Swift property — the value
/// must not be copied, and Swift makes no such promise — so it lives in
/// manually allocated memory instead.
final class UnfairLock {

    private let storage: UnsafeMutablePointer<os_unfair_lock>

    init() {
        storage = .allocate(capacity: 1)
        storage.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    /// Uncontended in the common case: the writers are user gestures, the
    /// reader is a 125 Hz callback, and they rarely coincide.
    func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(storage)
        defer { os_unfair_lock_unlock(storage) }
        return body()
    }
}
