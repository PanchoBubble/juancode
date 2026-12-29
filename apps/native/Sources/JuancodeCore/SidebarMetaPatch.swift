/// How a single `SessionMeta` change (the per-session title/usage poll, a rename,
/// an archive) should update the sidebar's `sessions` array (juancode-5qw.8).
///
/// The 4s title/usage poll fires for every running session; routing each tick
/// through a full `store.list()` rebuild re-derives (and re-groups/re-sorts) the
/// whole list every few seconds. When the changed session is one we already hold,
/// patch that one element in place instead — SwiftUI then re-renders only its row.
/// A full rebuild stays reserved for create/exit/adopt (an id we don't have yet).
///
/// Pure so the decision is unit-testable off the main actor, apart from the app
/// model that owns the array and the store.
public enum MetaPatchOutcome: Sendable, Equatable {
    /// Replace the element at `index` with the new meta — no `store.list()` hit.
    case patch(index: Int)
    /// The changed session isn't in the current list yet (an unseen create/adopt);
    /// fall back to a full `refresh()`.
    case fullRefresh
    /// The new meta is byte-for-byte what we already hold — nothing to do (skip the
    /// write so SwiftUI doesn't even re-render the row).
    case noChange
}

/// Decide how a `SessionMeta` change should be applied to `sessions` without a
/// full `store.list()` rebuild. Matches by id; `patch` only when the meta actually
/// differs from the one held (so an unchanged poll is a no-op).
///
/// A usage/`updatedAt`-only delta must also be VISIBLE to count as a change: the
/// 4s usage poll lands a fresh token count (plus a bumped `updatedAt`) on nearly
/// every tick while an agent streams, but the UI renders usage compactly
/// ("12.4k tok" badges) — mutating the sessions array for a sub-label delta
/// re-renders every reader (sidebar, rails, toolbar) for a pixel-identical frame
/// (juancode-idq). The precise values stay authoritative on the live `Session`
/// and in the store; the published array is a display cache whose `updatedAt`
/// already lags (scrollback flushes never emit meta).
public func metaPatchOutcome(for meta: SessionMeta, in sessions: [SessionMeta]) -> MetaPatchOutcome {
    guard let idx = sessions.firstIndex(where: { $0.id == meta.id }) else {
        return .fullRefresh
    }
    let held = sessions[idx]
    guard held != meta else { return .noChange }
    var invisible = meta
    invisible.usage = held.usage
    invisible.updatedAt = held.updatedAt
    // The stamp moves on every transcript poll; publishing it once a minute is ample
    // for a 24h rule.
    if abs((meta.lastActivityAt ?? 0) - (held.lastActivityAt ?? 0)) < 60_000 {
        invisible.lastActivityAt = held.lastActivityAt
    }
    if invisible == held, meta.usage?.badgeLabel == held.usage?.badgeLabel {
        return .noChange
    }
    return .patch(index: idx)
}

/// Orders the app's coalesced, off-main session refreshes (juancode-kelq.1) against
/// everything else that writes the sessions list. Many refresh requests fold into one
/// pending pass; the store read then runs off the main actor, and its snapshot is only
/// applied if nothing newer landed meanwhile: a synchronous refresh supersedes it, and
/// a meta patch that arrived during the read wins over that row of the snapshot.
public struct SessionRefreshGate: Sendable {
    public struct Read: Sendable, Equatable {
        let seq: Int
        let syncGeneration: Int
        let patchSeq: Int
    }

    private var readSeq = 0
    private var appliedSeq = 0
    private var syncGeneration = 0
    private var patchSeq = 0
    private var readsInFlight = 0
    private var patches: [String: (seq: Int, meta: SessionMeta)] = [:]
    public private(set) var pending = false

    public init() {}

    /// A refresh was asked for. True only for the first ask since the last pass began:
    /// the caller arms one trailing-edge timer, later asks ride on it.
    public mutating func request() -> Bool {
        guard !pending else { return false }
        pending = true
        return true
    }

    /// The timer fired and the store read starts now. Asks from here on arm a new pass,
    /// since this read may already have missed what they announce.
    public mutating func beginRead() -> Read {
        pending = false
        readsInFlight += 1
        readSeq += 1
        return Read(seq: readSeq, syncGeneration: syncGeneration, patchSeq: patchSeq)
    }

    /// A single row was patched in place; kept while a read is in flight so the read's
    /// older copy of that row cannot overwrite it.
    public mutating func notePatch(_ meta: SessionMeta) {
        guard readsInFlight > 0 else { return }
        patchSeq += 1
        patches[meta.id] = (patchSeq, meta)
    }

    /// The list was rebuilt synchronously; any read started before this is stale.
    public mutating func noteSynchronousRefresh() {
        syncGeneration += 1
    }

    /// The read finished. Returns the rows to apply (the snapshot with newer patches
    /// laid over it), or nil when a newer rebuild (synchronous, or a read that started
    /// later) already landed.
    public mutating func finishRead(_ read: Read, persisted: [SessionMeta]) -> [SessionMeta]? {
        readsInFlight -= 1
        defer { if readsInFlight == 0 { patches = [:] } }
        guard read.syncGeneration == syncGeneration, read.seq > appliedSeq else { return nil }
        appliedSeq = read.seq
        let newer = patches.filter { $0.value.seq > read.patchSeq }
        guard !newer.isEmpty else { return persisted }
        return persisted.map { newer[$0.id]?.meta ?? $0 }
    }
}

/// The part of a `SessionMeta` the sidebar's grouping reads (juancode-ih49.2): what
/// its grouping cache keys on, so a row-only change reuses the grouped list and only
/// that row redraws. Usage is row data. `updatedAt` rides along with every usage patch;
/// it only orders the recent floor and chain cards, which the next real change
/// re-sorts, so following it would regroup on every badge tick. The title matters only
/// while a text filter is matching it.
public func sidebarGroupingFields(_ meta: SessionMeta, matchingTitle: Bool) -> SessionMeta {
    var out = meta
    out.usage = nil
    out.updatedAt = 0
    out.lastActivityAt = nil
    if !matchingTitle { out.title = "" }
    return out
}
