// Saved result association snapshot: ticket, epic, chainParent, chainMembers (optional on older records).
import Foundation


/// The WebSocket wire protocol: tagged unions whose discriminator is the `type`
/// field; every other field sits flat alongside it. Originally a faithful mirror
/// of the (since-deleted) Node server's `protocol.ts` — the shape is preserved so
/// pre-existing clients keep working unchanged.
///
/// The living TS mirror is the oracle sidecar's `apps/oracle-mcp/src/native-events.ts`;
/// keep the two in sync (field names, casing, tags).

// The attention extension is decoded by JuancodeClient/RustCoreAttention.swift:
// `attention.items[].result` is an optional SavedSessionResult (session, chainId,
// chainName, role, messages, output, closedAt); acknowledgeAttention reads its ID.
// Its additive TS mirror lives in attention.ts, imported by native-events.ts.

// MARK: - Client → server

public enum ClientMessage: Sendable {
    /// `dispatchId` marks a create as an Oracle dispatch (sidecar-minted UUID): the
    /// server claims it in the dispatch ledger (dedup vs. the mailbox fallback) and
    /// records a durable `OracleDispatchResult` for the outcome. Nil for ordinary
    /// interactive creates.
    /// `cols`/`rows` are optional: a client with no viewport of its own (the Oracle
    /// dispatch path) omits them and the app boots the CLI at the desktop's real
    /// grid instead of a nominal one it invented.
    /// `model` pins the CLI to one model for this spawn (the Settings/new-session
    /// pin, and the `model` a dispatch line asks for). Nil or empty means the CLI's
    /// own default, which is also what a core without the `spawnModel` capability
    /// does with it.
    /// `preset` names a per-spawn instruction set, gated by `spawnPreset`. A NAME, never
    /// prose: the three CLIs share no mechanism, so one name maps to three (claude
    /// `--append-system-prompt` with a body the core resolves, codex `--profile`,
    /// opencode `--agent`). A name the core cannot resolve is answered with `error`
    /// rather than spawned without it.
    /// `worktreeName` names the tree `isolateWorktree` asks for
    /// (`<repo>-worktrees/<name>`, branch `juancode/<name>`). Absent means the core
    /// names it; a client names it when the name carries meaning, as the desktop's
    /// fan-out does with `<stem>-a`, `<stem>-b`, …
    /// `reclaimSlot` is the yes to a `worktreeReclaimConfirm` error: take the repo's
    /// oldest slot even though its session was updated today, deleting that session.
    case create(provider: String, cwd: String, cols: Int?, rows: Int?,
                initialInput: String?, skipPermissions: Bool?, isolateWorktree: Bool?,
                worktreeName: String?, reclaimSlot: Bool?, model: String?, preset: String?,
                dispatchId: String?, workspaceCheckout: WorkspaceCheckout? = nil)
    /// Join a session's byte stream and fetch its current replay seed. Passing
    /// `cols == 0` or `rows == 0` (typically `0x0`) attaches without resizing the
    /// pty or claiming grid ownership.
    case attach(sessionId: String, cols: Int, rows: Int)
    case reactivate(sessionId: String, cols: Int, rows: Int)
    /// Explicitly reopen the CLI conversation retained in a closed result.
    case reopenResult(sessionId: String, cols: Int, rows: Int)
    /// Restart an exited session as a brand-new CLI conversation under the same
    /// juancode id, discarding the prior one. Its own message rather than a flag on
    /// `reactivate`: reactivate promises the prior conversation back (it needs a
    /// resumable id, answers `unresumable` without one, and carries the persisted
    /// scrollback forward), and a core that ignored such a flag would resume the
    /// conversation the client asked to leave behind and answer `attached` either
    /// way. An unknown `type` is ignored whole, so the silence is legible.
    case restartFresh(sessionId: String, cols: Int, rows: Int)
    /// Adopt an external CLI conversation (one started in a plain terminal) by its
    /// own resumable id, persisting a juancode session row and resuming it live.
    case adoptExternal(provider: String, cliSessionId: String, cwd: String,
                       startMs: Int, cols: Int, rows: Int)
    case setSkipPermissions(sessionId: String, skipPermissions: Bool, cols: Int, rows: Int)
    /// A keystroke / paste for a pty. `seq` is an optional per-connection
    /// monotonic id (juancode-1u3): when present the server replies with a
    /// matching `inputAck` after writing, so the client can buffer unacked input
    /// and resend it on reconnect. Nil for older clients / fire-and-forget writes.
    case input(sessionId: String, data: String, seq: Int?)
    /// Named control keys for a pty — Esc, Ctrl-C, an arrow (juancode-uigs). The
    /// names are resolved to bytes server-side by `NamedKey`, and the bytes go to
    /// the pty RAW: never through bracketed paste, which is the wrapper that makes
    /// `input` literal and is exactly why a remote client could not send a keystroke
    /// before this. `seq` acks like `input`'s does.
    ///
    /// Its own case rather than a flag on `input`, because the two carry different
    /// things — a name to resolve vs. bytes to write — and a core that ignored such a
    /// flag would TYPE "Escape" into the agent's prompt box while answering exactly as
    /// it would have for a real keystroke. An unknown `type` is ignored whole, which
    /// is a silence the client can see (juancode-jlhz), and the capability
    /// `namedKeys` is what a client feature-detects on.
    case key(sessionId: String, keys: [String], seq: Int?)
    /// Resize a pty's grid. `seq` is an optional per-connection monotonic id
    /// (juancode-uz6): when present the server replies with a matching `resizeAck`
    /// reporting whether the grid reached a live pty, so the client can re-assert a
    /// resize dropped because the pty wasn't running yet. Nil for older clients.
    case resize(sessionId: String, cols: Int, rows: Int, seq: Int?)
    case kill(sessionId: String)
    // ── Per-session message queue (oracle-cj3 / juancode-r82) ────────────────────
    /// Watch a session's pending message queue: the server replies with the current
    /// `queue` snapshot and pushes an updated snapshot on every change.
    case subscribeQueue(sessionId: String)
    /// Stop watching a session's message queue.
    case unsubscribeQueue(sessionId: String)
    /// Queue a message to a session for delivery on its next idle. Persisted and
    /// flushed in order; delivered promptly if the session is idle right now.
    case queueMessage(sessionId: String, text: String)
    /// Cancel a still-pending queued message before it's delivered.
    case dequeueMessage(sessionId: String, messageId: String)
    // ── Rendered-screen stream (juancode-a2h.3) ──────────────────────────────────
    /// Opt into the live rendered-screen stream for a session — the cheap,
    /// phone-friendly alternative to the full xterm `output` byte stream. The
    /// server replies immediately with a full snapshot (`screen` with
    /// `reset: true`) and thereafter pushes only the rows that changed
    /// (`reset: false`), coalesced on an ~80ms tick. Read-only: a screen viewer
    /// never participates in grid ownership, so it cannot resize the pty.
    /// Connections that never send this get the byte stream exactly as before.
    case subscribeScreen(sessionId: String)
    /// Stop the live screen stream for a session (the client closed that view).
    case unsubscribeScreen(sessionId: String)
    // ── Global pause (juancode-nizo / juancode-tnxx) ─────────────────────────────
    /// Sleep every live agent session at once and remember the set, so a play
    /// revives exactly it. The remote half of the desktop's pause button, for the
    /// surface you actually want it on: the reason to pause everything is that you
    /// are walking away from the Mac.
    ///
    /// No reply of its own, for the reason `sleepSession` has none: the effect IS
    /// the `pauseState` carrying the new set, followed by each session's
    /// `sessionMeta` (`dormant: true`) and `exit`. A session already asleep is left
    /// out of the set rather than added to it — it is the user's own sleep, not this
    /// pause's to wake — and so is a session that exited on its own.
    case pauseAll
    /// Revive exactly the set the last pause recorded, and clear it. Sessions that
    /// came back on their own meanwhile are skipped, and one that is not in the set
    /// is never woken: a play that resurrected a crashed session would be the same
    /// mistake as reading a kill for a sleep.
    case resumeAll
    /// `line` (1-based) puts a fresh editor's cursor there, as `+N`.
    case openEditor(cwd: String, file: String, line: Int?, cols: Int, rows: Int)
    case openTerminal(cwd: String, cols: Int, rows: Int, requestId: String)
    // ── Tracked-PR registry (juancode-bt2) — keep beside the PR server messages ──
    /// Subscribe to the tracked-PR registry; the server replies with the current
    /// `trackedPrs` snapshot and pushes further updates as they happen.
    case subscribeTrackedPrs
    /// Start tracking `pr` in `cwd` (spawns its driving agent session server-side).
    case trackPr(cwd: String, pr: PullRequest)
    /// Start tracking `pr` in the session `sessionId` names, instead of spawning one
    /// for it: the "Track PR in This Session" path, where the conversation asking is
    /// the one whose branch opened the PR.
    ///
    /// Its own type rather than an optional field on `trackPr`, because a core that
    /// dropped the field would not do nothing — it would spawn a RIVAL agent on the
    /// same branch. An unknown type is ignored whole, which is a silence the client
    /// can see (juancode-jlhz). Gated by `trackPrInSession`.
    case trackPrInSession(cwd: String, pr: PullRequest, sessionId: String)
    /// A GitHub webhook says PR `number` in `repo` (`owner/name`) moved: refresh
    /// every watch it matches, sooner than the poll would. A trigger, not a
    /// payload — the engine re-reads the PR through `gh` — so nothing in the event
    /// is stored or believed, and the HMAC that says GitHub sent it is checked in
    /// the sidecar before anything reaches a socket.
    case prWebhook(repo: String, number: Int)
    /// Stop tracking the PR whose `TrackedPr.key` is `trackedId`.
    case untrackPr(trackedId: String)
    /// Dismiss a surfaced needs-decision notification.
    case resolveTrackNotification(trackedId: String, notificationId: String)
    // ── Chains (juancode-dbo.1) ──────────────────────────────────────────────────
    /// Watch the chains: the whole book (`chains`), then each chain whole (`chain`)
    /// or its removal (`chainRemoved`) as it moves.
    /// `noteMembers`: this client can read a chain member of kind `note`.
    case subscribeChains(noteMembers: Bool = false)
    /// The four chain lifecycle writes, each answered by a `chainResult` to the
    /// asker (echoing `requestId`) and by the change stream to every subscriber.
    case createChain(slug: String, name: String? = nil, requestId: String?)
    case closeChain(slug: String, requestId: String?)
    case reopenChain(slug: String, requestId: String?)
    case deleteChain(slug: String, requestId: String?)
    /// Chains as a workspace (capability `chainWorkspace`, juancode-lrb3.1): pin at
    /// `pinnedAt` epoch ms or unpin with nil; set the brief (nil or blank clears it);
    /// rename (the slug stays). Each answered by a `chainResult`.
    case setChainPinned(slug: String, pinnedAt: Int?, requestId: String?)
    case setChainBrief(slug: String, brief: String?, requestId: String?)
    case renameChain(slug: String, name: String, requestId: String?)
    /// Put an item in chain `slug` (moving it out of any other), or take it out of its
    /// chain when `slug` is nil.
    case setChainMember(kind: ChainMemberKind, ref: String, slug: String?, title: String?,
                        url: String?, ticket: String? = nil, requestId: String?)
    // ── Notes (capability `notes`, juancode-29s.2) ───────────────────────────────
    // The standalone note store, not a chain's notes log. Mirrors native-events.ts.
    /// Every note (`notes`), then each one whole (`note`) as it changes.
    case subscribeNotes
    /// The four requests, each answered by a `noteResult`.
    case getNote(id: String, requestId: String?)
    case searchNotes(query: String?, state: String?, chainId: String?, targetDateFrom: String?,
                     targetDateTo: String?, limit: Int?, offset: Int?, requestId: String?)
    case createNote(fields: NoteFields, requestId: String?)
    /// Full replacement at base `revision`; a stale one is refused with `currentNote`.
    case updateNote(id: String, revision: Int, fields: NoteFields, requestId: String?)
    // ── Session handoff (juancode-u5q) ───────────────────────────────────────────
    /// Put one session to sleep: its pty ends, its row stays `dormant` and resumable.
    /// No reply of its own — the effect is the `sessionMeta` with `dormant: true`.
    /// Gated by `sessionSleep`.
    case sleepSession(sessionId: String)
    /// Record a chain handoff (capability `chainHandoffs`), answered by a
    /// `handoffResult` echoing `requestId`. The sidecar's session handoff writes one
    /// per handoff: old session → successor, the note as `summary`.
    case createHandoff(handoff: ChainHandoff, requestId: String?)
    /// Close a handoff with `closureReason`, answered by a `handoffResult`. Closing a
    /// question to the human (chain_ask) with the answer queues it to the asker, once
    /// (juancode-8oa5.2).
    /// Delivery is reserved as `submitting` before queueing; only `not_sent` may
    /// be recovered. Mirrors native-events.ts Handoff.delivery.
    case closeHandoff(handoffId: String, closureReason: String, requestId: String?)
    /// A well-formed message whose `type` this server doesn't implement — e.g. a
    /// newer client feature, or a TS-only message the embedded server doesn't
    /// support (`subscribeStructured`, `steerMessage`, …). Decoding degrades to
    /// this instead of failing, so an unknown type is silently ignored rather than
    /// killing the message with a spurious "Invalid JSON" (juancode-tgc). Clients
    /// feature-detect via the `serverInfo` capabilities to avoid sending these.
    case unknown(type: String)
}

extension ClientMessage: Decodable {
    private enum K: String, CodingKey {
        case type, provider, cwd, cols, rows, initialInput, skipPermissions, isolateWorktree
        case worktreeName, reclaimSlot, workspaceCheckout
        case sessionId, data, file, line, requestId, cliSessionId, startMs, seq, model, preset
        // Oracle dispatch over WS (juancode-2kz.1).
        case dispatchId
        // Tracked-PR registry (juancode-bt2).
        case pr, trackedId, notificationId, repo, number
        // Per-session message queue (oracle-cj3 / juancode-r82).
        case text, messageId
        // Named control keys (juancode-uigs).
        case keys
        // Chains (juancode-dbo.1).
        case slug, kind, ref, title, url, name, ticket
        // Chains as a workspace (juancode-lrb3.1).
        case pinnedAt, brief
        // Notes (juancode-29s.2).
        case noteMembers, id, body, targetDate, projectCwd, beadsIssueId, chainId, state, revision
        case query, targetDateFrom, targetDateTo, limit, offset
        // Chain handoffs (juancode-u5q).
        case handoff, handoffId, closureReason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "create":
            self = .create(
                provider: try c.decode(String.self, forKey: .provider),
                cwd: try c.decode(String.self, forKey: .cwd),
                cols: try c.decodeIfPresent(Int.self, forKey: .cols),
                rows: try c.decodeIfPresent(Int.self, forKey: .rows),
                initialInput: try c.decodeIfPresent(String.self, forKey: .initialInput),
                skipPermissions: try c.decodeIfPresent(Bool.self, forKey: .skipPermissions),
                isolateWorktree: try c.decodeIfPresent(Bool.self, forKey: .isolateWorktree),
                worktreeName: try c.decodeIfPresent(String.self, forKey: .worktreeName),
                reclaimSlot: try c.decodeIfPresent(Bool.self, forKey: .reclaimSlot),
                model: try c.decodeIfPresent(String.self, forKey: .model),
                preset: try c.decodeIfPresent(String.self, forKey: .preset),
                dispatchId: try c.decodeIfPresent(String.self, forKey: .dispatchId),
                workspaceCheckout: try c.decodeIfPresent(WorkspaceCheckout.self, forKey: .workspaceCheckout)
            )
        case "attach":
            self = .attach(sessionId: try c.decode(String.self, forKey: .sessionId),
                           cols: try c.decode(Int.self, forKey: .cols),
                           rows: try c.decode(Int.self, forKey: .rows))
        case "reactivate":
            self = .reactivate(sessionId: try c.decode(String.self, forKey: .sessionId),
                               cols: try c.decode(Int.self, forKey: .cols),
                               rows: try c.decode(Int.self, forKey: .rows))
        case "reopenResult":
            self = .reopenResult(sessionId: try c.decode(String.self, forKey: .sessionId),
                               cols: try c.decode(Int.self, forKey: .cols),
                               rows: try c.decode(Int.self, forKey: .rows))
        case "restartFresh":
            self = .restartFresh(sessionId: try c.decode(String.self, forKey: .sessionId),
                                 cols: try c.decode(Int.self, forKey: .cols),
                                 rows: try c.decode(Int.self, forKey: .rows))
        case "adoptExternal":
            self = .adoptExternal(provider: try c.decode(String.self, forKey: .provider),
                                  cliSessionId: try c.decode(String.self, forKey: .cliSessionId),
                                  cwd: try c.decode(String.self, forKey: .cwd),
                                  startMs: try c.decode(Int.self, forKey: .startMs),
                                  cols: try c.decode(Int.self, forKey: .cols),
                                  rows: try c.decode(Int.self, forKey: .rows))
        case "setSkipPermissions":
            self = .setSkipPermissions(sessionId: try c.decode(String.self, forKey: .sessionId),
                                       skipPermissions: try c.decode(Bool.self, forKey: .skipPermissions),
                                       cols: try c.decode(Int.self, forKey: .cols),
                                       rows: try c.decode(Int.self, forKey: .rows))
        case "input":
            self = .input(sessionId: try c.decode(String.self, forKey: .sessionId),
                          data: try c.decode(String.self, forKey: .data),
                          seq: try c.decodeIfPresent(Int.self, forKey: .seq))
        case "key":
            self = .key(sessionId: try c.decode(String.self, forKey: .sessionId),
                        keys: try c.decode([String].self, forKey: .keys),
                        seq: try c.decodeIfPresent(Int.self, forKey: .seq))
        case "resize":
            self = .resize(sessionId: try c.decode(String.self, forKey: .sessionId),
                           cols: try c.decode(Int.self, forKey: .cols),
                           rows: try c.decode(Int.self, forKey: .rows),
                           seq: try c.decodeIfPresent(Int.self, forKey: .seq))
        case "kill":
            self = .kill(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "subscribeQueue":
            self = .subscribeQueue(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "unsubscribeQueue":
            self = .unsubscribeQueue(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "queueMessage":
            self = .queueMessage(sessionId: try c.decode(String.self, forKey: .sessionId),
                                 text: try c.decode(String.self, forKey: .text))
        case "dequeueMessage":
            self = .dequeueMessage(sessionId: try c.decode(String.self, forKey: .sessionId),
                                   messageId: try c.decode(String.self, forKey: .messageId))
        case "subscribeScreen":
            self = .subscribeScreen(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "unsubscribeScreen":
            self = .unsubscribeScreen(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "pauseAll":
            self = .pauseAll
        case "resumeAll":
            self = .resumeAll
        case "openEditor":
            self = .openEditor(cwd: try c.decode(String.self, forKey: .cwd),
                               file: try c.decode(String.self, forKey: .file),
                               line: try c.decodeIfPresent(Int.self, forKey: .line),
                               cols: try c.decode(Int.self, forKey: .cols),
                               rows: try c.decode(Int.self, forKey: .rows))
        case "openTerminal":
            self = .openTerminal(cwd: try c.decode(String.self, forKey: .cwd),
                                 cols: try c.decode(Int.self, forKey: .cols),
                                 rows: try c.decode(Int.self, forKey: .rows),
                                 requestId: try c.decode(String.self, forKey: .requestId))
        case "subscribeTrackedPrs":
            self = .subscribeTrackedPrs
        case "trackPr":
            self = .trackPr(cwd: try c.decode(String.self, forKey: .cwd),
                            pr: try c.decode(PullRequest.self, forKey: .pr))
        case "trackPrInSession":
            self = .trackPrInSession(cwd: try c.decode(String.self, forKey: .cwd),
                                     pr: try c.decode(PullRequest.self, forKey: .pr),
                                     sessionId: try c.decode(String.self, forKey: .sessionId))
        case "prWebhook":
            self = .prWebhook(repo: try c.decode(String.self, forKey: .repo),
                              number: try c.decode(Int.self, forKey: .number))
        case "untrackPr":
            self = .untrackPr(trackedId: try c.decode(String.self, forKey: .trackedId))
        case "resolveTrackNotification":
            self = .resolveTrackNotification(trackedId: try c.decode(String.self, forKey: .trackedId),
                                             notificationId: try c.decode(String.self, forKey: .notificationId))
        case "subscribeChains":
            self = .subscribeChains(noteMembers: try c.decodeIfPresent(Bool.self, forKey: .noteMembers) ?? false)
        case "createChain":
            self = .createChain(slug: try c.decode(String.self, forKey: .slug),
                                name: try c.decodeIfPresent(String.self, forKey: .name),
                                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "closeChain":
            self = .closeChain(slug: try c.decode(String.self, forKey: .slug),
                               requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "reopenChain":
            self = .reopenChain(slug: try c.decode(String.self, forKey: .slug),
                                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "deleteChain":
            self = .deleteChain(slug: try c.decode(String.self, forKey: .slug),
                                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "setChainPinned":
            self = .setChainPinned(slug: try c.decode(String.self, forKey: .slug),
                                   pinnedAt: try c.decodeIfPresent(Int.self, forKey: .pinnedAt),
                                   requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "setChainBrief":
            self = .setChainBrief(slug: try c.decode(String.self, forKey: .slug),
                                  brief: try c.decodeIfPresent(String.self, forKey: .brief),
                                  requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "renameChain":
            self = .renameChain(slug: try c.decode(String.self, forKey: .slug),
                                name: try c.decode(String.self, forKey: .name),
                                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "setChainMember":
            // An unknown kind fails the decode rather than degrading to `.unknown`:
            // the sender asked for something specific, and silence would read as a
            // tag that landed.
            self = .setChainMember(kind: try c.decode(ChainMemberKind.self, forKey: .kind),
                                   ref: try c.decode(String.self, forKey: .ref),
                                   slug: try c.decodeIfPresent(String.self, forKey: .slug),
                                   title: try c.decodeIfPresent(String.self, forKey: .title),
                                   url: try c.decodeIfPresent(String.self, forKey: .url),
                                   ticket: try c.decodeIfPresent(String.self, forKey: .ticket),
                                   requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "subscribeNotes":
            self = .subscribeNotes
        case "getNote":
            self = .getNote(id: try c.decode(String.self, forKey: .id),
                            requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "searchNotes":
            self = .searchNotes(query: try c.decodeIfPresent(String.self, forKey: .query),
                                state: try c.decodeIfPresent(String.self, forKey: .state),
                                chainId: try c.decodeIfPresent(String.self, forKey: .chainId),
                                targetDateFrom: try c.decodeIfPresent(String.self, forKey: .targetDateFrom),
                                targetDateTo: try c.decodeIfPresent(String.self, forKey: .targetDateTo),
                                limit: try c.decodeIfPresent(Int.self, forKey: .limit),
                                offset: try c.decodeIfPresent(Int.self, forKey: .offset),
                                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "createNote":
            self = .createNote(fields: try NoteFields(from: decoder),
                               requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "updateNote":
            // A full replacement: every mutable field is written out, null included.
            for key in [K.state, .targetDate, .projectCwd, .beadsIssueId, .chainId] where !c.contains(key) {
                throw DecodingError.keyNotFound(key, .init(codingPath: c.codingPath, debugDescription: "updateNote"))
            }
            self = .updateNote(id: try c.decode(String.self, forKey: .id),
                               revision: try c.decode(Int.self, forKey: .revision),
                               fields: try NoteFields(from: decoder),
                               requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "sleepSession":
            self = .sleepSession(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "createHandoff":
            self = .createHandoff(handoff: try c.decode(ChainHandoff.self, forKey: .handoff),
                                  requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "closeHandoff":
            self = .closeHandoff(handoffId: try c.decode(String.self, forKey: .handoffId),
                                 closureReason: try c.decode(String.self, forKey: .closureReason),
                                 requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        default:
            // Degrade gracefully: a well-formed frame with an unrecognised `type`
            // is tolerated (a newer/other-server feature), not a decode error. Only
            // genuinely malformed JSON still fails to decode (juancode-tgc).
            self = .unknown(type: type)
        }
    }
}

// MARK: - Server → client

/// Current wire-protocol version and the capabilities the embedded native server
/// implements (juancode-tgc). Mirrors `PROTOCOL_VERSION` / `ServerCapability` in the
/// two `protocol.ts` twins. The native server implements a narrower surface than the
/// Node server — notably no `structured`/`screen`/`steer` — so clients feature-detect
/// via `serverInfo` rather than assuming parity.
public enum WireProtocol {
    public static let version = 1

    /// What THIS Swift wire mirror can encode and decode.
    ///
    /// It used to be the in-process Swift core's `serverInfo` list — what that core
    /// promised a client. juancode-nqpm deleted the core, and nothing here answers a
    /// handshake any more: `/ws` is relayed to the daemon, whose own list
    /// (`CAPABILITIES` in `juancoded-server/src/wire.rs`) is the one every client
    /// feature-detects off. This list stayed because `apps/wire-conformance`'s drift
    /// probe reads it: it is how "the Swift side of the wire still speaks every frame
    /// the catalogue describes" is checked on each PR, which matters exactly as much
    /// as it did before — `RustCoreClient` and the relay both encode through this
    /// file.
    public static let capabilities = ["queue", "trackedPrs", "editor", "terminal", "adoptExternal",
                                      "inputAck", "resizeAck", "screen", "sessionMeta", "gridOwner",
                                      "restartFresh", "spawnModel", "spawnPreset",
                                      "isolateWorktree", "globalPause", "trackPrInSession",
                                      "prWebhook", "namedKeys", "chains", "notes"]

    /// Capabilities that describe what this ENDPOINT serves a remote client, not
    /// what the app can ask a core for.
    ///
    /// `globalPause` is the first. The desktop's pause button does not go
    /// through a core frame on either core — it goes through `CoreClient.globalPause`,
    /// the book both surfaces share — so a `CoreCapability` case for it would have
    /// the settings panel report "global pause unavailable" on the Rust core, which
    /// pauses perfectly well. The string exists for the phone, which genuinely cannot
    /// send `pauseAll` to an endpoint that does not serve it. Same reasoning as the
    /// `sessionSleep` / `reaper` string constants on `RustCoreClient`, mirrored.
    ///
    /// `namedKeys` is the second, and for the sharper version of the same reason: the
    /// desktop has a keyboard. It writes an Escape into the pty as the byte it is, so
    /// it sends `input` and never `key`, and nothing in `JuancodeClient` spells that
    /// frame at all. The capability is for a phone, whose alternative is typing the
    /// word "Escape" into the agent's prompt box.
    public static let remoteOnlyCapabilities: Set<String> = ["globalPause", "namedKeys"]
}

public enum ServerMessage: Sendable {
    /// Sent once, immediately on connect, before any other message: the server's
    /// wire-protocol version + implemented capabilities, for client feature
    /// detection (juancode-tgc). `clientId` is this connection's grid-ownership
    /// token, the value that comes back as the `owner` of `gridChange` and
    /// `resizeAck` when this connection holds the grid: without it a client can
    /// see who is driving but not whether that is itself.
    case serverInfo(protocolVersion: Int, capabilities: [String], clientId: String)
    case created(session: SessionMeta)
    /// The client is now on this session, with the redraw that lands its terminal on
    /// the session's current screen.
    ///
    /// `scrollback` is a string of terminal bytes — the shape it has always had — but
    /// since juancode-r5cf it is RECONSTRUCTED from parsed VT state rather than
    /// replayed off the retained byte log, so it is well-formed at any client width
    /// and carries styles, cursor, screen mode, input modes and window title. See
    /// `AttachReplay`. Empty for a session created by this same message pair: there
    /// is nothing to replay yet.
    case attached(sessionId: String, scrollback: String, session: SessionMeta)
    case output(sessionId: String, data: String)
    /// A frame of the live rendered-screen stream (juancode-a2h.3), projected from
    /// the session's headless terminal model — not re-parsed from bytes.
    /// `reset: true` carries the full grid (every row) — sent first after
    /// `subscribeScreen` and again whenever the geometry or screen buffer flips;
    /// `reset: false` carries only the rows that changed since the last frame.
    /// Only sent to connections that opted in via `subscribeScreen`.
    case screen(sessionId: String, reset: Bool, cols: Int, rows: Int,
                cursorX: Int, cursorY: Int, cursorVisible: Bool, alt: Bool,
                lines: [ScreenRowWire])
    /// Acknowledgement that the server wrote an `input` carrying a `seq`
    /// (juancode-1u3) — echoes `sessionId` + `seq` so the client clears that
    /// keystroke from its unacked buffer. Only sent when the input carried a seq.
    case inputAck(sessionId: String, seq: Int)
    /// Acknowledgement that the server processed a `resize` carrying a `seq`
    /// (juancode-uz6). `cols`/`rows` echo the requested grid; `applied` is true only
    /// when the grid reached a live pty (false when it wasn't running yet). The
    /// client re-asserts its latest grid on `applied: false`. `denied` is true when
    /// another client owns the session's shared grid (juancode-1th.1): the resize
    /// was intentionally NOT applied and re-sending it is futile, so the client
    /// stops retrying and renders the pty's actual grid as-is. Only sent when the
    /// resize carried a seq. `owner` is who holds the session's shared grid after
    /// the arbitration, so a denied client learns who to wait for rather than only
    /// that it lost; null for an unclaimed grid and for the unarbitrated ephemeral
    /// editor/terminal ptys.
    case resizeAck(sessionId: String, seq: Int, cols: Int, rows: Int, applied: Bool, denied: Bool,
                   owner: String?)
    /// The arbitrated grid changed hands (juancode-0ckr): a resize was granted, or
    /// an owner let go (its pane was torn down, its connection closed). Broadcast
    /// to every connection, unlike `resizeAck`, which only ever reaches the client
    /// that sent the seq — so a viewer can render "someone else is driving" and
    /// take the pane read-only, and can tell when the grid is free again. `owner`
    /// is null for a release. Also sent once per already-owned session when a
    /// connection opens, so a client that attaches mid-flight starts from the truth
    /// instead of assuming the grid is unclaimed.
    case gridChange(sessionId: String, owner: String?, cols: Int, rows: Int)
    case exit(sessionId: String, exitCode: Int?)
    /// `changes` rides along only on the settle edge that computed it (a turn
    /// finishing over a dirty tree — the same moment the desktop change badge
    /// appears); nil everywhere else, and omitted from the JSON so old clients
    /// ignore it. `dispatchId` is the session's originating Oracle dispatch when
    /// it has one — the sidecar routes lifecycle pings back to the dispatching
    /// chat off it; omitted otherwise so old clients ignore it.
    case activity(sessionId: String, state: SessionActivity, notify: Bool, changes: ChangeStat?,
                  dispatchId: String?)
    /// A session's persisted metadata changed out of band (juancode-0ckr): a title
    /// landed from the CLI-title poll or an OSC window title, the session was
    /// renamed, archived, or flagged dormant. Carries the whole `SessionMeta` —
    /// replace the row wholesale rather than patching fields. `created` and
    /// `attached` remain the snapshot; this is the delta, so a remote client's
    /// sidebar row is not frozen at whatever meta it attached with.
    case sessionMeta(sessionId: String, session: SessionMeta)
    /// A session's current pending message queue (oracle-cj3 / juancode-r82) — sent
    /// on `subscribeQueue` and after every change (queued, delivered, cancelled).
    /// Always the complete ordered list; replace wholesale.
    case queue(sessionId: String, items: [QueuedMessage])
    /// The set a global pause is currently holding asleep (juancode-tnxx) — sent
    /// once per connection right after `serverInfo`, and broadcast to every
    /// connection whenever the set changes, whichever surface changed it. Always the
    /// complete set; replace wholesale. Empty means no pause is in effect, which is
    /// what a client renders its button off: non-empty *is* the paused state.
    case pauseState(paused: [String])
    case editorReady(editorId: String)
    case terminalReady(terminalId: String, requestId: String)
    case unresumable(sessionId: String, reason: String)
    case error(sessionId: String?, message: String)
    // ── Tracked-PR registry (juancode-bt2) — keep beside the PR REST types ───────
    /// The full tracked-PR watch list — sent on `subscribeTrackedPrs` and after
    /// every change/poll. Always the complete set, replace wholesale.
    case trackedPrs(tracked: [TrackedPr])
    /// A single needs-decision escalation fired for a tracked PR (the agent should
    /// NOT auto-apply it) — a ping the client can alert on without diffing the list.
    case trackNotification(trackedId: String, prNumber: Int, notification: TrackNotification)
    // ── Chains (juancode-dbo.1) ──────────────────────────────────────────────────
    /// Every chain, in answer to `subscribeChains`. Replace wholesale.
    case chains(chains: [Chain])
    /// One chain, whole, after it moved. Replace that slug's entry; never a patch.
    case chain(chain: Chain)
    /// A chain was deleted and its members untagged.
    case chainRemoved(slug: String)
    /// The answer to one chain write, to the client that sent it. `error` (a code such
    /// as `chain-exists`) is present exactly when the write did not happen.
    case chainResult(requestId: String?, op: String, slug: String?, error: String?)
    /// Every standalone note, in answer to `subscribeNotes`. Replace wholesale.
    case notes(notes: [Note])
    /// One note, whole, after it changed.
    case note(note: Note)
    /// The answer to one note request. `error` is present exactly when it was refused;
    /// `field` names a `note-invalid` one and `currentNote` comes with `note-conflict`.
    case noteResult(requestId: String?, op: String, note: Note? = nil, notes: [Note]? = nil,
                    total: Int? = nil, error: String? = nil, field: String? = nil,
                    currentNote: Note? = nil)
}

/// Wire shape of a tracked PR (juancode-bt2). A hand-built mirror of `TrackedPr`
/// reduced to what the remote client needs, encoding the badge `state` and
/// notifications explicitly so the JSON matches `TrackedPrInfo` in the protocol.ts
/// twins byte-for-byte (notably `state: "needs_decision"`, snake-cased on the wire,
/// vs. Swift's `TrackState.needsDecision`).
struct TrackedPrWire: Encodable {
    let id: String
    let number: Int
    let title: String
    let branch: String
    let url: String
    let cwd: String
    let sessionId: String
    let state: String
    let checks: PrChecks
    let notifications: [TrackNotification]
    let lastPolledAt: Int?

    init(_ p: TrackedPr) {
        id = p.id; number = p.number; title = p.title; branch = p.branch; url = p.url
        cwd = p.cwd; sessionId = p.sessionId; checks = p.snapshot.checks
        notifications = p.notifications; lastPolledAt = p.lastPolledAt
        switch p.state {
        case .watching: state = "watching"
        case .fixing: state = "fixing"
        case .needsDecision: state = "needs_decision"
        }
    }
}

/// Wire shape of a settled turn's whole-tree change rollup — `ChangeStat` minus
/// its `signature`, which is a desktop-local debounce key remote clients have no
/// use for.
struct ChangeStatWire: Encodable {
    let files: Int
    let additions: Int
    let deletions: Int

    init(_ s: ChangeStat) {
        files = s.files; additions = s.additions; deletions = s.deletions
    }
}

extension ServerMessage: Encodable {
    private enum K: String, CodingKey {
        case type, session, sessionId, scrollback, data, exitCode, state, notify
        case editorId, terminalId, requestId, reason, message
        // Version/capability handshake (juancode-tgc) + the connection's own
        // grid-ownership token.
        case protocolVersion, capabilities, clientId
        // Input acknowledgement (juancode-1u3).
        case seq
        // Resize acknowledgement (juancode-uz6) + grid-ownership deny (juancode-1th.1)
        // and the arbitrated owner behind both (juancode-0ckr).
        case cols, rows, applied, denied, owner
        // Tracked-PR registry (juancode-bt2).
        case tracked, trackedId, prNumber, notification
        // Per-session message queue (oracle-cj3 / juancode-r82).
        case items
        // Global pause (juancode-tnxx).
        case paused
        // Rendered-screen stream (juancode-a2h.3).
        case reset, cursorX, cursorY, cursorVisible, alt, lines
        // Settle-edge change rollup + dispatch correlation on `activity`.
        case changes, dispatchId
        // Chains (juancode-dbo.1).
        case chains, chain, slug, op, ok, error
        // Notes (juancode-29s.2).
        case notes, note, total, field, currentNote
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case let .serverInfo(protocolVersion, capabilities, clientId):
            try c.encode("serverInfo", forKey: .type)
            try c.encode(protocolVersion, forKey: .protocolVersion)
            try c.encode(capabilities, forKey: .capabilities)
            try c.encode(clientId, forKey: .clientId)
        case let .created(session):
            try c.encode("created", forKey: .type)
            try c.encode(session, forKey: .session)
        case let .attached(sessionId, scrollback, session):
            try c.encode("attached", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(scrollback, forKey: .scrollback)
            try c.encode(session, forKey: .session)
        case let .output(sessionId, data):
            try c.encode("output", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(data, forKey: .data)
        case let .screen(sessionId, reset, cols, rows, cursorX, cursorY, cursorVisible, alt, lines):
            try c.encode("screen", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(reset, forKey: .reset)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
            try c.encode(cursorX, forKey: .cursorX)
            try c.encode(cursorY, forKey: .cursorY)
            try c.encode(cursorVisible, forKey: .cursorVisible)
            try c.encode(alt, forKey: .alt)
            try c.encode(lines, forKey: .lines)
        case let .inputAck(sessionId, seq):
            try c.encode("inputAck", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(seq, forKey: .seq)
        case let .resizeAck(sessionId, seq, cols, rows, applied, denied, owner):
            try c.encode("resizeAck", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(seq, forKey: .seq)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
            try c.encode(applied, forKey: .applied)
            try c.encode(denied, forKey: .denied)
            // `owner: string | null` is always present, like `exit.exitCode`: an
            // omitted key and an unclaimed grid must not read the same.
            try c.encode(owner, forKey: .owner)
        case let .gridChange(sessionId, owner, cols, rows):
            try c.encode("gridChange", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(owner, forKey: .owner)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
        case let .exit(sessionId, exitCode):
            try c.encode("exit", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            // `exitCode: number | null` is always present in the TS — emit null,
            // not an omitted key, when there's no code.
            try c.encode(exitCode, forKey: .exitCode)
        case let .activity(sessionId, state, notify, changes, dispatchId):
            try c.encode("activity", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(state, forKey: .state)
            try c.encode(notify, forKey: .notify)
            try c.encodeIfPresent(changes.map(ChangeStatWire.init), forKey: .changes)
            try c.encodeIfPresent(dispatchId, forKey: .dispatchId)
        case let .sessionMeta(sessionId, session):
            try c.encode("sessionMeta", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(session, forKey: .session)
        case let .queue(sessionId, items):
            try c.encode("queue", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(items, forKey: .items)
        case let .pauseState(paused):
            try c.encode("pauseState", forKey: .type)
            // Sorted so two connections that ask at different moments cannot render
            // the same set in two orders, and a golden transcript can assert on it.
            try c.encode(paused.sorted(), forKey: .paused)
        case let .editorReady(editorId):
            try c.encode("editorReady", forKey: .type)
            try c.encode(editorId, forKey: .editorId)
        case let .terminalReady(terminalId, requestId):
            try c.encode("terminalReady", forKey: .type)
            try c.encode(terminalId, forKey: .terminalId)
            try c.encode(requestId, forKey: .requestId)
        case let .unresumable(sessionId, reason):
            try c.encode("unresumable", forKey: .type)
            try c.encode(sessionId, forKey: .sessionId)
            try c.encode(reason, forKey: .reason)
        case let .error(sessionId, message):
            try c.encode("error", forKey: .type)
            // `sessionId?` is optional in the TS — omit when nil.
            try c.encodeIfPresent(sessionId, forKey: .sessionId)
            try c.encode(message, forKey: .message)
        case let .trackedPrs(tracked):
            try c.encode("trackedPrs", forKey: .type)
            try c.encode(tracked.map(TrackedPrWire.init), forKey: .tracked)
        case let .trackNotification(trackedId, prNumber, notification):
            try c.encode("trackNotification", forKey: .type)
            try c.encode(trackedId, forKey: .trackedId)
            try c.encode(prNumber, forKey: .prNumber)
            try c.encode(notification, forKey: .notification)
        case let .chains(chains):
            try c.encode("chains", forKey: .type)
            try c.encode(chains, forKey: .chains)
        case let .chain(chain):
            try c.encode("chain", forKey: .type)
            try c.encode(chain, forKey: .chain)
        case let .chainRemoved(slug):
            try c.encode("chainRemoved", forKey: .type)
            try c.encode(slug, forKey: .slug)
        case let .chainResult(requestId, op, slug, error):
            try c.encode("chainResult", forKey: .type)
            try c.encodeIfPresent(requestId, forKey: .requestId)
            try c.encode(op, forKey: .op)
            try c.encodeIfPresent(slug, forKey: .slug)
            try c.encode(error == nil, forKey: .ok)
            try c.encodeIfPresent(error, forKey: .error)
        case let .notes(notes):
            try c.encode("notes", forKey: .type)
            try c.encode(notes, forKey: .notes)
        case let .note(note):
            try c.encode("note", forKey: .type)
            try c.encode(note, forKey: .note)
        case let .noteResult(requestId, op, note, notes, total, error, field, currentNote):
            try c.encode("noteResult", forKey: .type)
            try c.encodeIfPresent(requestId, forKey: .requestId)
            try c.encode(op, forKey: .op)
            try c.encode(error == nil, forKey: .ok)
            try c.encodeIfPresent(note, forKey: .note)
            try c.encodeIfPresent(notes, forKey: .notes)
            try c.encodeIfPresent(total, forKey: .total)
            try c.encodeIfPresent(error, forKey: .error)
            try c.encodeIfPresent(field, forKey: .field)
            try c.encodeIfPresent(currentNote, forKey: .currentNote)
        }
    }

    /// JSON string for sending over the socket.
    public func jsonString() -> String {
        guard let data = try? JSONEncoder().encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Shared by launcher, durable requests, mailbox and daemon create.
public struct WorkspaceCheckout: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case current, existing, new }
    public var mode: Mode
    public var path: String?
    public var branch: String?
    public var base: String?
    public init(mode: Mode, path: String? = nil, branch: String? = nil, base: String? = nil) {
        self.mode = mode; self.path = path; self.branch = branch; self.base = base
    }
}
