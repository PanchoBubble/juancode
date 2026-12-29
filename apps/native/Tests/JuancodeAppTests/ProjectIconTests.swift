import AppKit
import Testing
import JuancodeCore
@testable import JuancodeApp

@MainActor struct ProjectIconTests {
    @Test func rejectsOversizedImagesAndSymlinks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = url.appendingPathExtension("link")
        defer {
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.removeItem(at: url)
        }
        try png(width: 4097).write(to: url)
        #expect(throws: (any Error).self) { try ProjectIcons.thumbnail(url) }
        try png(width: 32).write(to: url)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: (any Error).self) { try ProjectIcons.thumbnail(link) }
    }

    private func png(width: Int) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    @Test func agentOutputIsValidatedBeforeReplacingTheProjectIcon() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let model = AppModel(core: core)
        let project = "/tmp/\(UUID().uuidString)"
        let key = ProjectIcons.key(project)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let icons = ProjectIcons()
        let old = Data("folder".utf8)
        UserDefaults.standard.set(old, forKey: key)
        for attempt in 1...2 {
            let task = Task { await icons.create(project: project, description: "", model: model) }
            defer { task.cancel() }
            for _ in 0..<100 where core.initialInputs.withLock({ $0.count }) < attempt { await Nap.ms(20) }
            let prompt = try #require(core.initialInputs.withLock { $0.last ?? nil })
            let path = try #require(prompt.split(separator: " ").first { $0.hasSuffix("/icon.png") })
            #expect(!path.hasPrefix(project))
            let url = URL(fileURLWithPath: String(path))
            let bytes = attempt == 1 ? Data("untrusted".utf8) : try png(width: 256)
            try bytes.write(to: url, options: .atomic)
            await task.value
            let saved = try #require(UserDefaults.standard.data(forKey: key))
            if attempt == 1 {
                #expect(saved == old)
                #expect(icons.errors[project] != nil)
            } else {
                #expect(NSBitmapImageRep(data: saved)?.pixelsWide == 128)
                #expect(icons.errors[project] == nil)
            }
            #expect(!icons.creating.contains(project))
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }
}
