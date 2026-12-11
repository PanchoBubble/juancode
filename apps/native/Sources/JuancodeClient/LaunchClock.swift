import Foundation

/// Launch timing: one log line per boot step, so a slow launch says which step was
/// slow. Grep the log for `juancode: launch`.
public enum LaunchClock {
    /// When the clock was first read, which is the start of `App.init`.
    public static let start = ContinuousClock.now

    /// Run `body`, logging how long it took and when it ended relative to `start`.
    @discardableResult
    public static func step<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        _ = start
        let began = ContinuousClock.now
        let result = try body()
        log(name, took: ContinuousClock.now - began)
        return result
    }

    /// Log the first window paint, once: the runloop turn after the root view first
    /// appears, which is after SwiftUI commits that frame.
    @MainActor
    public static func markFirstPaint() {
        guard !paintLogged else { return }
        paintLogged = true
        DispatchQueue.main.async { mark("first window paint") }
    }
    @MainActor private static var paintLogged = false

    /// Log a moment (no duration) relative to `start`.
    public static func mark(_ name: String) { log(name, took: nil) }

    private static func log(_ name: String, took: Duration?) {
        let at = ms(ContinuousClock.now - start)
        if let took {
            NSLog("juancode: launch \(name) \(ms(took))ms (at \(at)ms)")
        } else {
            NSLog("juancode: launch \(name) at \(at)ms")
        }
    }

    private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}
