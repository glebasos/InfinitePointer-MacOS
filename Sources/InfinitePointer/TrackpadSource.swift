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
        MultitouchBridge.frameHandler = { [weak self] touches, timestamp in
            self?.dispatch(touches, timestamp)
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
    }

    /// Runs on the multitouch thread. The array copy is a retain, not an
    /// allocation, and the lock is only ever contended by a menu click.
    private func dispatch(_ touches: [Touch], _ timestamp: Double) {
        let snapshot = lock.locked { observers }
        for observer in snapshot {
            observer.body(touches, timestamp)
        }
        afterFrame?()
    }
}
