import Testing
@testable import JuancodeCore

/// The sidebar's meta-change dispatch (juancode-5qw.8): the per-session title/usage
/// poll patches the one changed row in place, and only an unseen id falls back to a
/// full `store.list()` rebuild (create/exit/adopt).
@Suite struct SidebarMetaPatchTests {
    private func meta(_ id: String, title: String = "t", createdAt: Int = 0,
                      usage: SessionUsage? = nil) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/w", title: title, status: .running,
                    exitCode: nil, createdAt: createdAt, updatedAt: createdAt,
                    cliSessionId: nil, skipPermissions: true, worktreePath: nil, usage: usage)
    }

    @Test func metaOnlyChangePatchesInPlace() {
        let sessions = [meta("a", createdAt: 2), meta("b", createdAt: 1)]
        // A title/usage poll landing for a session we already hold patches its row.
        let outcome = metaPatchOutcome(for: meta("b", title: "renamed", createdAt: 1), in: sessions)
        #expect(outcome == .patch(index: 1))
    }

    @Test func unchangedMetaIsNoChange() {
        let sessions = [meta("a"), meta("b")]
        // A poll that produced no actual delta must not even re-render the row.
        #expect(metaPatchOutcome(for: meta("a"), in: sessions) == .noChange)
    }

    @Test func unknownIdFallsBackToFullRefresh() {
        let sessions = [meta("a"), meta("b")]
        // A session not in our list yet (an unseen create/adopt) needs a full rebuild.
        #expect(metaPatchOutcome(for: meta("c"), in: sessions) == .fullRefresh)
    }

    // MARK: - invisible-delta damping (juancode-idq)

    private func usage(_ total: Int) -> SessionUsage {
        SessionUsage(inputTokens: 0, outputTokens: 0, cacheReadTokens: 0,
                     cacheWriteTokens: 0, totalTokens: total, costUsd: nil)
    }

    @Test func subLabelUsageDeltaIsNoChange() {
        // 12_400 and 12_449 both render "12.4k tok" — the poll's raw delta is
        // invisible, so the row (and every sessions-array reader) must not re-render.
        let sessions = [meta("a", usage: usage(12_400))]
        var next = meta("a", usage: usage(12_449))
        next.updatedAt = 999 // the poll's persist also bumps updatedAt
        #expect(metaPatchOutcome(for: next, in: sessions) == .noChange)
    }

    @Test func labelCrossingUsageDeltaPatches() {
        // 9_900 → 12_400 flips the badge "9.9k tok" → "12k tok": visible, patch.
        let sessions = [meta("a", usage: usage(9_900))]
        #expect(metaPatchOutcome(for: meta("a", usage: usage(12_400)), in: sessions)
                == .patch(index: 0))
    }

    @Test func updatedAtOnlyBumpIsNoChange() {
        let sessions = [meta("a", usage: usage(12_400))]
        var next = meta("a", usage: usage(12_400))
        next.updatedAt = 999
        // Nothing rendered changed; the published array's updatedAt is a laggy
        // display cache by design (live meta / the store stay precise).
        #expect(metaPatchOutcome(for: next, in: sessions) == .noChange)
    }

    @Test func nonUsageChangeStillPatchesEvenWithSubLabelUsageDelta() {
        let sessions = [meta("a", usage: usage(12_400))]
        var next = meta("a", title: "renamed", usage: usage(12_449))
        next.updatedAt = 999
        #expect(metaPatchOutcome(for: next, in: sessions) == .patch(index: 0))
    }

    // MARK: - store.list() call counting

    /// Counts `list()` calls so a test can assert a patch avoids the DB round-trip.
    private final class SpyStore {
        private(set) var listCount = 0
        var rows: [SessionMeta] = []
        func list() -> [SessionMeta] { listCount += 1; return rows }
    }

    /// Mirrors `AppModel.applyMetaPatch` + `refresh()`: patch in place, or rebuild
    /// from the store on a full refresh.
    private func apply(_ meta: SessionMeta, to sessions: inout [SessionMeta], store: SpyStore) {
        switch metaPatchOutcome(for: meta, in: sessions) {
        case .patch(let i): sessions[i] = meta
        case .noChange: break
        case .fullRefresh: sessions = store.list()
        }
    }

    @Test func patchDoesNotHitTheStore() {
        let store = SpyStore()
        var sessions = [meta("a", createdAt: 2), meta("b", createdAt: 1)]
        store.rows = sessions
        apply(meta("b", title: "renamed", createdAt: 1), to: &sessions, store: store)
        // The row is patched in place with no store round-trip.
        #expect(store.listCount == 0)
        #expect(sessions[1].title == "renamed")
        #expect(sessions.map(\.id) == ["a", "b"]) // order preserved
    }

    @Test func createStillDoesAFullRefresh() {
        let store = SpyStore()
        var sessions = [meta("a", createdAt: 2), meta("b", createdAt: 1)]
        let created = meta("c", createdAt: 3)
        store.rows = [created] + sessions
        apply(created, to: &sessions, store: store)
        // A new (unseen) session rebuilds from the store exactly once.
        #expect(store.listCount == 1)
        #expect(sessions.contains { $0.id == "c" })
    }

    // MARK: - grouping key (juancode-ih49.2)

    @Test func rowOnlyChangesLeaveTheGroupingFieldsAlone() {
        let held = meta("a", title: "t", createdAt: 1, usage: usage(10))
        var bumped = meta("a", title: "renamed", createdAt: 1, usage: usage(90_000))
        bumped.updatedAt = 99
        // Usage, its updatedAt and an unfiltered title are row data: no regroup.
        #expect(sidebarGroupingFields(bumped, matchingTitle: false)
            == sidebarGroupingFields(held, matchingTitle: false))
        // A text filter matches titles, so then a rename regroups.
        #expect(sidebarGroupingFields(bumped, matchingTitle: true)
            != sidebarGroupingFields(held, matchingTitle: true))
        var exited = held
        exited.status = .exited
        #expect(sidebarGroupingFields(exited, matchingTitle: false)
            != sidebarGroupingFields(held, matchingTitle: false))
    }
}

/// The coalesced off-main refresh (juancode-kelq.1): a slow store snapshot must never
/// clobber a newer meta patch or a newer synchronous rebuild — that would roll a rename
/// or an archive back on screen.
@Suite struct SessionRefreshGateTests {
    private func meta(_ id: String, title: String) -> SessionMeta {
        SessionMeta(id: id, provider: .claude, cwd: "/w", title: title, status: .exited,
                    exitCode: 0, createdAt: 0, updatedAt: 0,
                    cliSessionId: nil, skipPermissions: true, worktreePath: nil, usage: nil)
    }

    @Test func requestsCoalesceUntilTheReadStarts() {
        var gate = SessionRefreshGate()
        let asks = [gate.request(), gate.request(), gate.request()]
        #expect(asks == [true, false, false])
        _ = gate.beginRead()
        // Asked during the read: the read may predate the change, so a new pass arms.
        let duringRead = gate.request()
        #expect(duringRead)
    }

    @Test func patchDuringReadWinsOverSnapshot() {
        var gate = SessionRefreshGate()
        _ = gate.request()
        let read = gate.beginRead()
        gate.notePatch(meta("a", title: "renamed"))
        let applied = gate.finishRead(read, persisted: [meta("a", title: "old"), meta("b", title: "b")])
        #expect(applied?.map(\.title) == ["renamed", "b"])
    }

    @Test func patchBeforeReadDoesNotOverrideSnapshot() {
        var gate = SessionRefreshGate()
        gate.notePatch(meta("a", title: "older"))
        _ = gate.request()
        let read = gate.beginRead()
        let applied = gate.finishRead(read, persisted: [meta("a", title: "fresh")])
        #expect(applied?.map(\.title) == ["fresh"])
    }

    @Test func synchronousRefreshSupersedesInFlightRead() {
        var gate = SessionRefreshGate()
        _ = gate.request()
        let read = gate.beginRead()
        gate.noteSynchronousRefresh()
        let applied = gate.finishRead(read, persisted: [meta("a", title: "stale")])
        #expect(applied == nil)
    }

    @Test func olderOverlappingReadIsDropped() {
        var gate = SessionRefreshGate()
        _ = gate.request()
        let first = gate.beginRead()
        _ = gate.request()
        let second = gate.beginRead()
        let newer = gate.finishRead(second, persisted: [meta("a", title: "new")])
        let older = gate.finishRead(first, persisted: [meta("a", title: "old")])
        #expect(newer != nil)
        #expect(older == nil)
    }

    @Test func laterReadStillAppliesAfterAnEarlierOne() {
        var gate = SessionRefreshGate()
        _ = gate.request()
        let first = gate.beginRead()
        _ = gate.request()
        let second = gate.beginRead()
        let earlier = gate.finishRead(first, persisted: [meta("a", title: "old")])
        let later = gate.finishRead(second, persisted: [meta("a", title: "new")])
        #expect(earlier != nil)
        #expect(later?.map(\.title) == ["new"])
    }
}
