import XCTest
@testable import JuancodeCore

/// Ported 1:1 from `apps/server/src/recoverSession.test.ts`. Each case writes fake
/// transcript files into a temp dir and points `recoverCliSessionId` at it via the
/// `claudeProjects` root override (the same seam the TS tests use).
final class RecoverSessionTests: XCTestCase {
    // A fresh temp root per test class, cleaned up in tearDown (mirrors mkdtemp + afterAll).
    private var tmp: String!

    private let CWD = "/Users/someone/project"
    private let OTHER = "/Users/someone/other"
    // a session's createdAt — `Date.parse("2026-06-23T12:00:00.000Z")`.
    private let T0 = RecoverSessionTests.isoMs("2026-06-23T12:00:00.000Z")

    override func setUpWithError() throws {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-recover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        tmp = dir
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: tmp)
    }

    // MARK: - Fixture helpers (mirror the TS `jsonl`/`encode`/`claudeRoot`/`recover`)

    /// Parse an ISO string to ms since epoch (test-local `Date.parse`).
    private static func isoMs(_ s: String) -> Int {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return Int(f.date(from: s)!.timeIntervalSince1970 * 1000)
    }

    /// `new Date(ms).toISOString()` — UTC, millisecond precision, trailing `Z`.
    private func iso(_ ms: Int) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private func jsonl(_ records: [[String: Any]]) -> String {
        records
            .map { String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }
            .joined(separator: "\n") + "\n"
    }

    /// Encode a cwd the way Claude names its project dirs (path separators → dashes).
    private func encode(_ cwd: String) -> String {
        cwd.replacingOccurrences(of: "[/.]", with: "-", options: .regularExpression)
    }

    /// Build a Claude projects root containing one transcript per entry, each a
    /// `<root>/<encoded-cwd>/<id>.jsonl` whose first record carries the cwd + start.
    private func claudeRoot(_ name: String, _ transcripts: [(id: String, cwd: String, startMs: Int)]) -> String {
        let root = (tmp as NSString).appendingPathComponent(name)
        for t in transcripts {
            let dir = (root as NSString).appendingPathComponent(encode(t.cwd))
            try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let body = jsonl([
                ["type": "mode"], // no cwd/timestamp — must be skipped
                ["type": "user", "cwd": t.cwd, "timestamp": iso(t.startMs), "message": "hi"],
            ])
            let file = (dir as NSString).appendingPathComponent("\(t.id).jsonl")
            try! body.write(toFile: file, atomically: true, encoding: .utf8)
        }
        return root
    }

    private func recover(_ root: String, excludeIds: [String] = [], createdAt: Int? = nil) async -> String? {
        await recoverCliSessionId(
            .claude,
            cwd: CWD,
            createdAtMs: createdAt ?? T0,
            excludeIds: Set(excludeIds),
            roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)
        )
    }

    // MARK: - Tests

    func testPicksTranscriptClosestAfterCreation() async {
        let root = claudeRoot("near", [
            (id: "near", cwd: CWD, startMs: T0 + 30_000),
            (id: "later", cwd: CWD, startMs: T0 + 9 * 60_000),
        ])
        let got = await recover(root)
        XCTAssertEqual(got, "near")
    }

    func testSkipsIdsAlreadyClaimedByAnotherSession() async {
        let root = claudeRoot("excluded", [
            (id: "near", cwd: CWD, startMs: T0 + 30_000),
            (id: "later", cwd: CWD, startMs: T0 + 9 * 60_000),
        ])
        let got = await recover(root, excludeIds: ["near"])
        XCTAssertEqual(got, "later")
    }

    func testIgnoresTranscriptsFromADifferentWorkingDirectory() async {
        let root = claudeRoot("other-cwd", [(id: "elsewhere", cwd: OTHER, startMs: T0 + 30_000)])
        let got = await recover(root)
        XCTAssertNil(got)
    }

    func testRejectsMatchTooFarAfterCreation() async {
        let root = claudeRoot("too-late", [(id: "stale", cwd: CWD, startMs: T0 + 20 * 60_000)])
        let got = await recover(root)
        XCTAssertNil(got)
    }

    func testRejectsTranscriptThatBeganBeforeCreation() async {
        let root = claudeRoot("too-early", [(id: "prior", cwd: CWD, startMs: T0 - 60_000)])
        let got = await recover(root)
        XCTAssertNil(got)
    }

    func testReturnsNullWhenProjectsRootHasNothingForThisCwd() async {
        let root = claudeRoot("empty", [(id: "x", cwd: OTHER, startMs: T0)])
        let got = await recover(root)
        XCTAssertNil(got)
    }

    // MARK: - claudeConversationExists

    private func exists(_ root: String, _ id: String, cwd: String? = nil) -> Bool {
        claudeConversationExists(
            cliSessionId: id, cwd: cwd ?? CWD,
            roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)
        )
    }

    func testConversationExistsWhenTranscriptPresentForCwd() {
        let root = claudeRoot("present", [(id: "abc", cwd: CWD, startMs: T0)])
        XCTAssertTrue(exists(root, "abc"))
    }

    func testConversationMissingWhenNoTurnEverWritten() {
        // The doomed-resume case: a session id with no transcript on disk (booted
        // but never completed a turn).
        let root = claudeRoot("present", [(id: "abc", cwd: CWD, startMs: T0)])
        XCTAssertFalse(exists(root, "never-had-a-turn"))
    }

    func testConversationMissingWhenTranscriptIsForADifferentCwd() {
        let root = claudeRoot("other-cwd", [(id: "abc", cwd: OTHER, startMs: T0)])
        XCTAssertFalse(exists(root, "abc"))
    }

    func testConversationMissingWhenEncodedDirAbsentDoesNotScanOtherProjectDirs() throws {
        // Pinned id with no encoded dir for CWD: must return false without listing
        // other project dirs (a decoy dir holding a transcript with matching id+cwd
        // would return true if we fell back to scanning all project dirs).
        let root = (tmp as NSString).appendingPathComponent("no-encoded-dir")
        let decoyDir = (root as NSString).appendingPathComponent("decoy-other-project")
        try FileManager.default.createDirectory(atPath: decoyDir, withIntermediateDirectories: true)
        let body = jsonl([
            ["type": "user", "cwd": CWD, "timestamp": iso(T0), "message": "hi"],
        ])
        let decoyFile = (decoyDir as NSString).appendingPathComponent("pinned-id.jsonl")
        try body.write(toFile: decoyFile, atomically: true, encoding: .utf8)

        XCTAssertFalse(exists(root, "pinned-id"))
        let m = meta(provider: .claude, cliSessionId: "pinned-id")
        XCTAssertTrue(resumeNeedsFreshStart(m, roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)))
    }

    func testConversationMissingWhenHeaderCwdMismatchesInsideEncodedDir() throws {
        // Direct stat still validates the in-file cwd (recovery semantics).
        let root = (tmp as NSString).appendingPathComponent("cwd-mismatch")
        let dir = (root as NSString).appendingPathComponent(encode(CWD))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let body = jsonl([
            ["type": "user", "cwd": OTHER, "timestamp": iso(T0), "message": "hi"],
        ])
        try body.write(
            toFile: (dir as NSString).appendingPathComponent("abc.jsonl"),
            atomically: true, encoding: .utf8
        )
        XCTAssertFalse(exists(root, "abc"))
    }

    func testClaudeHeaderStreamsWithoutReadingWholeFile() throws {
        // Header on line 2 followed by >1 MB containing invalid UTF-8 bytes past the
        // first chunk: a whole-file UTF-8 decode would fail, while bounded streaming
        // stops as soon as the header record is found.
        let root = (tmp as NSString).appendingPathComponent("large-file")
        let dir = (root as NSString).appendingPathComponent(encode(CWD))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var data = Data(jsonl([
            ["type": "mode"],
            ["type": "user", "cwd": CWD, "timestamp": iso(T0), "message": "hi"],
        ]).utf8)
        data.append(Data(repeating: 0x61, count: 16 * 1024))
        data.append(Data([0xFF, 0xFE, 0x0A]))
        data.append(Data(repeating: 0x62, count: 1024 * 1024))
        let file = (dir as NSString).appendingPathComponent("big.jsonl")
        try data.write(to: URL(fileURLWithPath: file))

        XCTAssertTrue(exists(root, "big"))
    }

    // MARK: - resumeNeedsFreshStart

    private func meta(provider: ProviderId, cliSessionId: String?) -> SessionMeta {
        SessionMeta(
            id: "m-1", provider: provider, cwd: CWD, title: "test", status: .exited,
            exitCode: 0, createdAt: T0, updatedAt: T0,
            cliSessionId: cliSessionId, skipPermissions: false,
            worktreePath: nil, usage: nil
        )
    }

    func testNeedsFreshStartWhenPinnedIdHasNoTranscript() {
        let root = claudeRoot("fresh-needed", [(id: "abc", cwd: CWD, startMs: T0)])
        let m = meta(provider: .claude, cliSessionId: "never-had-a-turn")
        XCTAssertTrue(resumeNeedsFreshStart(m, roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)))
    }

    func testNoFreshStartWhenTranscriptExists() {
        let root = claudeRoot("resumable", [(id: "abc", cwd: CWD, startMs: T0)])
        let m = meta(provider: .claude, cliSessionId: "abc")
        XCTAssertFalse(resumeNeedsFreshStart(m, roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)))
    }

    func testNoFreshStartWithoutAPinnedId() {
        // Nil id is the `.unresumable` path, not the fresh-start one.
        let root = claudeRoot("no-id", [])
        let m = meta(provider: .claude, cliSessionId: nil)
        XCTAssertFalse(resumeNeedsFreshStart(m, roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)))
    }

    func testNoFreshStartForDiscoveredIdProviders() {
        // Codex ids are discovered from transcripts that exist, so never doomed.
        let root = claudeRoot("codex", [])
        let m = meta(provider: .codex, cliSessionId: "rollout-1")
        XCTAssertFalse(resumeNeedsFreshStart(m, roots: RecoverRoots(claudeProjects: root, opencodeDb: NO_OPENCODE_DB)))
    }

    // MARK: - Cursor recovery

    private func writeCursorChat(_ root: String, ws: String, id: String, body: String) {
        let dir = ((root as NSString).appendingPathComponent(ws) as NSString).appendingPathComponent(id)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: (dir as NSString).appendingPathComponent("meta.json"),
            contents: Data(body.utf8)
        )
    }

    func testRecoversCursorChatByCwdAndTimeSkippingSubagentsAndExcluded() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("juancode-recover-cursor-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }

        writeCursorChat(root, ws: "ws1", id: "subagent-chat",
                        body: #"{"schemaVersion":1,"createdAtMs":\#(T0 + 100),"isSubagent":true,"cwd":"\#(CWD)"}"#)
        writeCursorChat(root, ws: "ws1", id: "claimed-chat",
                        body: #"{"schemaVersion":1,"createdAtMs":\#(T0 + 200),"hasConversation":true,"cwd":"\#(CWD)"}"#)
        writeCursorChat(root, ws: "ws1", id: "our-chat",
                        body: #"{"schemaVersion":1,"createdAtMs":\#(T0 + 900),"hasConversation":false,"cwd":"\#(CWD)"}"#)
        writeCursorChat(root, ws: "ws2", id: "other-cwd",
                        body: #"{"schemaVersion":1,"createdAtMs":\#(T0 + 50),"hasConversation":true,"cwd":"\#(OTHER)"}"#)

        let roots = RecoverRoots(opencodeDb: NO_OPENCODE_DB, cursorChats: root)
        let first = await recoverCliSessionId(.cursor, cwd: CWD, createdAtMs: T0, excludeIds: [], roots: roots)
        XCTAssertEqual(first, "claimed-chat")

        let second = await recoverCliSessionId(.cursor, cwd: CWD, createdAtMs: T0, excludeIds: ["claimed-chat"], roots: roots)
        XCTAssertEqual(second, "our-chat")
    }
}
