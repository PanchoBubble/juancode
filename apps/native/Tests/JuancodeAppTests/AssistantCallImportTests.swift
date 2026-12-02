import Foundation
import Testing
@testable import JuancodeApp

@Suite @MainActor struct AssistantCallImportTests {
    @Test func reopensOnlyTheSelectedDocumentBookmark() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let selected = dir.appendingPathComponent("synthetic-notes.txt")
        try Data("Deliberately selected synthetic notes".utf8).write(to: selected)
        let bookmark = try selected.bookmarkData(options: .withSecurityScope,
            includingResourceValuesForKeys: nil, relativeTo: nil)
        var evidence = URLComponents(url: selected, resolvingAgainstBaseURL: false)!
        evidence.fragment = "L3"
        let resolved = try AssistantCallImport.resolveEvidence(evidence.url!, bookmark: bookmark)
        #expect(resolved.standardizedFileURL == selected.standardizedFileURL)
        for rejected in [dir.appendingPathComponent("unselected.txt"),
                         URL(string: "https://example.com/synthetic")!,
                         URL(string: "file://remote/tmp/synthetic.txt")!] {
            #expect(throws: (any Error).self) {
                try AssistantCallImport.resolveEvidence(rejected, bookmark: bookmark)
            }
        }
    }
}
