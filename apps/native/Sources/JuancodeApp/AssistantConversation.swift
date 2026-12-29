import Foundation
import Observation
import JuancodeClient
import JuancodeCore

/// The Assistant's active conversation: one real CLI session in the Assistant folder.
/// Owned by `OracleModel`, whose `oracleSessionId` names it, so the panel, the floating
/// window and every hand-off talk to the same one.
///
/// The daemon owns the session, its message queue and its transcript, so quitting the app
/// mid-turn loses none of them. This only sends to it and follows it.
@MainActor
@Observable
final class AssistantConversation {
    enum State: Equatable {
        case asleep, waking, idle
        /// `nil`: working, with no tool call open.
        case working(MapCurrentAction?)
        /// The held call, or nil for a prompt only the terminal can answer.
        case needsApproval(AssistantApproval?)
        case failed(String)
    }

    /// A message of yours the transcript does not show yet. It stays here, with its text,
    /// until it does.
    struct Outgoing: Identifiable, Equatable {
        enum Delivery: Equatable {
            case sending
            /// In the daemon's queue, under this row id.
            case queued(String)
            /// Handed to the CLI, not in the transcript yet.
            case sent
            case failed(String)
        }
        let id = UUID()
        /// Nil until the conversation it starts exists.
        fileprivate(set) var sessionId: String?
        let text: String
        var files: [URL] = []
        fileprivate(set) var delivery: Delivery = .sending
        /// Newest transcript record when it was sent (-1: none); its echo comes after it.
        fileprivate var after: Int?
        /// Which new conversation it was typed in, and what that one starts with.
        fileprivate var number = 0
        fileprivate var setup: ChatSetup?

        /// What the CLI gets: the files' paths, then the text.
        var body: String { files.map { shellQuote($0.path) + " " }.joined() + text }
    }

    /// What is typed and not sent yet, shared by every surface that shows the conversation.
    let draft = AssistantDraft()
    private(set) var sessionId: String?
    /// The conversation's prose and tool calls, oldest first, at most `window`.
    private(set) var messages: [ChatTranscript.Message] = []
    private(set) var loaded = false
    /// Why the transcript could not be read, until a read succeeds.
    private(set) var readError: String?
    private var outbox: [Outgoing] = []
    /// The newest rows, for the current tool.
    private var tail: [MapCurrentAction.Record] = []
    /// The message whose conversation is starting.
    private var starting: Outgoing.ID?
    /// Counts new conversations, so a message typed in one never joins another.
    private var number = 0

    @ObservationIgnored private let app: AppModel
    /// Pending trust-gate approvals (`AssistantModel.approvals`).
    @ObservationIgnored var approvals: () -> [AssistantApproval] = { [] }
    @ObservationIgnored var setup: () -> ChatSetup = { ChatSetup(provider: .claude) }
    /// Starts a conversation whose first message is the given text; nil when it could not.
    @ObservationIgnored var start: (String, ChatSetup) async -> String? = { _, _ in nil }
    /// Makes a conversation just started the active one.
    @ObservationIgnored var adopt: (String) -> Void = { _ in }
    /// How long a sent message may take to show in the transcript once the CLI is quiet.
    @ObservationIgnored var echoGraceMs = 30_000

    @ObservationIgnored private var newest: Int?
    /// Newest record the daemon has announced; ahead of `newest` means there is more to read.
    @ObservationIgnored private var announced: Int?
    @ObservationIgnored private var lastEcho: [String: Int] = [:]
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var lane: Task<Bool, Never>?
    @ObservationIgnored private var unsubscribe: [@Sendable () -> Void] = []
    @ObservationIgnored private var folded: (count: Int, last: UInt64?, first: UInt64?, open: Bool, rows: [AssistantRow])?

    static let window = 400
    /// Records read past the gap, so an incremental read overlaps what is already held.
    static let overlap = 20

    init(app: AppModel) {
        self.app = app
        app.onCoreReconnect = { [weak self] in self?.read() }
    }

    // MARK: - Read

    /// Begin another empty conversation; one still starting keeps its own messages.
    func startNew() {
        number += 1
        // A message no conversation was started for stays in view, with its Retry.
        for i in outbox.indices where outbox[i].sessionId == nil && outbox[i].isFailed { outbox[i].number = number }
    }

    /// Make `id` the active conversation. Unsent messages of the previous one are kept.
    func follow(_ id: String?) {
        guard id != sessionId else { return }
        unsubscribe.forEach { $0() }
        unsubscribe = []
        reader?.cancel()
        reader = nil
        sessionId = id
        (messages, tail, loaded, readError) = ([], [], false, nil)
        (newest, announced, folded) = (nil, nil, nil)
        guard let id else { return }
        unsubscribe = [
            app.core.subscribeToolRecords { [weak self] session, rows in
                guard session == id else { return }
                Task { @MainActor in self?.pushed(id, rows) }
            },
            app.core.subscribeQueue(id) { [weak self] rows in
                Task { @MainActor in self?.queueMoved(id, rows) }
            },
        ]
        read()
    }

    /// Transcript rows, folded again only when the messages or the open turn changed.
    var rows: [AssistantRow] {
        let open = switch state { case .working, .needsApproval: true; default: false }
        if let f = folded, f.count == messages.count, f.last == messages.last?.seq, f.first == messages.first?.seq,
           f.open == open { return f.rows }
        let rows = AssistantRow.fold(ChatTranscript.rows(messages, openTurn: open), open: open)
        folded = (messages.count, messages.last?.seq, messages.first?.seq, open, rows)
        return rows
    }

    /// This conversation's messages the transcript does not show yet, in sending order.
    var pending: [Outgoing] {
        outbox.filter { $0.sessionId == sessionId && (sessionId != nil || $0.number == number) }
    }

    private func pushed(_ id: String, _ rows: [MapCurrentAction.Record]) {
        guard id == sessionId else { return }
        if tail != rows { tail = rows }
        guard let seq = rows.last?.seq else { return read() }
        // Records restart at 0 when the daemon finds the transcript in another file.
        if let newest, Int(seq) < newest { self.newest = nil }
        announced = Int(seq)
        if newest != announced { read() }
    }

    /// Read what is missing: the new records, or the whole window when the gap is not covered.
    private func read() {
        guard reader == nil, let id = sessionId else { return }
        reader = Task { [weak self] in
            for attempt in 1... {
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.readOnce(id)
                    guard !Task.isCancelled else { return }
                    if (self.newest ?? -1) >= (self.announced ?? -1) { break }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.readError = error.localizedDescription
                }
                // The next push or reconnect reads again.
                if attempt == 5 { break }
                await Nap.ms(500 * attempt)
            }
            self?.reader = nil
        }
    }

    private func readOnce(_ id: String) async throws {
        let held = newest
        if let held {
            let limit = max(0, (announced ?? held) - held) + Self.overlap
            if limit < Self.window {
                let page = try await app.core.chatMessages(sessionId: id, limit: limit)
                guard id == sessionId, !Task.isCancelled else { return }
                // Overlapping what is held proves no record between was skipped.
                if newest == held, let first = page.first, Int(first.seq) <= held {
                    return take(page.filter { Int($0.seq) > held }, replacing: false)
                }
            }
        }
        let page = try await app.core.chatMessages(sessionId: id, limit: Self.window)
        guard id == sessionId, !Task.isCancelled else { return }
        take(page, replacing: true)
    }

    private func take(_ page: [ChatTranscript.Message], replacing: Bool) {
        if !loaded { loaded = true }
        if readError != nil { readError = nil }
        guard let last = page.last else { return }
        newest = Int(last.seq)
        // Until a push says more (it also carries times), the page's own rows name the tool.
        if replacing || tail.last?.seq.map({ $0 < last.seq }) ?? true {
            tail = page.suffix(12).map {
                .init(role: $0.role, tool: $0.tool,
                      target: $0.role == "toolCall" ? MapCurrentAction.target(input: $0.text) : nil, seq: $0.seq)
            }
        }
        // Thinking and tool output never show in the chat, and are most of the bytes.
        let shown = page.filter { ["user", "assistant", "toolCall"].contains($0.role) }
        if replacing {
            folded = nil
            if messages != shown { messages = shown }
        } else if !shown.isEmpty {
            messages = Array((messages + shown).suffix(Self.window))
        }
        if let id = sessionId { matchEchoes(id, shown) }
    }

    // MARK: - State

    var state: State {
        if let starting, pending.contains(where: { $0.id == starting }) { return .waking }
        guard let id = sessionId else { return .idle }
        // Neither the live handle nor its activity is observable; these change with them.
        _ = (app.sessions.count, app.activity(id))
        if let down = app.coreConnectionDown { return .failed("Not connected to the juancode core: \(down)") }
        if app.revivingIds.contains(id) || app.isActivating(id) { return .waking }
        guard let live = app.liveSession(id) else {
            return app.resumeFailures[id].map(State.failed) ?? .asleep
        }
        // The gate knows a Claude session by its CLI conversation id.
        if let held = approvals().first(where: { $0.sessionId != nil && [id, live.meta.cliSessionId].contains($0.sessionId) }) {
            return .needsApproval(held)
        }
        switch live.activity {
        case .waitingInput: return .needsApproval(nil)
        case .busy: return .working(MapCurrentAction.from(tail, live: true).flatMap { $0.running ? $0 : nil })
        default: return .idle
        }
    }

    /// The CLI went away before it answered your last message.
    var interrupted: Bool {
        guard state == .asleep, pending.isEmpty, let last = messages.last else { return false }
        return switch last.role {
        case "toolCall": true
        case "user": ChatTranscript.note(last.text) == nil && !ChatTranscript.isCompactSummary(last)
            && !last.text.hasPrefix("<local-command-")
        default: false
        }
    }

    // MARK: - Send

    /// Send what is in the composer and empty it; a failure is kept in `pending`, not here.
    func sendDraft() {
        guard draft.canSend else { return }
        let (text, files) = (draft.message, draft.files)
        (draft.text, draft.files, draft.about) = ("", [], nil)
        Task { await send(text, files: files) }
    }

    /// Send to the active conversation, starting one when there is none. Typed straight in
    /// when it is idle; else queued in the daemon, which delivers after the turn or the wake.
    /// False when it was not accepted: the text then stays in `pending`, marked failed.
    @discardableResult
    func send(_ text: String, files: [URL] = []) async -> Bool {
        var item = Outgoing(sessionId: sessionId, text: text, files: files)
        (item.number, item.setup) = (number, setup())
        guard !item.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        outbox.append(item)
        return await deliver(item.id)
    }

    /// Try a failed message again. One the daemon already queued only needs the wake.
    @discardableResult
    func retry(_ id: UUID) async -> Bool {
        guard let item = outbox.first(where: { $0.id == id }) else { return false }
        switch item.delivery {
        case .failed:
            update(id) { $0.delivery = .sending }
            return await deliver(id)
        case .queued: return await wake()
        case .sending, .sent: return false
        }
    }

    /// Drop a message that has not reached the CLI.
    func remove(_ id: UUID) {
        guard let item = outbox.first(where: { $0.id == id }) else { return }
        if case let .queued(row) = item.delivery, let session = item.sessionId {
            app.core.dequeueMessage(session, messageId: row)
        }
        outbox.removeAll { $0.id == id }
    }

    /// Wake the active conversation. A failure is `state`'s reason (`AppModel.resumeFailures`).
    @discardableResult
    func wake() async -> Bool {
        guard let id = sessionId else { return false }
        return await wake(id)
    }

    private func wake(_ id: String) async -> Bool {
        if app.isLive(id) { return true }
        return await app.reactivate(id, quiet: true, settleMs: AppModel.ResumeGrace.settleMs)
    }

    /// The CLI's own interrupt. Never sent to a quiet session, where Esc means something else.
    func stop() {
        guard let id = sessionId, let live = app.liveSession(id), live.activity != .idle else { return }
        live.write(AssistantChatView.stopKeystroke)
    }

    private func deliver(_ id: UUID) async -> Bool {
        // One write at a time, so messages keep their order and never share an input box.
        let previous = lane
        let write = Task { _ = await previous?.value; return await self.write(id) }
        lane = write
        guard await write.value else { return false }
        if let session = outbox.first(where: { $0.id == id })?.sessionId { _ = await wake(session) }
        return true
    }

    private func write(_ id: UUID) async -> Bool {
        guard let item = outbox.first(where: { $0.id == id }) else { return false }
        func fail(_ reason: String) -> Bool { update(id) { $0.delivery = .failed(reason) }; return false }
        if let down = app.coreConnectionDown { return fail("Not connected to the juancode core: \(down)") }

        guard let session = item.sessionId, app.isLive(session) || app.core.session(session) != nil else {
            starting = id
            defer { starting = nil }
            guard let started = await start(item.body, item.setup ?? setup()) else {
                return fail(app.errorMessage ?? "A new conversation could not be started.")
            }
            update(id) { ($0.sessionId, $0.after, $0.delivery) = (started, -1, .sent) }
            // Whatever else was typed while it started belongs to it.
            for i in outbox.indices where outbox[i].sessionId == nil && outbox[i].number == item.number {
                outbox[i].sessionId = started
            }
            // Only for someone still looking at it: never pull them back.
            if item.sessionId == sessionId, item.number == number { adopt(started) }
            awaitEcho(id)
            return true
        }
        let after = await position(session)
        guard outbox.contains(where: { $0.id == id }) else { return false }
        update(id) { ($0.sessionId, $0.after) = (session, after) }

        let ahead = outbox.contains {
            guard $0.sessionId == session, $0.id != id else { return false }
            switch $0.delivery {
            case .queued, .sent: return true
            case .sending, .failed: return false
            }
        }
        if !ahead, let live = app.liveSession(session), live.activity == .idle, app.core.queuedMessages(session).isEmpty {
            update(id) { $0.delivery = .sent }
            let outcome = await withCheckedContinuation { done in
                live.submit(item.body) { done.resume(returning: $0) }
            }
            switch outcome {
            case .delivered: awaitEcho(id); return true
            case let .rejected(reason), let .aborted(reason): return fail(reason)
            }
        }
        do {
            let row = try await app.core.queueMessageConfirmed(session, text: item.body)
            // The queue's snapshot may have moved it on already.
            update(id) { if $0.delivery == .sending { $0.delivery = .queued(row.id) } }
            return true
        } catch {
            // Its snapshot may have landed although the confirmation did not.
            guard outbox.first(where: { $0.id == id })?.delivery == .sending else { return true }
            return fail(error.localizedDescription)
        }
    }

    /// Where `session`'s transcript ends now: -1 when it is empty, nil when unknown.
    private func position(_ session: String) async -> Int? {
        if session == sessionId, loaded { return newest ?? -1 }
        guard let page = try? await app.core.chatMessages(sessionId: session, limit: Self.overlap) else { return nil }
        return page.last.map { Int($0.seq) } ?? -1
    }

    private func update(_ id: UUID, _ change: (inout Outgoing) -> Void) {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        var item = outbox[i]
        change(&item)
        if outbox[i] != item { outbox[i] = item }
    }

    /// The daemon's queue as it stands. A row that left it was typed into the CLI; one this
    /// app did not send (queued before a relaunch, or from the phone) joins the list.
    private func queueMoved(_ session: String, _ rows: [QueuedMessage]) {
        for item in outbox where item.sessionId == session {
            guard case let .queued(row) = item.delivery, !rows.contains(where: { $0.id == row }) else { continue }
            update(item.id) { $0.delivery = .sent }
            awaitEcho(item.id)
        }
        for row in rows where !outbox.contains(where: { $0.delivery == .queued(row.id) }) {
            let mine = outbox.first {
                guard $0.sessionId == session, $0.body == row.text else { return false }
                if case .failed = $0.delivery { return true }
                return $0.delivery == .sending
            }
            if let mine {
                update(mine.id) { $0.delivery = .queued(row.id) }
            } else if ChatTranscript.note(row.text) == nil {
                outbox.append(Outgoing(sessionId: session, text: row.text, delivery: .queued(row.id), after: newest))
            }
        }
    }

    // MARK: - Delivery check

    private func matchEchoes(_ session: String, _ new: [ChatTranscript.Message]) {
        for m in new where m.role == "user" && Int(m.seq) > lastEcho[session] ?? -1 {
            guard ChatTranscript.note(m.text) == nil, let i = outbox.firstIndex(where: {
                guard $0.sessionId == session, Self.echoes(m.text, $0) else { return false }
                if let after = $0.after { return Int(m.seq) > after }
                // Unknown start: never let an old look-alike discard a text that failed.
                if case .queued = $0.delivery { return true }
                return $0.delivery == .sent
            }) else { continue }
            lastEcho[session] = Int(m.seq)
            outbox.remove(at: i)
        }
    }

    /// Whether the transcript's `said` is `item`. The CLI swaps image paths for placeholders
    /// and may wrap a long paste, so only a long text may match as a part.
    nonisolated static func echoes(_ said: String, _ item: Outgoing) -> Bool {
        func flat(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let said = AssistantDraft.withoutProject(said)
        let heard = flat(said), text = flat(item.text)
        if heard == flat(item.body) { return true }
        if text.isEmpty { return said.contains("[Image") || item.files.contains { said.contains($0.lastPathComponent) } }
        return flat(ChatTranscript.images(said).text) == text || (text.count >= 20 && heard.contains(text))
    }

    /// A message handed to the CLI that never shows up in its transcript is reported, not
    /// assumed: it may sit unsubmitted in the input box (juancode-q7ji), and a daemon restart
    /// empties the queue.
    private func awaitEcho(_ id: UUID) {
        guard let item = outbox.first(where: { $0.id == id }) else { return }
        // The CLI's own commands are not recorded as messages.
        if item.files.isEmpty, item.text.hasPrefix("/") || item.text.hasPrefix("!") {
            outbox.removeAll { $0.id == id }
            return
        }
        Task { [weak self, echoGraceMs] in
            while true {
                await Nap.ms(echoGraceMs)
                guard let self, let item = self.outbox.first(where: { $0.id == id }), item.delivery == .sent,
                      let session = item.sessionId else { return }
                if let live = self.app.liveSession(session) {
                    // Codex and OpenCode have no transcript until their conversation id is known.
                    if live.activity == .busy || live.meta.cliSessionId == nil { continue }
                }
                // One look for it, in case the push was lost.
                let page = (try? await self.app.core.chatMessages(sessionId: session, limit: 100)) ?? []
                self.matchEchoes(session, page)
                if session == self.sessionId, let last = page.last, Int(last.seq) > self.newest ?? -1 {
                    self.announced = Int(last.seq)
                    self.read()
                }
                self.update(id) {
                    guard $0.delivery == .sent else { return }
                    $0.delivery = .failed(self.app.resumeFailures[session]
                        ?? "The Assistant never recorded this message. It may still be in the terminal's input box.")
                }
                return
            }
        }
    }
}
