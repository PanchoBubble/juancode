import Testing
import Foundation

/// The app aborts in swift_task_dealloc whenever its own specialization of
/// `Task.sleep(for:)` runs (see Nap.swift). Six call sites crept back after the
/// first fix, so this fails the build's tests instead of the app at runtime.
@Suite struct NoTaskSleepForTests {
    @Test func sourcesSleepThroughNap() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let banned = try Regex(#"(Task\.sleep|\.sleep)\((for|until):"#)
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (i, line) in lines.enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && line.contains(banned) {
                offenders.append("\(url.lastPathComponent):\(i + 1)")
            }
        }
        #expect(offenders.isEmpty, "use Nap.duration / Nap.ms instead of Task.sleep(for:): \(offenders)")
    }
}
