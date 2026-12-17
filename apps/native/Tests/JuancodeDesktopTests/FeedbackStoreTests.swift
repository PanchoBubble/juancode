import Foundation
import Testing
import JuancodeCore
@testable import JuancodeDesktop

@Suite struct FeedbackStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("juancode-feedback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func roundTripPersistenceAndManagedAttachmentCleanup() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FeedbackStore(dataDir: dir.path)
        #expect(try store.load().isEmpty)

        let pasted = try store.savePastedImage(Data([0x89, 0x50, 0x4E, 0x47]))
        let external = dir.appendingPathComponent("user-file.png")
        try Data([0x01]).write(to: external)

        let item = FeedbackItem(
            id: "fb-1",
            text: "Sidebar flickers when switching chains",
            attachments: [pasted.path, external.path],
            createdAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        try store.save([item])

        let loaded = try FeedbackStore(dataDir: dir.path).load()
        #expect(loaded == [item])
        #expect(loaded.first?.isPending == true)

        store.removeManagedAttachments(for: item)
        #expect(!FileManager.default.fileExists(atPath: pasted.path))
        #expect(FileManager.default.fileExists(atPath: external.path))
    }

    @Test func corruptFileThrowsWithoutOverwriting() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FeedbackStore(dataDir: dir.path)
        let bad = Data("not json".utf8)
        try bad.write(to: store.fileURL)

        #expect(throws: (any Error).self) { try store.load() }
        #expect(try Data(contentsOf: store.fileURL) == bad)
    }

    @Test func markDispatchedLeavesNewerPendingItemsUntouched() {
        var items = [
            FeedbackItem(id: "a", text: "First"),
            FeedbackItem(id: "b", text: "Second"),
            FeedbackItem(id: "c", text: "Filed mid-dispatch"),
        ]
        let now = Date(timeIntervalSince1970: 1_760_000_123)
        FeedbackStore.markDispatched(["a", "b"], sessionId: "sess-o1", at: now, in: &items)

        #expect(items[0].dispatchedAt == now)
        #expect(items[0].dispatchedSessionId == "sess-o1")
        #expect(items[0].isPending == false)
        #expect(items[1].isPending == false)
        #expect(items[2].isPending == true)
        #expect(items[2].dispatchedSessionId == nil)
    }

    @Test func projectPathPrecedenceAndMarkerDetection() {
        let dirs: Set<String> = ["/override", "/env", "/stamp"]
        let files: Set<String> = ["/repos/juancode/apps/native/Package.swift", "/cwd/apps/native/Package.swift"]

        #expect(FeedbackDispatch.resolveProjectPath(
            override: "/override", envRoot: "/env", stampRoot: "/stamp",
            knownRoots: ["/repos/other", "/repos/juancode"], cwd: "/cwd",
            isDirectory: { dirs.contains($0) }, fileExists: { files.contains($0) }
        ) == "/override")

        #expect(FeedbackDispatch.resolveProjectPath(
            override: "/missing", envRoot: "/env", stampRoot: "/stamp",
            knownRoots: [], cwd: "/cwd",
            isDirectory: { dirs.contains($0) }, fileExists: { files.contains($0) }
        ) == "/env")

        #expect(FeedbackDispatch.resolveProjectPath(
            override: nil, envRoot: nil, stampRoot: "/stamp",
            knownRoots: [], cwd: "/cwd",
            isDirectory: { dirs.contains($0) }, fileExists: { files.contains($0) }
        ) == "/stamp")

        #expect(FeedbackDispatch.resolveProjectPath(
            override: nil, envRoot: nil, stampRoot: nil,
            knownRoots: ["/repos/other", "/repos/juancode"], cwd: "/cwd",
            isDirectory: { _ in false }, fileExists: { files.contains($0) }
        ) == "/repos/juancode")

        #expect(FeedbackDispatch.resolveProjectPath(
            override: nil, envRoot: nil, stampRoot: nil,
            knownRoots: ["/repos/other"], cwd: "/cwd",
            isDirectory: { _ in false }, fileExists: { files.contains($0) }
        ) == "/cwd")

        #expect(FeedbackDispatch.resolveProjectPath(
            override: nil, envRoot: nil, stampRoot: nil,
            knownRoots: ["/repos/other"], cwd: "/somewhere-else",
            isDirectory: { _ in false }, fileExists: { files.contains($0) }
        ) == nil)
    }

    @Test func orchestratorDispatchBodyIncludesChronologicalItemsAttachmentsAndRole() {
        let later = FeedbackItem(
            id: "2", text: "Add keyboard shortcut", attachments: ["/tmp/shot.png"],
            createdAt: Date(timeIntervalSince1970: 1_760_000_200)
        )
        let earlier = FeedbackItem(
            id: "1", text: "Fix bottom-right overlap",
            createdAt: Date(timeIntervalSince1970: 1_760_000_100)
        )

        let body = FeedbackDispatch.requestBody(
            project: "/repos/juancode", provider: .codex,
            items: [later, earlier], idempotencyKey: "key-1"
        )
        #expect(body["project"] as? String == "/repos/juancode")
        #expect(body["provider"] as? String == "codex")
        #expect(body["role"] as? String == "orchestrator")
        #expect(body["idempotencyKey"] as? String == "key-1")

        let prompt = body["prompt"] as? String ?? ""
        #expect(prompt.contains("/o"))
        #expect(prompt.contains("/tmp/shot.png"))
        let firstRange = prompt.range(of: "1. [")
        let secondRange = prompt.range(of: "2. [")
        #expect(firstRange != nil && secondRange != nil)
        #expect(prompt.contains("Fix bottom-right overlap"))
        #expect(prompt.contains("Add keyboard shortcut"))
        if let r1 = prompt.range(of: "Fix bottom-right overlap"),
           let r2 = prompt.range(of: "Add keyboard shortcut") {
            #expect(r1.lowerBound < r2.lowerBound)
        }
    }
}
