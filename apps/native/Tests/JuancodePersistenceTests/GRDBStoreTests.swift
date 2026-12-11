import XCTest
@testable import JuancodePersistence
import JuancodeCore

final class GRDBStoreTests: XCTestCase {
    private var path: String!
    private var store: GRDBStore!

    override func setUpWithError() throws {
        let dir = NSTemporaryDirectory() as NSString
        path = dir.appendingPathComponent("juancode-test-\(UUID().uuidString).db")
        store = try GRDBStore(path: path)
    }

    override func tearDownWithError() throws {
        store = nil
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }

    private func meta(
        _ id: String = UUID().uuidString.lowercased(),
        title: String = "Claude · juancode",
        status: SessionStatus = .running,
        cliSessionId: String? = nil,
        createdAt: Int = nowMs(),
        usage: SessionUsage? = nil
    ) -> SessionMeta {
        SessionMeta(
            id: id, provider: .claude, cwd: "/tmp/work", title: title, status: status,
            exitCode: nil, createdAt: createdAt, updatedAt: createdAt,
            cliSessionId: cliSessionId, skipPermissions: false, worktreePath: nil, usage: usage
        )
    }

    /// The boot backfill (juancode-zzwl.8): the core's whole list becomes the mirror
    /// in one transaction, keeping rows a live handle holds and nothing else.
    func testReconcileMatchesTheCoreListAndKeepsLiveRows() {
        let same = meta("same"), stale = meta("stale", title: "old"), gone = meta("gone"),
            live = meta("live")
        for m in [same, stale, gone, live] { store.insert(m) }
        var fresh = stale
        fresh.title = "new"
        let added = meta("added")

        let first = store.reconcile([same, fresh, added, added], keep: ["live"])
        XCTAssertEqual(first.inserted, 1)
        XCTAssertEqual(first.updated, 1)
        XCTAssertEqual(first.dropped, 1)
        XCTAssertEqual(Set(store.list().map(\.id)), ["same", "stale", "added", "live"])
        XCTAssertEqual(store.get("stale")?.title, "new")

        let again = store.reconcile([same, fresh, added], keep: ["live"])
        XCTAssertEqual(again.inserted + again.updated + again.dropped, 0, "a steady state writes nothing")
    }

    /// Not a regression gate, a measurement: the per-row backfill this replaced against
    /// `reconcile`, on a store the size of the owner's (~3,000 rows).
    func testReconcileTimingAgainstPerRowWrites() {
        let rows = (0..<3_000).map { meta("r\($0)", createdAt: $0) }
        var changed = rows
        for i in changed.indices { changed[i].title = "changed \(i)" }
        for m in rows { store.insert(m) }

        let perRow = ContinuousClock().measure {
            for m in changed where store.get(m.id) != m { store.updateMeta(m) }
            _ = store.list()
        }
        let batched = ContinuousClock().measure { store.reconcile(rows, keep: []) }
        let steady = ContinuousClock().measure { store.reconcile(rows, keep: []) }
        print("reconcile timing, 3000 changed rows: per-row \(perRow), one transaction \(batched); unchanged \(steady)")
    }

    func testInsertAndGet() {
        let m = meta()
        store.insert(m)
        let got = store.get(m.id)
        XCTAssertEqual(got, m)
    }

    func testGetMissingReturnsNil() {
        XCTAssertNil(store.get("nope"))
    }

    /// The in-memory fallback used when the on-disk DB can't be opened (juancode-4zk)
    /// opens cleanly, runs migrations, and supports normal reads/writes for the
    /// session — it just doesn't persist across instances.
    func testInMemoryFallbackStoreWorks() throws {
        let mem = try GRDBStore(inMemory: true)
        let m = meta("mem-1")
        mem.insert(m)
        XCTAssertEqual(mem.get("mem-1"), m)
    }

    func testListOrdersNewestFirst() {
        let a = meta("a", createdAt: 1000)
        let b = meta("b", createdAt: 3000)
        let c = meta("c", createdAt: 2000)
        store.insert(a); store.insert(b); store.insert(c)
        XCTAssertEqual(store.list().map(\.id), ["b", "c", "a"])
    }

    /// The sidebar rebuild runs `list()` on the main actor, and every session row
    /// carries its scrollback inline — so a plan that opens the table walks each
    /// row's overflow chain to reach the meta columns stored after `scrollback`
    /// (measured: 329ms over 728 rows, the freeze when a new session appears).
    /// Only an index-only scan is fast, and adding a meta column without adding it
    /// to `idx_sessions_meta` silently loses that, so the plan itself is asserted.
    func testListUsesCoveringIndex() {
        store.insert(meta())
        let plan = store.queryPlan(GRDBStore.listSQL).joined(separator: " | ")
        XCTAssertTrue(plan.contains("COVERING INDEX idx_sessions_meta"),
                      "list() must scan idx_sessions_meta only; got: \(plan)")
    }

    func testUpdatePersistsScrollbackAndMeta() {
        var m = meta()
        store.insert(m)
        m.title = "renamed"
        m.status = .exited
        m.exitCode = 0
        let bytes: [UInt8] = Array("hello \u{1B}[31mworld\u{1B}[0m".utf8)
        store.update(m, scrollback: bytes)

        let got = store.get(m.id)
        XCTAssertEqual(got?.title, "renamed")
        XCTAssertEqual(got?.status, .exited)
        XCTAssertEqual(got?.exitCode, 0)
        XCTAssertEqual(store.getScrollback(m.id), bytes)
    }

    func testScrollbackGridRoundTripsAndIsUnknownUntilRecorded() {
        // The width the stored bytes were parsed at (juancode-r5cf). A row that never
        // reported one must read as UNKNOWN, not as a plausible-looking zero — a
        // reader that invents a width garbles exactly what this exists to prevent.
        let m = meta()
        store.insert(m)
        store.update(m, scrollback: Array("hello".utf8))
        XCTAssertNil(store.getScrollbackGrid(m.id))

        store.setScrollbackGrid(m.id, cols: 132, rows: 43)
        let got = store.getScrollbackGrid(m.id)
        XCTAssertEqual(got?.cols, 132)
        XCTAssertEqual(got?.rows, 43)

        // A nonsense grid is refused rather than overwriting a real one.
        store.setScrollbackGrid(m.id, cols: 0, rows: 0)
        XCTAssertEqual(store.getScrollbackGrid(m.id)?.cols, 132)
        XCTAssertNil(store.getScrollbackGrid("no-such-session"))
    }

    func testUsageRoundTrips() {
        let usage = SessionUsage(inputTokens: 10, outputTokens: 20, cacheReadTokens: 5,
                                 cacheWriteTokens: 1, totalTokens: 36, costUsd: 0.0123)
        var m = meta(usage: usage)
        store.insert(m)
        store.update(m, scrollback: [])
        XCTAssertEqual(store.get(m.id)?.usage, usage)
    }

    /// Context pressure rides in the same JSON blob as the tokens (juancode-lncw),
    /// so a relaunch reads back what the session was actually holding — and a row
    /// written before those fields existed still decodes, with them nil.
    func testContextPressureRoundTripsAndOlderRowsStillDecode() {
        let usage = SessionUsage(inputTokens: 10, outputTokens: 20, cacheReadTokens: 5,
                                 cacheWriteTokens: 1, totalTokens: 36, costUsd: 0.0123,
                                 contextTokens: 160_000, contextWindow: 200_000)
        var m = meta("ctx", usage: usage)
        store.insert(m)
        store.update(m, scrollback: [])
        let read = store.get(m.id)?.usage
        XCTAssertEqual(read, usage)
        XCTAssertEqual(read?.contextPercent, 80)

        let legacy = meta("legacy", usage: SessionUsage(
            inputTokens: 1, outputTokens: 1, cacheReadTokens: 0,
            cacheWriteTokens: 0, totalTokens: 2, costUsd: nil))
        store.insert(legacy)
        store.update(legacy, scrollback: [])
        XCTAssertNil(store.get(legacy.id)?.usage?.contextTokens)
        XCTAssertNil(store.get(legacy.id)?.usage?.contextWindow)
    }

    func testDispatchIdRoundTrips() {
        // Dispatch correlation survives insert, meta update, and re-read; sessions
        // without one stay nil (interactive creates).
        var m = meta("dispatched")
        m.dispatchId = "d-42"
        m.parentSessionId = "dispatcher"
        store.insert(m)
        XCTAssertEqual(store.get("dispatched")?.dispatchId, "d-42")
        m.title = "renamed"
        store.updateMeta(m)
        XCTAssertEqual(store.get("dispatched")?.dispatchId, "d-42")
        // The chain graph's "dispatched" edge for a session that is no longer live.
        XCTAssertEqual(store.get("dispatched")?.parentSessionId, "dispatcher")
        XCTAssertEqual(store.list().first { $0.id == "dispatched" }?.parentSessionId, "dispatcher")

        store.insert(meta("interactive"))
        XCTAssertNil(store.get("interactive")?.dispatchId)
    }

    func testSetCliSessionIdAndUsedIds() {
        let m = meta()
        store.insert(m)
        XCTAssertTrue(store.usedCliSessionIds().isEmpty)
        store.setCliSessionId(m.id, cliSessionId: "cli-123")
        XCTAssertEqual(store.get(m.id)?.cliSessionId, "cli-123")
        XCTAssertEqual(store.usedCliSessionIds(), ["cli-123"])
    }

    func testDeleteCascadesCommentsAndReview() {
        let m = meta()
        store.insert(m)
        store.addComment(DiffComment(id: "c1", sessionId: m.id, file: "a.ts", side: .new,
                                     line: 1, endLine: 1, body: "hi", createdAt: nowMs()))
        store.saveReview(m.id, ReviewResult(status: .ok, findings: [], summary: "ok", createdAt: nowMs()))

        XCTAssertTrue(store.delete(m.id))
        XCTAssertNil(store.get(m.id))
        XCTAssertTrue(store.listComments(m.id).isEmpty)
        XCTAssertNil(store.getReview(m.id))
        XCTAssertFalse(store.delete(m.id)) // already gone
    }

    func testMarkOrphansDormant() {
        store.insert(meta("running", status: .running))
        store.insert(meta("done", status: .exited))
        let orphans = store.markOrphansDormant()
        XCTAssertEqual(orphans, ["running"])
        // The orphan reads as sleeping-but-resumable, not just dead.
        XCTAssertEqual(store.get("running")?.status, .exited)
        XCTAssertEqual(store.get("running")?.dormant, true)
        // Already-exited sessions are untouched.
        XCTAssertEqual(store.get("done")?.status, .exited)
        XCTAssertEqual(store.get("done")?.dormant, false)
        // Idempotent: a second boot finds no orphans.
        XCTAssertEqual(store.markOrphansDormant(), [])
    }

    /// The durable "was mid-turn" marker behind the restored pane's Continue offer:
    /// written on the busy edge, consumed exactly once at boot.
    func testMidTurnMarkerRoundTripsAndIsConsumedOnce() {
        store.insert(meta("busy"))
        store.insert(meta("idle"))
        XCTAssertEqual(store.takeMidTurnIds(), [])

        store.setMidTurn("busy", true)
        // A marker must not disturb recency ordering — it isn't a content change.
        let before = store.get("busy")?.updatedAt
        store.setMidTurn("busy", true)
        XCTAssertEqual(store.get("busy")?.updatedAt, before)

        XCTAssertEqual(store.takeMidTurnIds(), ["busy"])
        // Consumed: the next boot sees nothing, so a stale marker can't re-offer.
        XCTAssertEqual(store.takeMidTurnIds(), [])

        // Clearing on the turn's end edge leaves nothing to take.
        store.setMidTurn("idle", true)
        store.setMidTurn("idle", false)
        XCTAssertEqual(store.takeMidTurnIds(), [])
    }

    // MARK: - rename + archive (juancode-211)

    func testSetTitlePersistsAndStaysSearchable() {
        let m = meta("r1", title: "original")
        store.insert(m)
        store.update(m, scrollback: Array("haystack needle".utf8))

        store.setTitle("r1", title: "Renamed widget")
        XCTAssertEqual(store.get("r1")?.title, "Renamed widget")
        // Scrollback untouched by a rename.
        XCTAssertEqual(store.getScrollback("r1"), Array("haystack needle".utf8))
        // Search reflects the new title and still reaches the scrollback.
        XCTAssertEqual(store.search("widget", limit: 10).map(\.meta.id), ["r1"])
        XCTAssertEqual(store.search("needle", limit: 10).map(\.meta.id), ["r1"])
        XCTAssertTrue(store.search("original", limit: 10).isEmpty)
    }

    func testArchivedDefaultsFalseAndRoundTrips() {
        let m = meta("a1")
        store.insert(m)
        XCTAssertEqual(store.get("a1")?.archived, false)

        store.setArchived("a1", archived: true)
        XCTAssertEqual(store.get("a1")?.archived, true)

        store.setArchived("a1", archived: false)
        XCTAssertEqual(store.get("a1")?.archived, false)
    }

    func testArchivedPersistsThroughUpdate() {
        var m = meta("a2")
        m.archived = true
        store.insert(m)
        XCTAssertEqual(store.get("a2")?.archived, true)

        // A normal meta update keeps the flag.
        store.update(m, scrollback: Array("x".utf8))
        XCTAssertEqual(store.get("a2")?.archived, true)
    }

    func testArchivedSurvivesReopen() throws {
        var m = meta("a3")
        m.archived = true
        store.insert(m)
        store = nil

        let reopened = try GRDBStore(path: path)
        XCTAssertEqual(reopened.get("a3")?.archived, true)
    }

    // MARK: - delta scrollback persistence (juancode-5qw.1)

    /// A meta-only update (title / usage / flags) must NOT rewrite the scrollback
    /// column — that's the whole point of splitting the write paths.
    func testUpdateMetaLeavesScrollbackUntouched() {
        var m = meta("mo1", title: "before")
        store.insert(m)
        let scroll = Array("the persisted scrollback stays put".utf8)
        store.update(m, scrollback: scroll)

        m.title = "after"
        m.status = .exited
        store.updateMeta(m)

        XCTAssertEqual(store.get("mo1")?.title, "after")
        XCTAssertEqual(store.get("mo1")?.status, .exited)
        // Scrollback column is exactly what the last full write left.
        XCTAssertEqual(store.getScrollback("mo1"), scroll)
    }

    /// A rename is searchable the moment it is written. There is no index to fall
    /// behind any more: search reads the `sessions` row itself, so the old title stops
    /// matching and the new one starts on the same write.
    func testUpdateMetaMakesARenameSearchableImmediately() {
        let m = meta("mo2", title: "alpha")
        store.insert(m)
        store.update(m, scrollback: Array("body text".utf8))

        var renamed = m
        renamed.title = "bravo"
        store.updateMeta(renamed)
        XCTAssertEqual(store.search("bravo", limit: 10).map(\.meta.id), ["mo2"])
        XCTAssertTrue(store.search("alpha", limit: 10).isEmpty)
        // Scrollback stayed searchable across the meta update.
        XCTAssertEqual(store.search("body", limit: 10).map(\.meta.id), ["mo2"])
    }

    /// The crash-safety flush writes the scrollback column + `updated_at`, nothing
    /// else — and because search reads that column rather than a separate index, the
    /// bytes it wrote are findable at once. That is what dropping the fts5 table
    /// bought: a running session used to be unsearchable until its idle edge, since
    /// reindexing on every flush was the write-queue cost 5bwj measured.
    func testUpdateScrollbackPersistsBytesAndIsSearchableAtOnce() {
        let m = meta("ss1", title: "running", createdAt: 1000)
        store.insert(m)

        store.updateScrollback("ss1", scrollback: Array("needle in the stream".utf8), updatedAt: 5000)
        XCTAssertEqual(store.getScrollback("ss1"), Array("needle in the stream".utf8))
        XCTAssertEqual(store.get("ss1")?.updatedAt, 5000)
        XCTAssertEqual(store.search("needle", limit: 10).map(\.meta.id), ["ss1"])
    }

    /// The busy->idle edge / exit path (`update`) writes the final scrollback, so
    /// search finds the session's content after it exits — the acceptance criterion.
    func testFullUpdatePersistsFinalContentForSearchAfterExit() {
        var m = meta("ex1", title: "task", status: .running)
        store.insert(m)
        store.updateScrollback("ex1", scrollback: Array("partial".utf8), updatedAt: 100)
        XCTAssertTrue(store.search("distinctive", limit: 10).isEmpty)

        m.status = .exited
        m.exitCode = 0
        store.update(m, scrollback: Array("a distinctive final line".utf8))
        XCTAssertEqual(store.get("ex1")?.status, .exited)
        XCTAssertEqual(store.search("distinctive", limit: 10).map(\.meta.id), ["ex1"])
    }

    // MARK: - the fts5 index is gone (juancode-52e8.14.4)

    /// Opening a file that still has the fts5 index drops it and its four shadow
    /// tables, and the history it was built over is untouched. A real mirror carried
    /// 105 MB of scrollback in `sessions` and the same 105 MB again in
    /// `sessions_fts_content` — 53% of a 255 MB file was the duplicate and its index
    /// (juancode-5bwj, re-measured 2026-09-18).
    func testOpeningAnOldFileDropsTheFtsIndexAndKeepsTheHistory() throws {
        let m = meta("f1", title: "a title")
        store.insert(m)
        store.update(m, scrollback: Array("a distinctive word".utf8))
        // Put the old index back, exactly as a pre-migration file has it.
        try store.rawWriteForTesting("""
            CREATE VIRTUAL TABLE sessions_fts USING fts5(session_id UNINDEXED, title, scrollback);
            INSERT INTO sessions_fts (session_id, title, scrollback)
            SELECT id, title, scrollback FROM sessions;
            """)
        XCTAssertFalse(try shadowTables().isEmpty, "the fixture has to actually create them")
        store = nil

        store = try GRDBStore(path: path)
        XCTAssertEqual(try shadowTables(), [], "the drop takes the shadow tables with it")
        XCTAssertEqual(store.getScrollback("f1"), Array("a distinctive word".utf8))
        XCTAssertEqual(store.search("distinctive", limit: 10).map(\.meta.id), ["f1"])
    }

    /// And a file that never had it opens without trying to drop anything.
    func testASecondOpenHasNothingLeftToDrop() throws {
        store.insert(meta("f2"))
        store = nil
        store = try GRDBStore(path: path)
        XCTAssertEqual(try shadowTables(), [])
        XCTAssertNotNil(store.get("f2"))
    }

    private func shadowTables() throws -> [String] {
        try store.rawQueryForTesting(
            "SELECT name FROM sqlite_master WHERE name LIKE 'sessions_fts%' ORDER BY name")
    }

    // MARK: - search

    func testSearchMatchesTitleAndScrollback() {
        let a = meta("a", title: "Refactor the parser")
        store.insert(a)
        store.update(a, scrollback: Array("nothing relevant here".utf8))

        let b = meta("b", title: "Unrelated")
        store.insert(b)
        store.update(b, scrollback: Array("the quick brown parser fox".utf8))

        let hits = store.search("parser", limit: 50)
        XCTAssertEqual(Set(hits.map(\.meta.id)), ["a", "b"])
        XCTAssertFalse(hits.first { $0.meta.id == "b" }!.snippet.isEmpty)
    }

    /// Substring, not fts5's token-prefix: a query matches where it appears
    /// literally, so an infix finds the word and two words must be adjacent.
    func testSearchIsASubstringMatch() {
        let a = meta("a", title: "deploy pipeline broken")
        store.insert(a)
        store.update(a, scrollback: [])
        XCTAssertEqual(store.search("deploy pipe", limit: 10).map(\.meta.id), ["a"])
        XCTAssertEqual(store.search("ipelin", limit: 10).map(\.meta.id), ["a"])
        XCTAssertTrue(store.search("deploy missing", limit: 10).isEmpty)
        XCTAssertTrue(store.search("deploy broken", limit: 10).isEmpty)
    }

    /// A `%` or `_` in the query is a character somebody typed, not a wildcard.
    func testSearchTreatsLikeWildcardsAsLiterals() {
        store.insert(meta("a", title: "done 100% of it"))
        store.insert(meta("b", title: "nothing like that"))
        XCTAssertEqual(store.search("100%", limit: 10).map(\.meta.id), ["a"])
        XCTAssertTrue(store.search("100%%%", limit: 10).isEmpty)
        XCTAssertTrue(store.search("n_thing", limit: 10).isEmpty)
    }

    /// Newest first, where fts5 ranked by bm25. The daemon answers in this order too,
    /// so a fallback result list is not sorted differently from a real one.
    func testSearchOrdersByRecency() {
        store.insert(meta("old", title: "the parser", createdAt: 1))
        store.insert(meta("new", title: "the parser again", createdAt: 9))
        XCTAssertEqual(store.search("parser", limit: 10).map(\.meta.id), ["new", "old"])
        XCTAssertEqual(store.search("parser", limit: 1).map(\.meta.id), ["new"])
    }

    func testSearchBlankReturnsEmpty() {
        store.insert(meta("a", title: "x"))
        XCTAssertTrue(store.search("   ", limit: 10).isEmpty)
    }

    func testSearchToleratesStrayOperators() {
        let a = meta("a", title: "AND OR NEAR weirdness")
        store.insert(a)
        store.update(a, scrollback: [])
        // Should not throw / should treat operators as literals.
        XCTAssertEqual(store.search("weirdness", limit: 10).map(\.meta.id), ["a"])
        XCTAssertNoThrow(store.search("\"unbalanced", limit: 10))
    }

    // MARK: - comments

    func testCommentsAddListOrderRemoveClear() {
        let sid = "s1"
        store.insert(meta(sid))
        let c1 = DiffComment(id: "1", sessionId: sid, file: "a", side: .new, line: 2, endLine: 3, body: "two", createdAt: 200)
        let c2 = DiffComment(id: "2", sessionId: sid, file: "b", side: .old, line: 1, endLine: 1, body: "one", createdAt: 100)
        store.addComment(c1)
        store.addComment(c2)
        XCTAssertEqual(store.listComments(sid).map(\.id), ["2", "1"]) // created_at ASC
        XCTAssertEqual(store.listComments(sid).first, c2)

        XCTAssertTrue(store.removeComment(sid, "2"))
        XCTAssertFalse(store.removeComment(sid, "2"))
        XCTAssertFalse(store.removeComment("other", "1"))
        XCTAssertEqual(store.listComments(sid).map(\.id), ["1"])

        XCTAssertEqual(store.clearComments(sid), 1)
        XCTAssertTrue(store.listComments(sid).isEmpty)
    }

    // MARK: - reviews

    func testReviewSaveOverwriteGet() {
        let sid = "s1"
        store.insert(meta(sid))
        XCTAssertNil(store.getReview(sid))

        let r1 = ReviewResult(status: .ok, findings: [
            ReviewFinding(file: "a.ts", side: .new, line: 5, severity: .high, title: "bug", note: "fix it")
        ], summary: "one finding", createdAt: 100)
        store.saveReview(sid, r1)
        XCTAssertEqual(store.getReview(sid), r1)

        let r2 = ReviewResult(status: .empty, findings: [], summary: nil, createdAt: 200)
        store.saveReview(sid, r2)
        XCTAssertEqual(store.getReview(sid), r2)
    }

    // MARK: - persistence across reopen

    func testDataSurvivesReopen() throws {
        let m = meta("persist")
        store.insert(m)
        store.update(m, scrollback: Array("scroll".utf8))
        store = nil

        let reopened = try GRDBStore(path: path)
        XCTAssertEqual(reopened.get("persist")?.id, "persist")
        XCTAssertEqual(reopened.getScrollback("persist"), Array("scroll".utf8))
    }

    // MARK: - per-project retention cap (juancode-477)

    private func metaIn(_ id: String, cwd: String, createdAt: Int) -> SessionMeta {
        SessionMeta(
            id: id, provider: .claude, cwd: cwd, title: id, status: .exited,
            exitCode: 0, createdAt: createdAt, updatedAt: createdAt,
            cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil
        )
    }

    /// The load limit (juancode-bknf) is never a delete: rows past it stay in the
    /// store, are fetchable by id, and load on "show older" or by id.
    func testLoadLimitKeepsOlderSessionsFetchable() {
        // 15 in a repo and its worktree (one project), archived or not; 3 elsewhere.
        for i in 0..<10 {
            var m = metaIn("r-\(i)", cwd: "/w/repo", createdAt: i)
            m.archived = i % 2 == 0
            store.insert(m)
        }
        for i in 0..<5 { store.insert(metaIn("wt-\(i)", cwd: "/w/repo-worktrees/a", createdAt: 100 + i)) }
        for i in 0..<3 { store.insert(metaIn("o-\(i)", cwd: "/w/other", createdAt: i)) }
        var running = metaIn("live-old", cwd: "/w/repo", createdAt: -1)
        running.status = .running
        store.insert(running)

        let load = store.listRecent(perProject: 4)
        // Newest 4 of the folded project, the old running one, and all of /w/other.
        XCTAssertEqual(Set(load.sessions.map(\.id)),
                       Set(["wt-4", "wt-3", "wt-2", "wt-1", "live-old", "o-0", "o-1", "o-2"]))
        XCTAssertEqual(load.olderCounts, ["/w/repo": 11])

        // Nothing was deleted, and any row is still fetchable by id.
        XCTAssertEqual(store.list().count, 19)
        XCTAssertEqual(store.get("r-0")?.archived, true)

        // Opened by id: loads from then on.
        let opened = store.listRecent(perProject: 4, alsoIds: ["r-3"])
        XCTAssertTrue(opened.sessions.contains { $0.id == "r-3" })
        XCTAssertEqual(opened.olderCounts, ["/w/repo": 10])

        // "Show older": every row of the project, archived included.
        let older = store.listRecent(perProject: 4, olderProjects: ["/w/repo"])
        XCTAssertEqual(older.sessions.count, 19)
        XCTAssertEqual(older.olderCounts, [:])

        // Still read out of the covering index.
        let plan = store.queryPlan("WITH r AS (SELECT \(GRDBStore.metaColumns), project_cwd(cwd) AS pk FROM sessions) SELECT * FROM r")
        XCTAssertTrue(plan.joined().contains("COVERING INDEX idx_sessions_meta"), "\(plan)")
    }

    func testEnforceSessionCapKeepsNewestPerProject() {
        // 25 sessions in one project; the 5 oldest should be pruned.
        for i in 0..<25 { store.insert(metaIn("p-\(i)", cwd: "/repo", createdAt: 1000 + i)) }
        let deleted = store.enforceSessionCap(perProject: 20)
        XCTAssertEqual(Set(deleted), Set((0..<5).map { "p-\($0)" }))
        let remaining = store.list().map(\.id)
        XCTAssertEqual(remaining.count, 20)
        XCTAssertFalse(remaining.contains("p-0"))
        XCTAssertTrue(remaining.contains("p-24"))
    }

    func testEnforceSessionCapIsPerProjectAndFoldsWorktrees() {
        // A repo and one of its juancode worktrees share a single cap.
        for i in 0..<15 { store.insert(metaIn("r-\(i)", cwd: "/w/repo", createdAt: i)) }
        for i in 0..<15 { store.insert(metaIn("wt-\(i)", cwd: "/w/repo-worktrees/a", createdAt: 100 + i)) }
        // A second, separate project stays untouched.
        for i in 0..<5 { store.insert(metaIn("o-\(i)", cwd: "/w/other", createdAt: i)) }

        let deleted = store.enforceSessionCap(perProject: 20)
        // 30 sessions fold into /w/repo → 10 oldest pruned; /w/other (5) untouched.
        XCTAssertEqual(deleted.count, 10)
        XCTAssertTrue(deleted.allSatisfy { $0.hasPrefix("r-") })
        XCTAssertEqual(store.list().filter { $0.cwd == "/w/other" }.count, 5)
    }

    func testEnforceSessionCapNeverPrunesKeptIds() {
        for i in 0..<25 { store.insert(metaIn("k-\(i)", cwd: "/repo", createdAt: i)) }
        // Protect an old one that would otherwise be pruned.
        let deleted = store.enforceSessionCap(perProject: 20, keepIds: ["k-0"])
        XCTAssertFalse(deleted.contains("k-0"))
        XCTAssertNotNil(store.get("k-0"))
        // It still occupies a slot in the count, so the survivors shrink by one
        // rather than the cap absorbing the protected id: only 4 of the 5 overflow
        // rows are pruned.
        XCTAssertEqual(Set(deleted), Set(["k-1", "k-2", "k-3", "k-4"]))
    }

    func testEnforceSessionCapDisabledWhenNonPositive() {
        for i in 0..<25 { store.insert(metaIn("z-\(i)", cwd: "/repo", createdAt: i)) }
        XCTAssertEqual(store.enforceSessionCap(perProject: 0), [])
        XCTAssertEqual(store.list().count, 25)
    }

    func testEnforceSessionCapExcludesArchived() {
        // 5 archived + 20 live in one project, cap 20. Archived neither count toward
        // the cap nor get pruned, so nothing is deleted.
        for i in 0..<5 {
            var m = metaIn("a-\(i)", cwd: "/repo", createdAt: i)
            m.archived = true
            store.insert(m)
        }
        for i in 0..<20 { store.insert(metaIn("p-\(i)", cwd: "/repo", createdAt: 100 + i)) }
        let deleted = store.enforceSessionCap(perProject: 20)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(store.list().count, 25)
        // Even the oldest archived survives despite sitting far past the cap.
        XCTAssertNotNil(store.get("a-0"))
    }

    // MARK: - maintenance (juancode-hv06)

    func testMaintenanceCompactsAndReportsWithoutLosingData() throws {
        // Build some history, then delete most of it so pages land on the freelist.
        for i in 0..<40 {
            var m = meta("keep-\(i)")
            store.insert(m)
            m.title = "session \(i)"
            store.update(m, scrollback: Array(String(repeating: "searchable output ", count: 2_000).utf8))
        }
        let survivor = store.get("keep-0")
        for i in 10..<40 { _ = store.delete("keep-\(i)") }

        // Threshold 0 forces the VACUUM so the test is deterministic.
        let report = try store.performMaintenance(vacuumIfFreelistPagesExceeds: 0)
        XCTAssertTrue(report.vacuumed)
        XCTAssertGreaterThan(report.pageCountAfter, 0)

        // Surviving rows and their search index are intact after the rewrite.
        XCTAssertEqual(store.get("keep-0"), survivor)
        XCTAssertEqual(store.list().count, 10)
        XCTAssertFalse(store.search("searchable", limit: 20).isEmpty)
    }

    func testMaintenanceSkipsVacuumBelowThreshold() throws {
        store.insert(meta())
        // A fresh db has almost nothing on the freelist, so a high threshold no-ops.
        let report = try store.performMaintenance(vacuumIfFreelistPagesExceeds: 1_000_000)
        XCTAssertFalse(report.vacuumed)
    }
}
