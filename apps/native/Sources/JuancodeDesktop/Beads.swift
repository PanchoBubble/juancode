import Foundation
import JuancodeCore

/// Port of `apps/server/src/beads.ts`. Lists a work folder's bd (beads) issues,
/// flagged ready/blocked, degrading gracefully (never throwing) when bd is
/// missing or the folder has no tracker.

/// Captured output cap, mirroring the TS `MAX_BUFFER`.
private let beadsMaxBuffer = 16 * 1024 * 1024
/// Per-invocation timeout, mirroring the TS `TIMEOUT_MS` (10s, in seconds here).
private let beadsTimeoutSec: TimeInterval = 10

/// The `bd` binary, resolved like the user's terminal would (see resolveBin).
/// Resolved per-call (rather than once at module load like the TS top-level
/// const) so the `JUANCODE_BD_BIN` override can be set by tests after import —
/// functionally identical since the override is read the same way every time.
private func bdBin() -> String {
    resolveBin("bd", override: ProcessInfo.processInfo.environment["JUANCODE_BD_BIN"])
}

/// Thrown when `bd` exits non-zero (or can't be launched / times out). Carries
/// the bits `describe` branches on, mirroring how Node's `execFile` rejection
/// exposes `err.code` ("ENOENT") and `err.stderr`.
private struct BdError: Error {
    let launchFailed: Bool
    let stderr: String
    /// Fallback message when there's no stderr (mirrors `err.message`).
    let message: String
}

/// Run `bd` in `cwd` and parse its JSON stdout. We pass `--sandbox` (read-only:
/// no sync/autopush) since this is a polled, view-only panel. Inherits the
/// user's real env untouched — never a shadow HOME — so bd resolves the same
/// `.beads` tracker it would in their terminal.
///
/// Returns the parsed JSON value (`Any?`) — `JSON.parse(stdout || "null")` in
/// the TS, so empty stdout yields `nil`.
private func bdJson(_ cwd: String, _ args: [String]) async throws -> Any? {
    let result: ProcessResult
    do {
        result = try await ProcessRunner.capture(
            bdBin(), ["--sandbox"] + args + ["--json"],
            cwd: cwd, timeout: beadsTimeoutSec, maxBytes: beadsMaxBuffer
        )
    } catch let e as ProcessError {
        // Launch failure (≈ ENOENT) or timeout — surface as a BdError so the
        // caller's `describe` can classify it.
        throw BdError(launchFailed: e.launchFailed, stderr: e.stderr, message: e.message)
    }
    // execFile rejects on a non-zero exit; mirror that so the catch sites in
    // getBeads behave the same (return unavailable / fall back to empty set).
    guard result.ok else {
        throw BdError(launchFailed: false, stderr: result.stderr,
                      message: "bd exited with code \(result.exitCode)")
    }
    let trimmed = result.stdout.isEmpty ? "null" : result.stdout
    let data = Data(trimmed.utf8)
    return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
}

/// Collect the `id` of each issue in a `bd` list-like JSON value, mirroring the
/// TS `idsOf`: non-arrays → empty set; each element's `id` coerced to a string;
/// empty/missing ids dropped.
private func idsOf(_ value: Any?) -> Set<String> {
    guard let arr = value as? [Any] else { return [] }
    var ids = Set<String>()
    for item in arr {
        let dict = item as? [String: Any]
        let id = stringify(dict?["id"]) ?? ""
        if !id.isEmpty { ids.insert(id) }
    }
    return ids
}

/// `bd blocked` rows as id → the ids it waits on (`blocked_by`); a row without
/// the field still counts as blocked, with no known blockers.
private func blockersOf(_ value: Any?) -> [String: [String]] {
    var out: [String: [String]] = [:]
    for item in (value as? [Any]) ?? [] {
        guard let d = item as? [String: Any], let id = stringify(d["id"]), !id.isEmpty else { continue }
        out[id] = ((d["blocked_by"] as? [Any]) ?? []).compactMap { stringify($0) }.filter { !$0.isEmpty }
    }
    return out
}

/// Coerce a JSON scalar to a string the way `String(value)` would in JS for the
/// values bd emits (string ids, or occasionally numeric ids). Returns nil only
/// for `null`/missing so callers can apply their own default.
private func stringify(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return numberToString(n) }
    return String(describing: value)
}

/// Render an `NSNumber` as JS `String(n)` would: integers without a decimal
/// point, booleans as true/false (bd shouldn't emit bool ids, but be faithful).
private func numberToString(_ n: NSNumber) -> String {
    if CFGetTypeID(n) == CFBooleanGetTypeID() {
        return n.boolValue ? "true" : "false"
    }
    let d = n.doubleValue
    if d == d.rounded() && abs(d) < 9_007_199_254_740_992 {
        return String(Int64(d))
    }
    return String(d)
}

/// List a work folder's bd issues, flagged ready/blocked. Returns
/// `available: false` (never throws) when bd is missing or the folder has no
/// tracker, so the UI can degrade gracefully instead of erroring.
public func getBeads(_ cwd: String) async -> BeadsResult {
    let raw: [[String: Any]]
    do {
        let value = try await bdJson(cwd, ["list", "--limit", "0"])
        // `(await bdJson(...)) ?? []` — null stdout becomes an empty listing.
        raw = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    } catch {
        return BeadsResult(available: false, issues: [], error: describe(error))
    }

    // ready/blocked are best-effort overlays — a failure here just leaves the
    // flags false rather than failing the whole listing. Run concurrently
    // (TS `Promise.all`), each `.catch`-ing to an empty set.
    async let readyTask: Set<String> = {
        do { return idsOf(try await bdJson(cwd, ["ready", "--limit", "1000"])) }
        catch { return [] }
    }()
    async let blockedTask: [String: [String]] = {
        do { return blockersOf(try await bdJson(cwd, ["blocked"])) }
        catch { return [:] }
    }()
    let ready = await readyTask
    let blocked = await blockedTask

    let issues = beadsIssues(raw, ready: ready, blocked: blocked)
    return BeadsResult(available: true, issues: issues)
}

/// Map `bd list --json` rows onto `BeadsIssue`, flagging ready/blocked.
private func beadsIssues(_ raw: [[String: Any]], ready: Set<String>, blocked: [String: [String]]) -> [BeadsIssue] {
    raw
        // Mirror `.filter((r) => r.id)`: drop entries with a falsy id. bd ids
        // are strings, so a missing/null/empty id is the faithful falsy guard.
        .filter { r in
            guard let id = stringify(r["id"]), !id.isEmpty else { return false }
            return true
        }
        .map { r in
            let id = stringify(r["id"]) ?? ""
            return BeadsIssue(
                id: id,
                title: (r["title"] as? String) ?? "",
                status: (r["status"] as? String) ?? "open",
                // `typeof r.priority === "number" ? r.priority : 2`
                priority: intIfNumber(r["priority"]) ?? 2,
                issueType: (r["issue_type"] as? String) ?? "task",
                // `r.parent ?? null` — keep string parents, drop null/missing.
                parent: r["parent"] as? String,
                dependencyCount: intIfNumber(r["dependency_count"]) ?? 0,
                dependentCount: intIfNumber(r["dependent_count"]) ?? 0,
                ready: ready.contains(id),
                blocked: blocked[id] != nil,
                blockedBy: blocked[id] ?? [],
                updatedAt: r["updated_at"] as? String
            )
        }
}

/// The most recently closed issues, newest first: the Beads board's Done column.
/// `bd list` leaves closed issues out by default, so this is its own query.
/// Degrades to an empty list, like the overlays in `getBeads`.
public func getBeadsRecentlyClosed(_ cwd: String, limit: Int = 20) async -> [BeadsIssue] {
    let value = try? await bdJson(cwd, ["list", "--status", "closed", "--sort", "closed",
                                        "--limit", String(limit)])
    let raw = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    return beadsIssues(raw, ready: [], blocked: [:])
}

/// Every child of an epic, closed ones included (`bd list --parent <epic> --all`),
/// with ready/blocked/blockedBy overlaid. Empty when bd is missing or the epic
/// is unknown; the ticket sections come from `EpicTickets.sections`.
public func getEpicTickets(_ cwd: String, epic: String) async -> [BeadsIssue] {
    guard !epic.isEmpty,
          let value = try? await bdJson(cwd, ["list", "--parent", epic, "--all", "--limit", "0"])
    else { return [] }
    async let readyTask = (try? await bdJson(cwd, ["ready", "--limit", "1000"])).map(idsOf) ?? []
    async let blockedTask = (try? await bdJson(cwd, ["blocked"])).map(blockersOf) ?? [:]
    let raw = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    return beadsIssues(raw, ready: await readyTask, blocked: await blockedTask)
}

/// Every issue, closed included, for `EpicTickets.progress` (the Other epics counts).
public func getBeadsAll(_ cwd: String) async -> [BeadsIssue] {
    let value = try? await bdJson(cwd, ["list", "--all", "--limit", "0"])
    let raw = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    return beadsIssues(raw, ready: [], blocked: [:])
}

/// Permanently delete issues (`bd delete <ids> --force`): the Done column's Clear.
/// Returns whether bd accepted it. Never throws.
public func deleteBeadsIssues(_ cwd: String, ids: [String]) async -> Bool {
    guard !ids.isEmpty else { return true }
    // Not `bdJson`: success is the exit code, and delete's stdout needn't be JSON.
    let result = try? await ProcessRunner.capture(
        bdBin(), ["--sandbox", "delete"] + ids + ["--force"],
        cwd: cwd, timeout: beadsTimeoutSec, maxBytes: beadsMaxBuffer)
    return result?.ok == true
}

/// Close one issue (`bd close <id>`): the Tickets tab's "Close epic". Returns whether
/// bd accepted it. Never throws.
public func closeBeadsIssue(_ cwd: String, id: String) async -> Bool {
    guard !id.isEmpty else { return false }
    let result = try? await ProcessRunner.capture(
        bdBin(), ["--sandbox", "close", id], cwd: cwd, timeout: beadsTimeoutSec, maxBytes: beadsMaxBuffer)
    return result?.ok == true
}

/// One issue in full (`bd show <id> --json`): description, both directions of
/// its dependency edges, and comments. `nil` when bd is missing or the id is
/// unknown.
public func getBeadsDetail(_ cwd: String, id: String) async -> BeadsIssueDetail? {
    guard !id.isEmpty, let value = try? await bdJson(cwd, ["show", id]) else { return nil }
    return parseBeadsDetail(value)
}

/// Pure half of `getBeadsDetail`, split out for tests.
public func parseBeadsDetail(_ value: Any?) -> BeadsIssueDetail? {
    guard let r = ((value as? [Any])?.first ?? value) as? [String: Any],
          let id = stringify(r["id"]), !id.isEmpty else { return nil }
    let iso = ISO8601DateFormatter()
    func date(_ v: Any?) -> Date? { (v as? String).flatMap { iso.date(from: $0) } }
    func relations(_ v: Any?) -> [BeadsRelation] {
        ((v as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.compactMap { d in
            guard let rid = stringify(d["id"]) ?? stringify(d["depends_on_id"]), !rid.isEmpty else { return nil }
            return BeadsRelation(id: rid, title: (d["title"] as? String) ?? "",
                                 status: (d["status"] as? String) ?? "",
                                 type: (d["dependency_type"] as? String) ?? (d["type"] as? String) ?? "blocks")
        }
    }
    let comments = ((r["comments"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.map { c in
        BeadsComment(author: (c["author"] as? String) ?? "", text: (c["text"] as? String) ?? "",
                     createdAt: date(c["created_at"]))
    }
    return BeadsIssueDetail(
        id: id, title: (r["title"] as? String) ?? "",
        description: ((r["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        status: (r["status"] as? String) ?? "open", priority: intIfNumber(r["priority"]) ?? 2,
        issueType: (r["issue_type"] as? String) ?? "task", owner: r["owner"] as? String,
        updatedAt: date(r["updated_at"]), closeReason: r["close_reason"] as? String,
        dependencies: relations(r["dependencies"]), dependents: relations(r["dependents"]),
        comments: comments)
}

/// Return an `Int` only when the JSON value is genuinely a number (not a numeric
/// string), mirroring the TS `typeof x === "number"` guard. Booleans are
/// `NSNumber`s in JSONSerialization, so exclude them explicitly.
private func intIfNumber(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.intValue
}

/// Turn a thrown error into the user-facing string the panel shows, mirroring
/// the TS `describe`: ENOENT → "not found"; "no beads database" stderr → no
/// tracker; otherwise the trimmed stderr, then the error message.
private func describe(_ err: Error) -> String {
    guard let e = err as? BdError else {
        return (err as NSError).localizedDescription
    }
    if e.launchFailed { return "bd CLI not found on PATH" }
    let stderr = e.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    if stderr.contains("no beads database") { return "No beads tracker in this folder" }
    return !stderr.isEmpty ? stderr : e.message
}

// MARK: - prompt builder (juancode-sfh)

/// Fetch the full details for a single issue (`bd show <id> --json`), returning
/// its `description` if present. Degrades to `nil` (never throws) when bd is
/// missing or the id is unknown, so callers fall back to the list-only fields.
///
/// `bd show --json` emits an array with a single object; we read `[0].description`.
public func getBeadsDescription(_ cwd: String, id: String) async -> String? {
    guard !id.isEmpty else { return nil }
    do {
        let value = try await bdJson(cwd, ["show", id])
        let first = (value as? [Any])?.first as? [String: Any]
        let desc = (first?["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (desc?.isEmpty ?? true) ? nil : desc
    } catch {
        return nil
    }
}

/// Compose the context blob injected into an agent session when the user picks an
/// issue to "work on". Pure so it can be unit-tested. Template:
/// `Work on <id>: <title>\n\n<description>` — the trailing description block is
/// omitted entirely when there is none, leaving just the one-line `Work on …`.
/// Side-effect-free by design (juancode-sfh): it never mutates the issue's status.
public func issuePrompt(id: String, title: String, description: String? = nil) -> String {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let header = trimmedTitle.isEmpty ? "Work on \(id)" : "Work on \(id): \(trimmedTitle)"
    let body = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return body.isEmpty ? header : "\(header)\n\n\(body)"
}
