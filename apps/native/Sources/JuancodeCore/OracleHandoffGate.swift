import Foundation

/// When text handed to the Oracle's terminal may be typed (juancode-6jy2: a brief hand-off
/// typed into a just-spawned CLI that was still booting and dropped it).
///
/// A booting CLI reads `idle` (the detector only enters busy on a working footer), so the
/// activity alone cannot say "ready". Ready is: a pty is up, no turn is running, the session
/// is past its boot window, and the screen has been quiet since.
public enum OracleHandoffGate {
    /// A session younger than this may still be loading MCP servers / its input box.
    public static let bootGraceMs = 6_000
    /// Output silence that reads as "the input box is drawn and waiting".
    public static let quietMs = 1_500

    public static func isReady(
        isRunning: Bool, activity: SessionActivity,
        createdAtMs: Int, lastOutputMs: Int?, nowMs: Int
    ) -> Bool {
        guard isRunning, activity != .busy else { return false }
        guard nowMs - createdAtMs >= bootGraceMs else { return false }
        if let lastOutputMs, nowMs - lastOutputMs < quietMs { return false }
        return true
    }
}
