import Foundation

/// The external tool doing the work right now, so it can be paused.
///
/// One box rather than a handle threaded through every service. The app runs
/// exactly one job at a time by design — two HandBrake passes over the same
/// NAS share fight for the same spindle and finish slower than doing them in
/// order — so "the running tool" is a single answer, and making every service
/// publish a Process it already owns is cheaper than plumbing a controller
/// down to each one.
///
/// Cancel does NOT come through here. `Task.cancel()` already reaches the
/// services' own cancellation handlers, which know how to stop gracefully —
/// HandBrake gets SIGINT so it finishes muxing and leaves a playable file.
/// Pause has no such path: there is nothing to ask, only a signal to send.
enum RunningTool {
    private static let lock = NSLock()
    private static var current: Process?
    private static var paused = false

    /// Called by a service around its own `process.run()`. Passing nil on the
    /// way out matters: a stale Process would let Pause signal a pid the
    /// system has since handed to somebody else.
    static func adopt(_ process: Process?) {
        lock.lock()
        current = process
        if process == nil { paused = false }
        lock.unlock()
    }

    static var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused && current?.isRunning == true
    }

    static var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return current?.isRunning == true
    }

    /// SIGSTOP. The process keeps its memory, its open files and its place in
    /// the encode — this is a real pause, not a stop that has to start over.
    @discardableResult
    static func pause() -> Bool { signal(SIGSTOP, setting: true) }

    /// SIGCONT, and it picks up exactly where it stopped.
    @discardableResult
    static func resume() -> Bool { signal(SIGCONT, setting: false) }

    private static func signal(_ code: Int32, setting newValue: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let process = current, process.isRunning else { return false }
        // The whole group: HandBrakeCLI and makemkvcon are the leaf here, but
        // a service that wraps its tool in a shell would otherwise leave the
        // real worker running while the wrapper sat stopped.
        let pid = process.processIdentifier
        guard pid > 0 else { return false }
        let sent = kill(pid, code)
        if sent == 0 { paused = newValue }
        return sent == 0
    }
}
