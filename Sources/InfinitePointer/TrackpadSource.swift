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
final class TrackpadSource {

    typealias Observer = ([Touch], Double) -> Void

    struct Token: Equatable {
        fileprivate let id: Int
    }

    private let bridge: MultitouchBridge
    private let lock = UnfairLock()
    private var observers: [(id: Int, body: Observer)] = []
    private var nextID = 0
    /// The device whose frames are being passed on, while one has a touch
    /// sequence in progress.
    private var owner: Int?
    private var ownerLastFrame: UInt64 = 0

    /// How long the owner may go quiet mid-sequence before another device can
    /// take over. Frames arrive every 8 ms while a finger is down, so this is
    /// only ever reached by a device that has gone away without reporting clear.
    private static let ownerTimeoutNanos: UInt64 = 250_000_000

    /// Runs once per frame, after every observer has seen it. For work that has
    /// to happen when all of them have had their say — posting the single drag
    /// event they have jointly decided on. Set once, before starting.
    var afterFrame: (() -> Void)?

    /// Physical width ÷ height of the pad. Only meaningful once started.
    var surfaceAspect: Double { bridge.surfaceAspect }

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
        if !bridge.isRunning { bridge.start() }
        return Token(id: id)
    }

    func unsubscribe(_ token: Token) {
        let nowIdle = lock.locked { () -> Bool in
            observers.removeAll { $0.id == token.id }
            return observers.isEmpty
        }
        if nowIdle { bridge.stop() }
    }

    /// Multitouch callbacks die silently across sleep and device changes.
    func restart() {
        let idle = lock.locked { observers.isEmpty }
        guard !idle else { return }
        bridge.restart()
        lock.locked { owner = nil }
    }

    /// Runs on the multitouch thread. The array copy is a retain, not an
    /// allocation, and the lock is only ever contended by a menu click.
    private func dispatch(from device: Int, _ touches: [Touch], _ timestamp: Double) {
        let now = DispatchTime.now().uptimeNanoseconds
        var snapshot: [(id: Int, body: Observer)] = []
        var handOver = false
        let deliver = lock.locked { () -> Bool in
            let verdict = claim(device, isClear: touches.isEmpty, now: now)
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

    private enum Verdict { case drop, deliver, handOver }

    /// Decides whether a frame from `device` speaks for the pad. Call with
    /// the lock held.
    private func claim(_ device: Int, isClear: Bool, now: UInt64) -> Verdict {
        var handOver = false
        if let current = owner, current != device {
            guard now &- ownerLastFrame > TrackpadSource.ownerTimeoutNanos else { return .drop }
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
