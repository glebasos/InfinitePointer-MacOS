import os

/// Timeline logging for the drag path.
///
/// `Logger.debug` costs essentially nothing until something is actually
/// streaming it, so this stays compiled in rather than hiding behind a build
/// flag: there is no setting to remember and no file to clean up, and when the
/// behaviour needs explaining the answer is one command away.
///
///     log stream --predicate 'subsystem == "com.gleb.infinitepointer"' --style compact
///
/// It runs inside the app, which means it sees what a spike tool cannot: a
/// listen-only event tap needs Input Monitoring, whereas the app's own active
/// tap runs on the Accessibility grant it already has.
enum Trace {
    static let drag = Logger(subsystem: "com.gleb.infinitepointer", category: "drag")
}
