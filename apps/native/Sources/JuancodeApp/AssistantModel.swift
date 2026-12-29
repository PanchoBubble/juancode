import Foundation
import Observation
import JuancodeCore

@MainActor @Observable final class AssistantModel {
    private(set) var snapshot: AssistantSnapshot? { didSet { snapshotTag = nil; settleUnsent() } }
    /// The sidecar's ETag for `snapshot`, kept only while `snapshot` is exactly what that load
    /// returned; any other write clears it, so the next poll fetches in full.
    @ObservationIgnored private var snapshotTag: String?
    private(set) var busy = false
    var error: String? {
        didSet { if !settingPollError { pollOwnedError = false } }
    }
    @ObservationIgnored private var settingPollError = false
    @ObservationIgnored private var pollOwnedError = false
    /// True only inside `refresh()`: `busy` also flips on every background reload and would flicker a spinner.
    private(set) var refreshing = false
    var draft = ""
    /// nil until Settings > Assistant has loaded them.
    private(set) var memoryList: AssistantMemories?
    private(set) var memoriesError: String?
    @ObservationIgnored private var memoriesGeneration = UUID()
    enum BriefSection { case chat, brief, inbox, activity }
    var briefSection = BriefSection.chat
    /// The sidecar did not answer the last read. Without it the Assistant has no tools to act with.
    private(set) var sidecarDown = false
    private(set) var failedMessage: String?
    private(set) var sendingText: String?
    private(set) var inboxUpdating = false
    private(set) var sendError: String?
    /// The text of a send that failed, and the messages that were already in the chat before it.
    @ObservationIgnored private var unsent: (text: String, known: Set<String>)?
    var openedItemId: String?
    var reviewingItemId: String?
    @ObservationIgnored private var service: any AssistantService

    @ObservationIgnored private let projectService: any AssistantProjectService
    @ObservationIgnored private var metadataGeneration = UUID()
    @ObservationIgnored private var briefGeneration = UUID()
    @ObservationIgnored private var detailGeneration = UUID()
    private(set) var projects: [AssistantProject] = []
    private(set) var projectsLoading = false
    private(set) var projectsError: String?
    private(set) var selectedProject: String?
    private(set) var projectBrief: AssistantProjectRead<AssistantProjectBoard>?
    private(set) var briefLoading = false
    private(set) var briefError: String?
    private(set) var selectedTicket: String?
    private(set) var projectDetail: AssistantProjectRead<AssistantProjectDetail>?
    private(set) var detailLoading = false
    private(set) var detailError: String?

    func loadProjects() async {
        guard !fixtureMode, !projectsLoading else { return }
        let generation = UUID()
        metadataGeneration = generation
        projectsLoading = true
        projectsError = nil
        do {
            let response = try await projectService.projects()
            guard generation == metadataGeneration else { return }
            guard response.version == 1 else { throw AssistantFailure.invalidAction }
            projects = response.projects
            if let selectedProject, !projects.contains(where: { $0.path == selectedProject }) { selectProject(nil) }
        } catch {
            guard generation == metadataGeneration else { return }
            projectsError = "Couldn't load your projects."
        }
        if generation == metadataGeneration { projectsLoading = false }
    }

    func selectProject(_ path: String?) {
        briefGeneration = UUID()
        closeProjectTicket()
        selectedProject = path.flatMap { path in projects.contains(where: { $0.path == path }) ? path : nil }
        projectBrief = nil
        briefLoading = false
        briefError = nil
    }

    func requestProjectBrief() async {
        guard !fixtureMode, let path = selectedProject else { return }
        let generation = UUID()
        briefGeneration = generation
        closeProjectTicket()
        briefLoading = true
        briefError = nil
        do {
            let response = try await projectService.projectBrief(path)
            guard generation == briefGeneration, selectedProject == path else { return }
            try response.validate(project: path)
            if case .unavailable(let reason) = response.result {
                briefError = reason
            } else {
                guard response.binding != nil else { throw AssistantFailure.invalidAction }
                projectBrief = response
            }
        } catch {
            guard generation == briefGeneration, selectedProject == path else { return }
            briefError = "Couldn't load tickets. Try Refresh."
        }
        if generation == briefGeneration { briefLoading = false }
    }

    var briefIsStale: Bool { projectBrief != nil && (briefLoading || briefError != nil) }

    func closeProjectTicket() {
        detailGeneration = UUID()
        selectedTicket = nil
        projectDetail = nil
        detailError = nil
        detailLoading = false
    }

    func openProjectTicket(_ id: String) async {
        guard !fixtureMode, !briefIsStale, let path = selectedProject,
              let projectBrief, case let .board(_, issues, completed, _) = projectBrief.result,
              (issues + completed).contains(where: { $0.id == id }) else { return }
        let generation = UUID()
        detailGeneration = generation
        selectedTicket = id
        projectDetail = nil
        detailError = nil
        detailLoading = true
        do {
            let response = try await projectService.projectTicket(path, id: id)
            guard generation == detailGeneration, selectedProject == path, selectedTicket == id else { return }
            try response.validate(project: path, ticket: id)
            switch response.result {
            case let .ticket(ticket, _):
                guard ticket.id == id, response.binding != nil else { throw AssistantFailure.invalidAction }
            case let .notFound(missing):
                guard missing == id else { throw AssistantFailure.invalidAction }
            case .unavailable: break
            }
            projectDetail = response
        } catch {
            guard generation == detailGeneration, selectedProject == path, selectedTicket == id else { return }
            detailError = "Couldn't load this ticket. Close and refresh."
        }
        if generation == detailGeneration { detailLoading = false }
    }

    @ObservationIgnored var enableNotifications: (() -> Void)?
    /// Sends a prompt to the Assistant chat session (OracleModel.receiveAsk).
    @ObservationIgnored var handToAgent: ((String) -> Void)?
    /// Cards with a request in flight. Only that card waits, never the board (juancode-c41p).
    private(set) var pendingItems: Set<String> = []
    /// Bumped when a card action changes the snapshot. A background load that began before it is stale.
    private var mutationEpoch = 0

    /// A background reload: drops its result if a card action landed while it was in flight,
    /// so a slow poll cannot put a just-completed card back (juancode-7xnr).
    private func reloadUnlessMutated() async throws {
        let epoch = mutationEpoch
        // nil: unchanged since the snapshot we hold (304), so nothing to decode or redraw.
        let loaded: (snapshot: AssistantSnapshot, tag: String?)?
        do { loaded = try await service.load(ifNoneMatch: snapshotTag) } catch {
            if let code = (error as? URLError)?.code, code != .cancelled, !sidecarDown { sidecarDown = true }
            throw error
        }
        if sidecarDown { sidecarDown = false }
        guard let fresh = loaded else { return }
        if epoch == mutationEpoch { snapshot = fresh.snapshot; snapshotTag = fresh.tag }
    }

    /// A card action shown at once: the card takes `state` now, and gets its old state back,
    /// with the error, if the sidecar refuses. Not `perform`: its busy guard would drop the
    /// click during a background reload. False if refused or already in flight.
    @discardableResult
    func itemAction(_ item: AssistantItem, _ action: AssistantAction, state: String) async -> Bool {
        guard pendingItems.insert(item.id).inserted else { return false }
        defer { pendingItems.remove(item.id) }
        let before = snapshot?.items.first { $0.id == item.id }?.state ?? item.state
        mutationEpoch += 1
        setItemState(item.id, state)
        do {
            let updated = try await service.perform(action)
            mutationEpoch += 1
            snapshot = updated; error = nil; return true
        }
        catch {
            // Roll back only our own guess; a newer snapshot may already hold the real state.
            if snapshot?.items.first(where: { $0.id == item.id })?.state == state { setItemState(item.id, before) }
            self.error = error.localizedDescription
            return false
        }
    }

    private func setItemState(_ id: String, _ state: String) {
        guard let index = snapshot?.items.firstIndex(where: { $0.id == id }) else { return }
        snapshot?.items[index].state = state
    }

    func done(_ item: AssistantItem) async { await itemAction(item, .done(itemId: item.id), state: "completed") }

    /// 'Do it' on a task: the card moves to Agent working at once; the mark is stored by the
    /// sidecar (so it survives a relaunch), and only then is the card handed to the Assistant
    /// chat. A failed mark sends nothing and puts the card back; a card nobody picks up
    /// returns to To do on the sidecar's timeout.
    func doIt(_ item: AssistantItem) async {
        // The live state, not the clicked copy: a second click must not hand it over twice.
        let current = snapshot?.items.first { $0.id == item.id }?.state ?? item.state
        guard let handToAgent, ["proposed", "snoozed"].contains(current),
              await itemAction(item, .start(itemId: item.id), state: "accepted") else { return }
        handToAgent(Self.doItPrompt(item))
    }

    static func doItPrompt(_ item: AssistantItem) -> String {
        let refs = item.sourceRefs.map { "\($0.sourceKind):\($0.externalId)" }.joined(separator: ", ")
        return [
            "Do this task now (\(item.kind), item \(item.id)): \(item.whyNow)",
            refs.isEmpty ? nil : "Sources: \(refs)",
            "Project work goes out through dispatch.",
        ].compactMap { $0 }.joined(separator: "\n")
    }

    /// Pending trust-gate approvals; they ride on the snapshot. `followGateEvents` reloads it the
    /// moment one opens or resolves; the 15 s poll is the fallback.
    var approvals: [AssistantApproval] { snapshot?.approvals ?? [] }
    private(set) var answering: Set<String> = []
    private(set) var activity: [AssistantActivityEntry] = []
    private(set) var activityError: String?
    /// The gate's APPROVAL_WAIT_MS (assistant-gate.ts); the agent's call is denied after this.
    static let approvalWait: TimeInterval = 570
    static let approvalToastPrefix = "assistant-approval."
    @ObservationIgnored private var toasted: Set<String> = []
    /// The approval shown in the in-place sheet (ApprovalSheet), wherever it was opened from.
    var approvalSheet: AssistantApproval?
    /// Opens the sheet for a pending approval; an answered or unknown id opens nothing.
    func reviewApproval(id: String) {
        if let approval = approvals.first(where: { $0.id == id }) { approvalSheet = approval }
    }
    func approvalArgs(_ id: String) async -> String? { try? await service.approvalArgs(id: id) }

    /// Approve / Always allow / Deny. Not `perform`: its busy guard would drop the click during a poll.
    func answer(_ approval: AssistantApproval, decision: String) async {
        await answer(id: approval.id, decision: decision)
    }
    func answer(id: String, decision: String) async {
        guard answering.insert(id).inserted else { return }
        defer { answering.remove(id) }
        do {
            try await service.resolveApproval(id: id, decision: decision)
            error = nil
        } catch { self.error = "That approval already expired or was answered." }
        try? await reloadUnlessMutated()
    }

    /// Hold the sidecar's gate-event stream open for the life of the calling task, reconnecting
    /// after a drop. Not `load()`: its busy guard would drop an event that lands during a poll.
    func followGateEvents(using notifier: AgentNotifier) async {
        while !Task.isCancelled {
            if !fixtureMode {
                try? await service.followGateEvents { [weak self] in
                    guard let self, !self.fixtureMode, (try? await self.reloadUnlessMutated()) != nil else { return }
                    self.toastApprovals(using: notifier)
                }
            }
            await Nap.duration(.seconds(5))
        }
    }

    func loadActivity() async {
        do { activity = try await service.activity(); activityError = nil }
        catch { activityError = "Couldn't load the activity log." }
    }

    /// One toast per new approval; the toast goes away once it is answered or expires.
    func toastApprovals(using notifier: AgentNotifier) {
        let pending = Set(approvals.map(\.id))
        for approval in approvals where toasted.insert(approval.id).inserted {
            notifier.post(sessionId: Self.approvalToastPrefix + approval.id, title: "Assistant needs your approval",
                          subtitle: approval.tool, body: approval.summary, critical: true,
                          category: AgentNotifier.approvalCategory)
        }
        for id in toasted.subtracting(pending) {
            notifier.clear(sessionId: Self.approvalToastPrefix + id)
            toasted.remove(id)
        }
    }

    /// Called on launch/reconnect and periodically while the native surface is mounted.
    /// Reads and receipt actions only: never refreshes a plan or invokes a model.
    func reconcileNotifications(using notifier: AgentNotifier, reveal: () -> Void) async {
        guard !fixtureMode, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await reloadUnlessMutated()
            toastApprovals(using: notifier)
            for response in notifier.assistantResponses {
                let receipt = snapshot?.notifications?.first { $0.id == response.id }
                snapshot = try await service.perform(.notification(id: response.id, action: response.action, until: response.until))
                notifier.acknowledgeAssistant(response)
                notifier.clearAssistant(id: response.id)
                if response.action == "open" || response.action == "review" {
                    openedItemId = nil
                    reviewingItemId = nil
                    if snapshot?.notifications?.contains(where: { $0.id == response.id }) == true,
                       let id = receipt?.itemId, activeItems.contains(where: { $0.id == id }) {
                        openedItemId = id
                        if response.action == "review", activeItems.contains(where: { $0.id == id && $0.kind == "dispatch" }) { reviewingItemId = id }
                    }
                    reveal()
                }
            }
            notifier.reconcileAssistant(validIds: Set(snapshot?.notifications?.map(\.id) ?? []))
            for receipt in snapshot?.notifications ?? [] where receipt.state == "pending" && receipt.deliverable != false {
                let outcome = try await notifier.postAssistant(receipt)
                snapshot = try await service.perform(.notification(id: receipt.id, action: outcome, until: nil))
            }
            if pollOwnedError {
                settingPollError = true
                error = nil
                pollOwnedError = false
                settingPollError = false
            }
        } catch {
            if self.error == nil || pollOwnedError {
                settingPollError = true
                self.error = error.localizedDescription
                pollOwnedError = true
                settingPollError = false
            }
        }
    }

    init(service: any AssistantService = NativeAssistantClient(), projectService: any AssistantProjectService = NativeAssistantClient()) {
        self.service = service
        self.projectService = projectService
    }
    var fixtureMode = false
    func selectFixture(_ fixture: Bool) async {
        guard !busy, sendingText == nil, !inboxUpdating else { return }
        sendError = nil
        failedMessage = nil
        unsent = nil
        selectProject(nil)
        projects = []
        projectsError = nil
        metadataGeneration = UUID()
        projectsLoading = false
        fixtureMode = fixture
        service = fixture ? FixtureAssistantClient() : NativeAssistantClient()
        snapshot = nil; error = nil; draft = ""
        memoryList = nil; memoriesError = nil; memoriesGeneration = UUID()
        await load()
    }
    func refresh() async {
        guard !busy else { return }
        refreshing = true
        defer { refreshing = false }
        if fixtureMode { await load() }
        else { await perform(.refresh(timezone: TimeZone.current.identifier)) }
    }
    func importCall() async {
        guard !fixtureMode, !busy else { return }
        do {
            guard let selection = try AssistantCallImport.select(modelProvider: "the configured constrained Claude CLI/model provider") else { return }
            let scoped = selection.url.startAccessingSecurityScopedResource()
            defer { if scoped { selection.url.stopAccessingSecurityScopedResource() } }
            UserDefaults.standard.set(selection.bookmark, forKey: "assistant.call.bookmark.\(selection.documentId)")
            await perform(.importCall(path: selection.url.path, documentId: selection.documentId, format: selection.url.pathExtension == "json" ? "transcript" : "notes"))
        } catch { self.error = error.localizedDescription }
    }
    func openEvidence(_ url: URL, documentId: String) {
        do {
            guard let bookmark = UserDefaults.standard.data(forKey: "assistant.call.bookmark.\(documentId)") else { throw AssistantFailure.invalidAction }
            try AssistantCallImport.openEvidence(url, bookmark: bookmark)
        } catch { self.error = error.localizedDescription }
    }
    /// My tasks: everything triaged and still open, with an agent or not (Needs you holds agent tasks).
    var tasks: [AssistantItem] {
        let columns = TodayColumn.columns(items: snapshot?.items ?? [], ranked: snapshot?.brief?.itemIds ?? [])
        return (columns[.todo] ?? []) + (columns[.working] ?? [])
    }
    /// The soonest due item still ahead, for "next: …" and "Prep me for …".
    var nextDue: (item: AssistantItem, at: Date)? {
        tasks.compactMap { item in Self.date(item.dueAt).map { (item, $0) } }
            .filter { $0.1 > .now }.min { $0.1 < $1.1 }
    }
    /// The Brief starts fresh each morning: only this conversation's messages since the brief landed.
    var briefMessages: [AssistantMessage] {
        guard let snapshot else { return [] }
        return Self.briefMessages(snapshot.messages, conversationId: snapshot.conversationId,
                                  since: Self.date(snapshot.brief?.generatedAt))
    }
    static func briefMessages(_ messages: [AssistantMessage], conversationId: String, since: Date?,
                              now: Date = .now, calendar: Calendar = .current) -> [AssistantMessage] {
        // Never before today, so a stale brief's `since` can't show yesterday's chat.
        let startOfDay = calendar.startOfDay(for: now)
        let start = max(since ?? startOfDay, startOfDay)
        return messages.filter { m in
            m.conversationId == conversationId && (date(m.createdAt).map { $0 >= start } ?? false)
        }
    }
    /// A chip: sends its words as if typed, keeping whatever is in the composer.
    func say(_ text: String) async {
        await submit(text, fromDraft: false)
    }
    var activeItems: [AssistantItem] {
        snapshot?.items.filter { !["dismissed", "completed"].contains($0.state) } ?? []
    }
    var orderedItems: [AssistantItem] {
        snapshot?.brief?.itemIds.compactMap { id in activeItems.first { $0.id == id } } ?? []
    }
    var unreadNotifications: [AssistantNotificationReceipt] {
        snapshot?.notifications?.filter { $0.read != true } ?? []
    }
    var unreadNotificationCount: Int { unreadNotifications.count }

    func markNotification(_ id: String, read: Bool) async {
        await updateInbox(.notification(id: id, action: read ? "read" : "unread", until: nil))
    }

    func markAllNotificationsRead() async {
        let ids = unreadNotifications.map(\.id)
        guard !ids.isEmpty else { return }
        await updateInbox(.markRead(ids: ids))
    }

    private func updateInbox(_ action: AssistantAction) async {
        guard !inboxUpdating else { return }
        inboxUpdating = true
        defer { inboxUpdating = false }
        mutationEpoch += 1
        do {
            let fresh = try await service.perform(action)
            mutationEpoch += 1
            snapshot?.notifications = fresh.notifications
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    /// Delivered morning-brief receipts (no item), for the bell. The sidecar only keeps the latest
    /// brief's receipt, so this is at most one row, dated by the brief it announced.
    var briefReceipts: [AssistantNotificationReceipt] {
        snapshot?.notifications?.filter { $0.itemId == nil && $0.title == nil && $0.read != true } ?? []
    }
    /// When the current brief landed, for the bell row.
    var briefDate: Date? { Self.date(snapshot?.brief?.generatedAt) }
    var sources: [AssistantCoverage] { snapshot?.coverage ?? snapshot?.brief?.coverage ?? [] }
    /// Whether any source is being read. Unconfigured placeholder rows never count.
    var anySourceOn: Bool {
        sources.contains { $0.accountId != "unconfigured" && ["ok", "partial", "stale"].contains($0.status) }
    }
    var stale: Bool {
        if snapshot?.brief?.coverage.contains(where: { $0.status == "stale" || $0.reason?.hasPrefix("Brief refresh failed") == true }) == true { return true }
        guard let date = Self.date(snapshot?.brief?.generatedAt) else { return false }
        return Date().timeIntervalSince(date) > 86400
    }
    static func date(_ iso: String?) -> Date? {
        iso.flatMap(parseIso8601)
    }
    func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await reloadUnlessMutated(); error = nil }
        catch { self.error = error.localizedDescription }
    }
    /// Only proceed to fresh consent after the old selection's evidence was deleted.
    func resetSourceConsent(_ source: AssistantCoverage) async -> Bool {
        guard !busy else { return false }
        await perform(.source(kind: source.sourceKind, accountId: source.accountId, enabled: false, purge: true))
        return error == nil
    }

    func perform(_ action: AssistantAction) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let updated = try await service.perform(action)
            snapshot = updated
            error = nil
            switch action {
            case .correct, .forget: await loadMemories()
            case let .open(id): openedItemId = id
            case let .reviewDispatch(id): reviewingItemId = id
            case let .source(kind, _, enabled, _):
                if kind == "call" && !enabled {
                    for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("assistant.call.bookmark.") { UserDefaults.standard.removeObject(forKey: key) }
                }
            default: break
            }
        } catch { self.error = error.localizedDescription }
    }
    /// Only the newest load applies, so a slow one cannot bring back a forgotten memory.
    func loadMemories() async {
        let generation = UUID()
        memoriesGeneration = generation
        do {
            let loaded = try await service.memories()
            guard generation == memoriesGeneration else { return }
            if loaded != memoryList { memoryList = loaded }
            memoriesError = nil
        } catch {
            guard generation == memoriesGeneration else { return }
            memoriesError = "Couldn't load memories."
        }
    }

    /// The owner's last message when nothing answered it and no send is under way.
    var unansweredUserMessage: AssistantMessage? {
        guard sendingText == nil, let snapshot,
              let last = snapshot.messages.last(where: { $0.conversationId == snapshot.conversationId }),
              last.role == "user" else { return nil }
        return last
    }

    /// A failed message waits in the composer only until a snapshot shows the sidecar saved it;
    /// from then on it lives in the chat, with Retry.
    private func settleUnsent() {
        guard let unsent, let snapshot, snapshot.messages.contains(where: {
            $0.conversationId == snapshot.conversationId && $0.role == "user"
                && $0.text == unsent.text && !unsent.known.contains($0.id)
        }) else { return }
        self.unsent = nil
        if draft == unsent.text { draft = "" }
        failedMessage = unsent.text
    }

    func send() async { await submit(draft, fromDraft: true) }

    private func submit(_ raw: String, fromDraft: Bool) async {
        // The sidecar saves it trimmed.
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = snapshot?.conversationId, sendingText == nil, !text.isEmpty else { return }
        guard text.utf16.count <= 1600 else {
            sendError = "Shorten this message to 1,600 characters."
            failedMessage = nil
            return
        }
        var known = Set(snapshot?.messages.map(\.id) ?? [])
        // Sending the unanswered message again retries it in place.
        if let last = unansweredUserMessage, last.text == text { known.remove(last.id) }
        unsent = nil
        sendingText = text
        sendError = nil
        failedMessage = nil
        error = nil
        if fromDraft { draft = "" }
        defer { sendingText = nil }
        do {
            let updated = try await service.perform(.message(conversationId: id, text: text))
            mutationEpoch += 1
            snapshot = updated
            guard updated.requestState == nil || updated.requestState == "done" else {
                throw AssistantFailure.invalidAction
            }
        } catch {
            try? await reloadUnlessMutated()
            if fromDraft && draft.isEmpty { draft = text }
            else { failedMessage = text }
            if case let AssistantFailure.refused(reason) = error { sendError = reason }
            else { sendError = "No reply confirmed. Try again." }
            unsent = (text, known)
            settleUnsent()
            self.error = error.localizedDescription
        }
    }

    // MARK: Today feed (juancode-la7e)

    /// Everything the sidecar's notify router was handed (what goes, or would go, to Telegram),
    /// oldest first, until cleared. Empty in fixture mode or when the sidecar is down.
    private(set) var feed: [NotifyFeedEntry] = []

    func loadFeed() async {
        struct List: Decodable { let items: [NotifyFeedEntry] }
        guard !fixtureMode,
              let (data, response) = try? await URLSession.shared.data(from: Self.feedURL),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode(List.self, from: data) else { return }
        let items = list.items.filter { !$0.isDesignNotification }
        if items != feed { feed = items }
    }

    /// Clears these rows (all when nil). The router resolves each, so none escalates to Telegram.
    func clearFeed(_ ids: [String]? = nil) async {
        await postFeed("clear", ids.map { ["ids": $0] } ?? [:])
    }

    /// Turns a row into a Today card; `title` names the session the row is about.
    /// On failure the row stays, with the error above it; Task again retries.
    func feedToTask(_ entry: NotifyFeedEntry, title: String) async {
        guard await postFeed("\(entry.id)/task", ["title": title]) else { return }
        await load()
    }

    @discardableResult private func postFeed(_ path: String, _ body: [String: Any]) async -> Bool {
        var request = URLRequest(url: Self.feedURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        var ok = false
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            ok = (response as? HTTPURLResponse)?.statusCode == 200
            error = ok ? nil : "Couldn't update the feed."
        } catch { self.error = error.localizedDescription }
        await loadFeed()
        return ok
    }

    private static var feedURL: URL { NativeAssistantClient.ownerLocalURL.appendingPathComponent("api/notifications/feed") }
}

/// One row of the router's Today feed (`GET /api/notifications/feed`).
struct NotifyFeedEntry: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String
    let title: String
    let body: String
    let key: String
    let sessionId: String?
    /// ms since epoch.
    let at: Double
    /// Handled elsewhere; the row stays until cleared.
    let resolved: Bool
    enum CodingKeys: String, CodingKey { case id, kind = "class", key, title, body, sessionId, at, resolved }
    /// Old design pings used the general owner router before Design owned its updates.
    var isDesignNotification: Bool {
        key.hasPrefix("owner:matter:") && body.components(separatedBy: "\n").first.map {
            $0.range(of: #"^Design .+ (was updated|has a question for you|needs your review)$"#, options: .regularExpression) != nil
        } == true
    }
    /// The trust-gate approval this row is about, if any (router key `approval:<id>`).
    var approvalId: String? { key.hasPrefix("approval:") ? String(key.dropFirst("approval:".count)) : nil }
}
