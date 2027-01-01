import Foundation

/// One trackpad stream, several listeners.
///
/// The multitouch framework delivers frames through a single process-wide C
/// callback, so two features that both want finger data cannot each register
/// their own. This owns the bridge and fans every frame out, which also means
/// device lifecycle lives in exactly one place: the hardware is opened when the
/// first listener arrives and closed when the last one leaves, so an app with
/// both features switched off really does hold nothing open.
///
/// It is also where several devices become one stream. Only one of them speaks
/// for the pad at a time: whichever started a touch sequence first, until it
/// reports clear. Without that, an empty frame from an idle second device would
/// read as the trackpad clearing — ending a drag mid-gesture — and the two
/// devices' contact IDs would be mixed up with each other.
///
/// Only one instance may exist — the callback it installs is global.
final class TrackpadSource: FrameSource {

    typealias Observer = ([Touch], Double) -> Void

    struct Token: Equatable {
        let id: Int
    }

    private let bridge: MultitouchBridge
    private let lock = UnfairLock()
    private var observers: [(id: Int, body: Observer)] = []
    private var nextID = 0
    private var arbiter = DeviceArbiter()
    /// Copied from the bridge whenever the devices are opened, because the
    /// bridge belongs to the main thread and this is read on the frame thread.
    private var aspects: [Int: Double] = [:]

    /// Runs once per frame, after every observer has seen it. For work that has
    /// to happen when all of them have had their say — posting the single drag
    /// event they have jointly decided on. Set once, before starting.
    var afterFrame: (() -> Void)?

    /// Physical width ÷ height of the pad being touched.
    var surfaceAspect: Double {
        lock.locked { arbiter.owner.flatMap { aspects[$0] } }
            ?? MultitouchBridge.defaultSurfaceAspect
    }

    /// Whether any trackpad is open. False with listeners attached means there
    /// is none to open.
    var isRunning: Bool { bridge.isRunning }

    init?() {
        guard let bridge = MultitouchBridge() else { return nil }
        self.bridge = bridge
        MultitouchBridge.frameHandler = { [weak self] device, touches, timestamp in
            self?.dispatch(from: device, touches, timestamp)
        }
    }

    deinit {
        MultitouchBridge.frameHandler = nil
        bridge.stop()
    }

    @discardableResult
    func subscribe(_ observer: @escaping Observer) -> Token {
        let id = lock.locked { () -> Int in
            nextID += 1
            observers.append((id: nextID, body: observer))
            return nextID
        }
        if !bridge.isRunning { open() }
        return Token(id: id)
    }

    func unsubscribe(_ token: Token) {
        let nowIdle = lock.locked { () -> Bool in
            observers.removeAll { $0.id == token.id }
            return observers.isEmpty
        }
        if nowIdle { suspend() }
    }

    /// Multitouch callbacks die silently across sleep and device changes.
    func restart() {
        let idle = lock.locked { observers.isEmpty }
        guard !idle else { return }
        suspend()
        open()
    }

    /// Close the devices but keep the listeners, until the next `restart()`.
    func suspend() {
        bridge.stop()
        // After the devices are closed, before any are opened: a new device must
        // not find the stream still held by one that is gone.
        lock.locked { arbiter = DeviceArbiter() }
    }

    private func open() {
        bridge.start()
        let aspects = bridge.surfaceAspects
        lock.locked { self.aspects = aspects }
    }

    /// Runs on the multitouch thread. The array copy is a retain, not an
    /// allocation, and the lock is only ever contended by a menu click.
    private func dispatch(from device: Int, _ touches: [Touch], _ timestamp: Double) {
        let now = DispatchTime.now().uptimeNanoseconds
        var snapshot: [(id: Int, body: Observer)] = []
        var handOver = false
        let deliver = lock.locked { () -> Bool in
            let verdict = arbiter.claim(device, isClear: touches.isEmpty, now: now)
            if verdict != .drop { snapshot = observers }
            handOver = verdict == .handOver
            return verdict != .drop
        }
        guard deliver else { return }

        if handOver {
            for observer in snapshot { observer.body([], timestamp) }
            afterFrame?()
            if touches.isEmpty { return }
        }
        for observer in snapshot {
            observer.body(touches, timestamp)
        }
        afterFrame?()
    }
}

/// Decides which device speaks for the pad. Not thread-safe; the source calls it
/// with its lock held.
struct DeviceArbiter {

    enum Verdict { case drop, deliver, handOver }

    /// The device whose frames are being passed on, while one has a touch
    /// sequence in progress.
    private(set) var owner: Int?
    private var ownerLastFrame: UInt64 = 0

    /// How long the owner may go quiet mid-sequence before another device can
    /// take over. Frames arrive every 8 ms while a finger is down, so this is
    /// only ever reached by a device that has gone away without reporting clear.
    static let ownerTimeoutNanos: UInt64 = 250_000_000

    mutating func claim(_ device: Int, isClear: Bool, now: UInt64) -> Verdict {
        var handOver = false
        if let current = owner, current != device {
            guard now &- ownerLastFrame > DeviceArbiter.ownerTimeoutNanos else { return .drop }
            // The owner vanished mid-sequence. Its listeners still think a
            // finger is down, so they are told the pad cleared first.
            owner = nil
            handOver = true
        }
        if owner == nil {
            // Clear from a device nobody was listening to: nothing to end.
            guard !isClear else { return handOver ? .handOver : .drop }
            owner = device
        }
        ownerLastFrame = now
        if isClear { owner = nil }
        return handOver ? .handOver : .deliver
    }
}
