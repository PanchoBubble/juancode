import Foundation
import os

private let recoverSignposter = OSSignposter(subsystem: "com.juancode.perf", category: "recover")

/// Recover the resumable CLI session id for an *old* session that was created
/// before we started capturing it (Claude) or whose post-spawn discovery never
/// landed (Codex). Each CLI persists its conversation somewhere that records the
/// working directory it ran in and when it began — a JSONL transcript for claude
/// and codex, opencode's own SQLite, kimi's session store — so we match on `cwd`
/// and pick the conversation whose start time is closest to when our session was
/// created — the same cwd-plus-time heuristic `codexSession.ts` uses for live
/// Codex discovery.
///
/// A transcript can't predate our spawn, and a match more than a few minutes off
/// is almost certainly a *different* conversation in the same folder, so we bound
/// the window on both sides and never reuse an id already claimed by another
/// session. When nothing fits we return nil and the session stays unresumable.
///
/// (Ported 1:1 from `apps/server/src/recoverSession.ts`. Distinct from
/// `CodexSessionDiscovery`, which finds a *new* id right after spawn; this module
/// recovers an *existing* id for an *old* session from transcripts already on disk.)

// Renamed from CLAUDE_PROJECTS/CODEX_SESSIONS to avoid colliding with the
// module-visible constants of the same name in SessionTitle.swift.
private let RECOVER_CLAUDE_PROJECTS = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/projects").path
private let RECOVER_CODEX_SESSIONS = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".codex/sessions").path
private let RECOVER_KIMI_HOME = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".kimi-code").path

/// Where `cursor-agent` stores chats (`$CURSOR_CONFIG_DIR/chats`, else
/// `$XDG_CONFIG_HOME/cursor/chats`, else `~/.cursor/chats`).
private func defaultCursorChatsRoot() -> String {
    let env = ProcessInfo.processInfo.environment
    let base: String
    if let dir = env["CURSOR_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces), !dir.isEmpty {
        base = dir
    } else if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespaces), !xdg.isEmpty {
        base = (xdg as NSString).appendingPathComponent("cursor")
    } else {
        base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cursor").path
    }
    return (base as NSString).appendingPathComponent("chats")
}

/// A transcript can't start before we spawned it; allow small clock skew.
private let GRACE_BEFORE_MS = 5_000
/// Beyond this gap a cwd match is untrustworthy (likely a later session).
private let MAX_GAP_MS = 15 * 60_000

/// Override the transcript roots (used by tests to point at fixtures).
public struct RecoverRoots {
    public var claudeProjects: String?
    public var codexSessions: String?
    /// opencode's database file (it records conversations in SQLite, not per-session
    /// transcripts); nil uses `OpencodeStore.defaultPath`.
    public var opencodeDb: String?
    /// kimi's data home (it records conversations under `sessions/<key>/<id>/` plus
    /// a mirror index, not per-session transcripts); nil uses `KimiStore.home`.
    public var kimiHome: String?
    /// Cursor's chats root (`<config>/chats/<hash>/<id>/meta.json`); nil resolves
    /// `CURSOR_CONFIG_DIR` / `XDG_CONFIG_HOME/cursor` / `~/.cursor/chats`.
    public var cursorChats: String?

    public init(claudeProjects: String? = nil, codexSessions: String? = nil,
                opencodeDb: String? = nil, kimiHome: String? = nil,
                cursorChats: String? = nil) {
        self.claudeProjects = claudeProjects
        self.codexSessions = codexSessions
        self.opencodeDb = opencodeDb
        self.kimiHome = kimiHome
        self.cursorChats = cursorChats
    }
}

/// A resumable conversation found on disk: its CLI id and when it began.
private struct Candidate {
    let id: String
    let startMs: Int
}

private let HEADER_CHUNK_BYTES = 8 * 1024
private let HEADER_MAX_BYTES = 256 * 1024

/// Stream JSONL lines from the start of `file`, calling `onRecord` and stopping
/// as soon as it returns false or `maxBytes` have been read. Bounded chunked reads
/// avoid loading multi-MB transcripts just to inspect their first few header lines.
/// Blank and malformed JSON lines are tolerated (skipped).
private func forEachRecord(
    _ file: String,
    maxBytes: Int = HEADER_MAX_BYTES,
    _ onRecord: ([String: Any]) -> Bool?
) {
    guard let handle = FileHandle(forReadingAtPath: file) else { return }
    defer { try? handle.close() }

    var pending = Data()
    var totalRead = 0
    var stopped = false

    while totalRead < maxBytes {
        let toRead = min(HEADER_CHUNK_BYTES, maxBytes - totalRead)
        guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else {
            if !pending.isEmpty {
                pending.append(0x0A)
                _ = TranscriptChunk.forEachCompleteRecord(in: pending, onRecord)
            }
            return
        }
        totalRead += chunk.count
        let buffer: Data
        if pending.isEmpty {
            buffer = chunk
        } else {
            pending.append(chunk)
            buffer = pending
        }
        let consumed = TranscriptChunk.forEachCompleteRecord(in: buffer) { rec in
            if onRecord(rec) == false {
                stopped = true
                return false
            }
            return nil
        }
        if stopped { return }
        if consumed == buffer.count {
            pending.removeAll(keepingCapacity: true)
        } else if consumed > 0 || pending.isEmpty {
            pending = Data(buffer.dropFirst(consumed))
        }
    }
}

/// Parse an ISO-8601 timestamp the way JS `Date.parse` does, returning ms since
/// epoch or nil when unparseable. Reuses `parseIso8601` (fast byte parser + cached
/// formatters) to avoid per-call `ISO8601DateFormatter` allocation.
private func parseIsoMs(_ s: String) -> Int? {
    parseIso8601(s).map { Int($0.timeIntervalSince1970 * 1000) }
}

/// Claude encodes a cwd into a project-dir name by replacing path separators
/// (and, in newer versions, dots) with dashes. We try both encodings, and fall
/// back to scanning every project dir if neither exists — the transcript's own
/// `cwd` field is the source of truth either way.
private func claudeDirs(_ root: String, _ cwd: String) -> [String] {
    // `[...new Set([...])]` dedupes while preserving first-seen order.
    let raw = [
        cwd.replacingOccurrences(of: "[/.]", with: "-", options: .regularExpression),
        cwd.replacingOccurrences(of: "/", with: "-"),
    ]
    var seen = Set<String>()
    let variants = raw.filter { seen.insert($0).inserted }
    let direct = variants
        .map { (root as NSString).appendingPathComponent($0) }
        .filter { FileManager.default.fileExists(atPath: $0) }
    return direct.isEmpty ? [] : direct
}

/// First record carrying both a cwd and a timestamp (Claude transcripts).
private func claudeHeader(_ file: String) -> (cwd: String, startMs: Int)? {
    var result: (cwd: String, startMs: Int)?
    forEachRecord(file) { rec in
        if let cwd = rec["cwd"] as? String, let timestamp = rec["timestamp"] as? String {
            if let startMs = parseIsoMs(timestamp) {
                result = (cwd, startMs)
                return false
            }
        }
        return nil
    }
    return result
}

private func claudeCandidates(_ root: String, _ cwd: String) -> [Candidate] {
    let fm = FileManager.default
    var dirs = claudeDirs(root, cwd)
    if dirs.isEmpty {
        // Unknown encoding — scan every project dir and trust the in-file cwd.
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        dirs = names
            .map { (root as NSString).appendingPathComponent($0) }
            .filter { p in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue
            }
    }
    var candidates: [Candidate] = []
    for dir in dirs {
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
        for f in files {
            if !f.hasSuffix(".jsonl") { continue }
            let header = claudeHeader((dir as NSString).appendingPathComponent(f))
            // The file's basename IS Claude's session id.
            if let header, header.cwd == cwd {
                candidates.append(Candidate(id: String(f.dropLast(".jsonl".count)), startMs: header.startMs))
            }
        }
    }
    return candidates
}

/// Codex session_meta header: the resumable id and the cwd it ran in.
private func codexHeader(_ file: String) -> (id: String, cwd: String)? {
    var result: (id: String, cwd: String)?
    forEachRecord(file) { rec in
        if rec["type"] as? String == "session_meta" {
            if let payload = rec["payload"] as? [String: Any],
               let id = payload["id"] as? String,
               let cwd = payload["cwd"] as? String {
                result = (id, cwd)
            }
        }
        return false // header is the first non-empty line
    }
    return result
}

private func codexCandidates(_ root: String, _ cwd: String) -> [Candidate] {
    let fm = FileManager.default
    // `readdir(root, { recursive: true })` yields paths relative to `root`; the
    // enumerator gives us the same recursive walk. Bail out (empty) when the root
    // doesn't exist, matching the TS try/catch.
    guard let en = fm.enumerator(atPath: root) else { return [] }
    var candidates: [Candidate] = []
    for case let rel as String in en {
        if !rel.hasSuffix(".jsonl") || !rel.contains("rollout-") { continue }
        let full = (root as NSString).appendingPathComponent(rel)
        guard let header = codexHeader(full), header.cwd == cwd else { continue }
        // Codex has no in-record start time we can rely on; the rollout file's
        // creation time is when the session began.
        guard let attrs = try? fm.attributesOfItem(atPath: full) else { continue }
        // `s.birthtimeMs || s.mtimeMs` — prefer creation time, fall back to mtime
        // when birthtime is missing or 0 (a falsy value in the JS `||`).
        let birth = (attrs[.creationDate] as? Date)?.timeIntervalSince1970
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        let chosen: TimeInterval? = (birth != nil && birth! > 0) ? birth : mtime
        guard let startSec = chosen else { continue }
        candidates.append(Candidate(id: header.id, startMs: Int(startSec * 1000)))
    }
    return candidates
}

/// Every opencode conversation recorded for `cwd`. Its database already stores the
/// directory and creation time per session, so there are no headers to parse — the
/// rows *are* the candidates.
private func opencodeCandidates(_ db: String, _ cwd: String) -> [Candidate] {
    OpencodeStore.sessions(directory: cwd, db: db)
        .map { Candidate(id: $0.id, startMs: $0.createdMs) }
}

/// Every kimi conversation recorded for `cwd`, same shape as opencode's: the store
/// (mirror index + each session's `state.json`) already carries the id, directory
/// and creation clock, so its rows are the candidates too.
private func kimiCandidates(_ homeDir: String, _ cwd: String) -> [Candidate] {
    KimiStore.sessions(directory: cwd, home: homeDir)
        .map { Candidate(id: $0.id, startMs: $0.createdMs) }
}

private func trimTrailingSlash(_ path: String) -> String {
    guard path.count > 1 else { return path }
    var out = path
    while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
    return out
}

/// Cursor chats under `<root>/<workspaceHash>/<chatId>/meta.json`, matched on
/// `meta.json`'s own `cwd` and `createdAtMs`, skipping subagent chats.
private func cursorCandidates(_ root: String, _ cwd: String) -> [Candidate] {
    let fm = FileManager.default
    guard let workspaces = try? fm.contentsOfDirectory(atPath: root) else { return [] }
    let dirs = Set(OpencodeStore.directoryVariants(cwd).map(trimTrailingSlash))
    var candidates: [Candidate] = []
    for ws in workspaces {
        let wsDir = (root as NSString).appendingPathComponent(ws)
        guard let chatIds = try? fm.contentsOfDirectory(atPath: wsDir) else { continue }
        for chatId in chatIds {
            let metaPath = ((wsDir as NSString).appendingPathComponent(chatId) as NSString)
                .appendingPathComponent("meta.json")
            guard let data = fm.contents(atPath: metaPath),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if (obj["isSubagent"] as? Bool) == true { continue }
            guard let rawCwd = obj["cwd"] as? String, !rawCwd.isEmpty else { continue }
            let chatCwd = trimTrailingSlash(rawCwd)
            let resolved = trimTrailingSlash(URL(fileURLWithPath: chatCwd).resolvingSymlinksInPath().path)
            guard dirs.contains(chatCwd) || dirs.contains(resolved) else { continue }
            let startMs: Int
            if let n = obj["createdAtMs"] as? Int {
                startMs = n
            } else if let d = obj["createdAtMs"] as? Double {
                startMs = Int(d)
            } else {
                continue
            }
            if startMs > 0 {
                candidates.append(Candidate(id: chatId, startMs: startMs))
            }
        }
    }
    return candidates
}

/// Pick the candidate that began nearest to (and not well before) `createdAtMs`.
private func chooseNearest(_ cands: [Candidate], _ createdAtMs: Int, _ exclude: Set<String>) -> String? {
    var best: (id: String, gap: Int)?
    for c in cands {
        if exclude.contains(c.id) { continue }
        if c.startMs < createdAtMs - GRACE_BEFORE_MS { continue }
        if c.startMs - createdAtMs > MAX_GAP_MS { continue }
        let gap = abs(c.startMs - createdAtMs)
        if best == nil || gap < best!.gap { best = (c.id, gap) }
    }
    return best?.id
}

/// Find the on-disk CLI conversation for an orphaned session, or nil when none
/// can be matched confidently. `excludeIds` are ids already claimed by other
/// sessions, so two orphans in one folder can't both grab the same transcript.
public func recoverCliSessionId(
    _ provider: ProviderId,
    cwd: String,
    createdAtMs: Int,
    excludeIds: Set<String>,
    roots: RecoverRoots = RecoverRoots()
) async -> String? {
    let cands: [Candidate]
    switch provider {
    case .claude:
        cands = claudeCandidates(roots.claudeProjects ?? RECOVER_CLAUDE_PROJECTS, cwd)
    case .codex:
        cands = codexCandidates(roots.codexSessions ?? RECOVER_CODEX_SESSIONS, cwd)
    case .opencode:
        cands = opencodeCandidates(roots.opencodeDb ?? OpencodeStore.defaultPath, cwd)
    case .kimi:
        cands = kimiCandidates(roots.kimiHome ?? RECOVER_KIMI_HOME, cwd)
    case .cursor:
        cands = cursorCandidates(roots.cursorChats ?? defaultCursorChatsRoot(), cwd)
    case .antigravity:
        cands = []  // antigravity's store is not read yet
    }
    return chooseNearest(cands, createdAtMs, excludeIds)
}

/// Whether a resumable Claude transcript for `cliSessionId` exists on disk under
/// `cwd`. Claude writes a transcript only once a turn completes, so a pinned-id
/// session that booted but never got a turn has none and `claude --resume <id>`
/// would just fast-exit. Stats `<encoded-cwd>/<cliSessionId>.jsonl` directly and
/// checks its header (`cwd` + timestamp) so "exists" still means "recovery would
/// accept it" without reading the directory or falling back to scanning other
/// project dirs when the encoded dir does not exist.
public func claudeConversationExists(
    cliSessionId: String,
    cwd: String,
    roots: RecoverRoots = RecoverRoots()
) -> Bool {
    guard !cliSessionId.isEmpty, !cliSessionId.contains("/") else { return false }
    let root = roots.claudeProjects ?? RECOVER_CLAUDE_PROJECTS
    let fm = FileManager.default
    let fileName = "\(cliSessionId).jsonl"
    for dir in claudeDirs(root, cwd) {
        let path = (dir as NSString).appendingPathComponent(fileName)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
        if let header = claudeHeader(path), header.cwd == cwd {
            return true
        }
    }
    return false
}

/// A resumable CLI conversation found on disk for a `cwd`: which CLI produced it,
/// its resumable id, and when it began. The lightweight result of
/// `listExternalSessions` — just enough to build a `SessionMeta` and adopt it
/// (juancode-iqi). Distinct from `ExternalSession` (SessionDiscovery.swift), which
/// reads each transcript's content to derive a display title for the global
/// "discover" list; this one is a cheap, cwd-scoped, header-only lookup.
public struct ResumableCliSession: Sendable, Equatable {
    /// The CLI that owns this conversation (`claude`, `codex`, `opencode` or
    /// `kimi`).
    public let provider: ProviderId
    /// The id to resume with (`claude --resume <id>`, a Codex rollout id, the id
    /// `opencode --session <id>` takes, or the id `kimi --session <id>` takes).
    public let cliSessionId: String
    /// When the conversation began, ms since epoch.
    public let startMs: Int

    public init(provider: ProviderId, cliSessionId: String, startMs: Int) {
        self.provider = provider
        self.cliSessionId = cliSessionId
        self.startMs = startMs
    }
}

/// List every resumable CLI conversation (Claude + Codex + opencode + kimi) that
/// ran in `cwd`, newest first. Reuses the same header parsing as
/// `recoverCliSessionId` (Claude: basename = id, cwd+timestamp on the first
/// matching line; Codex: `session_meta` payload id+cwd) but applies no time window
/// and no exclusion — it surfaces *all* candidates so the caller can offer them for
/// adoption. Dedupe against already-adopted ids (`store.usedCliSessionIds()`) at
/// the call site, not here.
public func listExternalSessions(
    cwd: String,
    roots: RecoverRoots = RecoverRoots()
) -> [ResumableCliSession] {
    let claude = claudeCandidates(roots.claudeProjects ?? RECOVER_CLAUDE_PROJECTS, cwd)
        .map { ResumableCliSession(provider: .claude, cliSessionId: $0.id, startMs: $0.startMs) }
    let codex = codexCandidates(roots.codexSessions ?? RECOVER_CODEX_SESSIONS, cwd)
        .map { ResumableCliSession(provider: .codex, cliSessionId: $0.id, startMs: $0.startMs) }
    let opencode = opencodeCandidates(roots.opencodeDb ?? OpencodeStore.defaultPath, cwd)
        .map { ResumableCliSession(provider: .opencode, cliSessionId: $0.id, startMs: $0.startMs) }
    let kimi = kimiCandidates(roots.kimiHome ?? RECOVER_KIMI_HOME, cwd)
        .map { ResumableCliSession(provider: .kimi, cliSessionId: $0.id, startMs: $0.startMs) }
    return (claude + codex + opencode + kimi).sorted { $0.startMs > $1.startMs }
}

/// Whether reviving `meta` must skip `--resume` and boot fresh instead: pinned-id
/// providers (Claude) write a transcript only once a turn completes, so a session
/// that booted but never finished a turn has nothing on disk and `--resume` would
/// just fast-exit into a dead pane. Discovered-id providers (Codex) only ever
/// capture an id from a transcript that exists, so they're never doomed this way.
/// The one shared pre-check behind `AppModel.reactivate` and `reviveSession`.
public func resumeNeedsFreshStart(_ meta: SessionMeta, roots: RecoverRoots = RecoverRoots()) -> Bool {
    guard Providers.spec(for: meta.provider).pinsSessionId,
          let cliId = meta.cliSessionId else { return false }
    let state = recoverSignposter.beginInterval("resumeNeedsFreshStart", id: recoverSignposter.makeSignpostID())
    defer { recoverSignposter.endInterval("resumeNeedsFreshStart", state) }
    return !claudeConversationExists(cliSessionId: cliId, cwd: meta.cwd, roots: roots)
}
