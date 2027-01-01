import CoreGraphics

/// What the engines need from the trackpad and from the pointer, and no more.
///
/// The gesture rules are the part of this app most easily broken and hardest to
/// check by hand, and with the real hardware and the real pointer behind them
/// they could only be checked by hand. These two let a test play frames in and
/// read the decisions out, without opening a device or posting an event.
protocol FrameSource: AnyObject {
    /// Width ÷ height of the pad the current touch sequence is on.
    var surfaceAspect: Double { get }
    func subscribe(_ observer: @escaping TrackpadSource.Observer) -> TrackpadSource.Token
    func unsubscribe(_ token: TrackpadSource.Token)
}

protocol DragOutput: AnyObject {
    func panBy(dx: Double, dy: Double)
    func pressDrag() -> Bool
    func releaseDrag() -> Bool
    func abandonDrag()
}

/// Whether the left button is down, whoever is holding it. Needs no event tap
/// and no Input Monitoring permission.
func leftButtonIsDown() -> Bool {
    CGEventSource.buttonState(.combinedSessionState, button: .left)
}
