import AppKit
import SwiftUI
import JuancodeCore
import JuancodeClient

// Designs (juancode-st5u.3), shown by the map's Designs tab: every project's design docs
// (`<project>/designs/**/*.fig`), one folder per project, and their frames, read from
// the sidecar's design service. A click draws the frame large over the main area
// (`DesignFrameViewer`).

extension AppModel {
    /// Every project a session lives in, archived ones too: the Designs tab lists them
    /// all, so a design needs no open session in its project.
    /// Worktrees fold into their main checkout: their `designs/` are copies of it, and each
    /// copy would count its docs unseen again (juancode-map-designs-close).
    func computeDesignProjects() -> [String] {
        Array(Set(sessions.map { mainCheckoutFolder(repoRoot(forSession: $0)) })).sorted()
    }
}

/// The frame drawn large in the main area.
struct ShownDesignFrame: Equatable {
    /// The project folder the rail listed it under.
    var project: String
    var path: String
    var docName: String
    var frame: DesignFrame
    /// The screen the frame is a state of; the viewer switches between its states.
    var screen: DesignScreen
}

@MainActor
@Observable
final class DesignsStore {
    private(set) var projects: [String] = []
    /// Docs by project; a project without any is left out.
    private(set) var docs: [String: [DesignDoc]] = [:]
    /// The Architecture tab's topics, kept apart so everything reading `docs` sees only `.fig`s.
    private(set) var architectureDocs: [String: [DesignDoc]] = [:]
    /// What the Architecture tab has open, apart from `shown`: the topic, and each topic's view.
    private(set) var architecturePath: String?
    var architectureViews: [String: String] = [:]
    /// Pages by doc path, as of `fetchedAt[path]`.
    private(set) var pages: [String: [DesignPage]] = [:]
    private(set) var docErrors: [String: String] = [:]
    /// Every listing failed (the sidecar is down, most likely).
    private(set) var error: String?
    private(set) var loaded = false
    /// Keep a palette pick while its frames are loading.
    var requestedPath: String?
    private var lastShown: ShownDesignFrame?
    /// Any navigation clears it (`AppModel.beginNavigationChange`).
    var shown: ShownDesignFrame? {
        didSet {
            if oldValue?.path != shown?.path { selectedComment = nil }
            if let shown {
                lastShown = shown
                requestedPath = nil
                markSeen(shown.path)
            }
        }
    }
    private static let seenKey = "designs.seenMtimeMs"
    private static let baselinedKey = "designs.baselinedProjects"
    private static let hashesKey = "designs.seenContentHashes"
    /// Each doc's `mtimeMs` when the owner last looked at it, plus which projects have had
    /// their initial baseline load. Kept across launches.
    private(set) var seenState = DesignSeenState(
        seen: UserDefaults.standard.dictionary(forKey: DesignsStore.seenKey) as? [String: Double] ?? [:],
        baselinedProjects: Set(UserDefaults.standard.stringArray(forKey: DesignsStore.baselinedKey) ?? []),
        seenHashes: UserDefaults.standard.dictionary(forKey: DesignsStore.hashesKey) as? [String: String] ?? [:]
    )
    var seen: [String: Double] { seenState.seen }
    /// Doc path → the session the owner picked to get its comments (juancode-khpn.1).
    var recipients: [String: String] = [:]
    /// Each doc's last edit by a session, while it is fresh (~5 s): the "is editing" badge and
    /// the layer outline (juancode-r9e3.2).
    private(set) var editing: [String: DesignEvent] = [:]
    /// Each doc's last design tool run by a session, read-only or not: the chat's working row
    /// (juancode-jx9m.10). Activity events land only here.
    private(set) var lastActivity: [String: DesignEvent] = [:]
    /// Whether the sidecar's event stream is connected; the poll lists less often while it is.
    private(set) var streaming = false
    /// Why the live canvas cannot be used (its page did not build, the sidecar is away), or nil.
    private(set) var canvasProblem: String? = "Checking the live canvas…"
    /// Render stamps: a frame's PNG is refetched when its own stamp or its doc's moves, so an
    /// event naming one frame does not refetch the others.
    private(set) var frameStamps: [String: Double] = [:]
    private(set) var docStamps: [String: Double] = [:]
    /// Each doc's design chat (juancode-r9e3.7), and the owner's unsent draft.
    var chats: [String: [DesignChatEntry]] = [:]
    var drafts: [String: DesignDraft] = [:]
    var commentReplies: [String: [String: String]] = [:]
    var selectedComment: String?
    private(set) var commentRevision = 0
    var savingComments: Set<String> = []
    var chatErrors: [String: String] = [:]
    @ObservationIgnored private var fetchedAt: [String: Double] = [:]
    /// The mtime each doc was last known at, by an event or a listing.
    @ObservationIgnored private var knownMtime: [String: Double] = [:]
    /// The rail and the viewer each run `poll` (juancode-rr1a); this keeps it one refresh per period.
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var stream: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored var draftSaves: [String: Task<Void, Never>] = [:]
    let base = NativeAssistantClient.ownerLocalURL
    @ObservationIgnored private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    #if DEBUG
    @ObservationIgnored private var usingFixture = false

    func setListingForTesting(docs: [String: [DesignDoc]], pages: [String: [DesignPage]]) {
        usingFixture = true
        seenState.markAllSeen(in: docs) // Keep fixture paths out of persisted seen state.
        self.docs = docs
        self.pages = pages
    }
    #endif

    func openingFrame(project: String?) -> ShownDesignFrame? {
        Self.openingFrame(project: project, path: requestedPath, last: lastShown,
                          docs: docs, pages: pages, errors: docErrors)
    }

    static func openingFrame(project: String?, path: String?, last: ShownDesignFrame?,
                             docs: [String: [DesignDoc]], pages: [String: [DesignPage]],
                             errors: [String: String]) -> ShownDesignFrame? {
        let candidates = docs.filter { project == nil || $0.key == project }
            .flatMap { folder, docs in docs.map { (folder, $0) } }
            .filter { path == nil || $0.1.path == path }
            .sorted { lhs, rhs in
                let left = lhs.1.path == last?.path ? Double.infinity : lhs.1.mtimeMs
                let right = rhs.1.path == last?.path ? Double.infinity : rhs.1.mtimeMs
                return left > right
            }
        for (folder, doc) in candidates {
            // Wait for the preferred file before opening an older file from a faster fetch.
            guard let pages = pages[doc.path] else {
                if errors[doc.path] == nil { return nil }
                continue
            }
            let screens = pages.flatMap { DesignScreen.group($0.frames) }
            if let last, last.path == doc.path,
               let screen = screens.first(where: { $0.states.contains { $0.id == last.frame.id } }),
               let frame = screen.states.first(where: { $0.id == last.frame.id }) {
                return ShownDesignFrame(project: folder, path: doc.path, docName: doc.name, frame: frame, screen: screen)
            }
            if let screen = screens.first, let frame = screen.states.first {
                return ShownDesignFrame(project: folder, path: doc.path, docName: doc.name, frame: frame, screen: screen)
            }
        }
        return nil
    }

    func frameVersion(_ path: String, _ frame: String) -> Double {
        max(docStamps[path] ?? 0, frameStamps[path + "|" + frame] ?? 0)
    }

    func doc(_ path: String) -> DesignDoc? {
        docs.values.lazy.flatMap { $0 }.first { $0.path == path }
            ?? architectureDocs.values.lazy.flatMap { $0 }.first { $0.path == path }
    }

    /// The picked topic when `project` (nil: any) holds it, else that scope's newest. Its frame is
    /// the picked view; a model with errors has none and still gets a chat.
    func architectureShown(project: String?) -> ShownDesignFrame? {
        let scoped = architectureDocs.filter { project == nil || $0.key == project }
            .flatMap { folder, docs in docs.map { (folder, $0) } }
        guard let (folder, doc) = scoped.first(where: { $0.1.path == architecturePath })
            ?? scoped.max(by: { $0.1.mtimeMs < $1.1.mtimeMs }) else { return nil }
        let views = (pages[doc.path] ?? []).flatMap(\.frames)
        let picked = architectureViews[doc.path] ?? "index"
        let view = views.first { $0.id == picked } ?? views.first
            ?? DesignFrame(id: "", name: "Diagram", width: 0, height: 0)
        return ShownDesignFrame(project: folder, path: doc.path, docName: doc.name, frame: view,
                                screen: DesignScreen.group([view])[0])
    }

    /// Views are read only for the open topic: listing them lays out the whole model.
    func openArchitecture(_ path: String) {
        architecturePath = path
        markSeen(path)
        if pages[path] == nil, let mtime = version(path) { Task { await refetchPages(path, mtime) } }
    }
    func version(_ path: String) -> Double? { doc(path)?.mtimeMs }
    var unseenCount: Int { seenState.unseenCount(in: docs) }
    func unseen(_ doc: DesignDoc) -> Bool { seenState.isUnseen(doc) }
    func isNew(_ doc: DesignDoc) -> Bool { seenState.isNew(doc) }

    private func persistSeenState() {
        UserDefaults.standard.set(seenState.seen, forKey: Self.seenKey)
        UserDefaults.standard.set(Array(seenState.baselinedProjects).sorted(), forKey: Self.baselinedKey)
        UserDefaults.standard.set(seenState.seenHashes, forKey: Self.hashesKey)
    }

    /// Opening a doc (its header or any frame) marks it seen at its current version.
    func markSeen(_ path: String) {
        guard let doc = doc(path), seenState.markSeen(doc) else { return }
        persistSeenState()
    }

    func markAllSeen() {
        if seenState.markAllSeen(in: docs) { persistSeenState() }
    }

    func markSeen(in docs: [String: [DesignDoc]]) {
        if seenState.markAllSeen(in: docs) { persistSeenState() }
    }

    /// Polls every project's doc list until cancelled. A list is a readdir + stat on the
    /// sidecar; a doc's frames are refetched only when its `mtimeMs` moved (juancode-g6gr).
    /// Edits and new docs arrive pushed (`listen`), but a doc that lands through git publishes no
    /// event, so the poll still lists slowly while the stream is up (juancode-md4k), fast while it
    /// is down, and at once on a (re)connect or project change (`lastRefresh` = distantPast).
    func poll(projects: [String]) async {
        #if DEBUG
        if usingFixture { return }
        #endif
        if projects != self.projects {
            self.projects = projects
            lastRefresh = .distantPast
        }
        if stream == nil { stream = Task { [weak self] in await self?.listen() } }
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastRefresh) >= (streaming ? 10 : 2.5) {
                lastRefresh = Date()
                await refresh(projects)
            }
            await Nap.duration(.seconds(3))
        }
    }

    private func refresh(_ projects: [String]) async {
        var listed: [String: [DesignDoc]] = [:]
        var models: [String: [DesignDoc]] = [:]
        var succeeded: Set<String> = []
        var failed = 0
        var failure: String?
        for project in projects {
            do {
                let found: [DesignDoc] = try await get(DesignRoutes.docs(base, project: project))
                succeeded.insert(project)
                let figs = found.filter { !$0.isArchitecture }, topics = found.filter(\.isArchitecture)
                if !figs.isEmpty { listed[project] = figs }
                if !topics.isEmpty { models[project] = topics }
            } catch {
                if Task.isCancelled { return } // a cancelled poll is not a failure; the next one lists again
                failed += 1
                failure = error.localizedDescription
                listed[project] = docs[project] // keep what it listed last time
                models[project] = architectureDocs[project]
            }
        }
        guard projects == self.projects else { return }
        // Reconcile baseline + shown-doc seen state only for projects whose listing succeeded,
        // so a transient failure never baselines a project as empty and post-baseline new .fig
        // files stay unseen until opened.
        var seenChanged = false
        for project in projects where succeeded.contains(project) {
            if seenState.reconcile(project: project, docs: (listed[project] ?? []) + (models[project] ?? []), shownPath: shown?.path) {
                seenChanged = true
            }
        }
        if seenChanged { persistSeenState() }
        // Write on change: an unchanged poll must not wake the observers (the map body).
        if docs != listed { docs = listed }
        if architectureDocs != models { architectureDocs = models }
        let nextError = !projects.isEmpty && failed == projects.count ? failure : nil
        if error != nextError { error = nextError }
        if !loaded { loaded = true }
        let topics = models.values.flatMap { $0 }
        let all = listed.values.flatMap { $0 } + topics.filter { $0.path == architecturePath }
        let paths = Set((all + topics).map(\.path))
        // A change no event explained (another editor, a missed event) re-renders the whole doc.
        for doc in all where knownMtime[doc.path] != doc.mtimeMs {
            knownMtime[doc.path] = doc.mtimeMs
            docStamps[doc.path] = doc.mtimeMs
        }
        if pages.keys.contains(where: { !paths.contains($0) }) { pages = pages.filter { paths.contains($0.key) } }
        fetchedAt = fetchedAt.filter { paths.contains($0.key) }
        if docErrors.keys.contains(where: { !paths.contains($0) }) { docErrors = docErrors.filter { paths.contains($0.key) } }
        for doc in all where fetchedAt[doc.path] != doc.mtimeMs {
            // Marked before the fetch: a broken doc is retried when it changes, not every poll.
            fetchedAt[doc.path] = doc.mtimeMs
            do {
                let p: [DesignPage] = try await get(DesignRoutes.frames(base, path: doc.path))
                pages[doc.path] = p
                if docErrors[doc.path] != nil { docErrors[doc.path] = nil }
            } catch {
                // Cancelled (the rail or viewer went away mid-fetch): unmark so the next poll refetches.
                if Task.isCancelled { fetchedAt[doc.path] = nil; return }
                docErrors[doc.path] = error.localizedDescription
            }
        }
    }

    /// Asks the sidecar whether it has the live canvas page (juancode-wq6i.12).
    func checkCanvas() async {
        struct State: Decodable { var available: Bool; var reason: String? }
        let problem: String?
        do {
            let state: State = try await get(DesignRoutes.canvas(base))
            problem = state.available ? nil : state.reason ?? "The live canvas is unavailable."
        } catch {
            if Task.isCancelled { return }
            // The page rides out a restart by itself; closing it would lose the owner's place.
            if canvasProblem == nil, error is URLError { return }
            problem = "Live canvas unavailable: \(error.localizedDescription)"
        }
        if canvasProblem != problem { canvasProblem = problem }
    }

    // MARK: Pushed changes (juancode-r9e3.2)

    /// Reads the sidecar's design events until the app quits, reconnecting after a drop;
    /// while it is down the poll runs at its fast rate.
    private func listen() async {
        while !Task.isCancelled {
            do {
                let (bytes, response) = try await URLSession.shared.bytes(from: DesignRoutes.events(base))
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                streaming = true
                lastRefresh = .distantPast // catch up on what changed while it was down
                for try await line in bytes.lines {
                    if let e = DesignEvent.parse(sseLine: line) { apply(e) }
                }
            } catch {}
            streaming = false
            await Nap.duration(.seconds(5))
        }
    }

    private func apply(_ e: DesignEvent) {
        if e.kind == "chat" {
            if chats[e.path] != nil { Task { await loadChat(e.path) } }
            return
        }
        if e.sessionId != nil, e.tool != nil { lastActivity[e.path] = e }
        if e.kind == "activity" { return } // nothing changed: no refetch, no relist
        guard let mtime = e.mtimeMs else { return }
        knownMtime[e.path] = mtime
        if e.frames.isEmpty { docStamps[e.path] = mtime }
        for f in e.frames { frameStamps[e.path + "|" + f] = mtime }
        var found = false
        for (project, list) in docs {
            if let i = list.firstIndex(where: { $0.path == e.path }) {
                docs[project]?[i].mtimeMs = mtime
                found = true
            }
        }
        if shown?.path == e.path { markSeen(e.path) }
        if e.kind == "edit", e.sessionId != nil {
            editing[e.path] = e
            Task {
                await Nap.duration(.seconds(5))
                if editing[e.path] == e { editing[e.path] = nil }
            }
        }
        if found {
            // An in-frame edit leaves the frame list as it was: skip the relist round trip.
            let known = Set((pages[e.path] ?? []).flatMap { $0.frames.map(\.id) })
            let listUnchanged = e.relist == false && !e.frames.isEmpty && e.frames.allSatisfy(known.contains)
            if listUnchanged { fetchedAt[e.path] = mtime } else { Task { await refetchPages(e.path, mtime) } }
        } else if DesignDoc.isListable(e.path, projects: projects) {
            scheduleRefresh() // a new doc under a listed project
        }
    }

    private func scheduleRefresh() {
        guard !projects.isEmpty else { return }
        if refreshTask != nil {
            refreshPending = true
            return
        }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.refreshTask = nil }
            repeat {
                self.refreshPending = false
                self.lastRefresh = Date()
                await self.refresh(self.projects)
            } while self.refreshPending && !Task.isCancelled
        }
    }

    /// One frame listing per doc at a time; a newer change while one runs refetches once more.
    @ObservationIgnored private var pagesBusy: Set<String> = []
    @ObservationIgnored private var pagesAgain: Set<String> = []
    private func refetchPages(_ path: String, _ mtime: Double) async {
        guard !pagesBusy.contains(path) else { pagesAgain.insert(path); return }
        pagesBusy.insert(path)
        defer { pagesBusy.remove(path) }
        repeat {
            pagesAgain.remove(path)
            fetchedAt[path] = mtime
            if let p: [DesignPage] = try? await get(DesignRoutes.frames(base, path: path)) { pages[path] = p }
        } while pagesAgain.contains(path)
    }

    /// Opens a frame of a doc by id (a chat pin or edit on another frame).
    func show(path: String, frameId: String) {
        guard let shown, shown.path == path, shown.frame.id != frameId else { return }
        for page in pages[path] ?? [] {
            for screen in DesignScreen.group(page.frames) {
                if let f = screen.states.first(where: { $0.id == frameId }) {
                    self.shown = ShownDesignFrame(project: shown.project, path: path, docName: shown.docName, frame: f, screen: screen)
                    return
                }
            }
        }
    }

    func frameName(_ path: String, _ id: String) -> String? {
        pages[path]?.lazy.flatMap(\.frames).first { $0.id == id }?.name
    }

    /// Shows the screen's next (+1) or previous (-1) state, wrapping; ← / → in the viewer.
    func stepState(_ by: Int) {
        guard let shown, shown.screen.states.count > 1,
              let i = shown.screen.states.firstIndex(of: shown.frame) else { return }
        let n = shown.screen.states.count
        self.shown?.frame = shown.screen.states[((i + by) % n + n) % n]
    }

    /// Removes frames (or a whole Section) from the doc; the next poll lists it without them.
    func deleteFrames(path: String, ids: [String]) async throws {
        try await post(DesignRoutes.deleteFrames(base), ["path": path, "ids": ids])
        if let shown, shown.path == path,
           ids.contains(shown.frame.id) || shown.screen.sectionId.map(ids.contains) == true {
            self.shown = nil
        }
        lastRefresh = .distantPast
    }

    /// Moves the doc to the Trash, closing it if it is on screen.
    func trashDoc(_ path: String) throws {
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
        if shown?.path == path { shown = nil }
    }

    // MARK: Area comments (juancode-st5u.4)

    func comments(path: String, frame: String) async throws -> [DesignComment] {
        try await get(DesignRoutes.comments(base, path: path, frame: frame))
    }

    func addComment(path: String, frame: String, region: DesignRegion, text: String) async throws {
        let r: [String: Double] = ["x": region.x, "y": region.y, "width": region.width, "height": region.height]
        try await post(DesignRoutes.newComment(base), ["path": path, "frame": frame, "region": r, "text": text])
    }

    /// A reply, or a resolve / reopen, as the person at the app.
    func updateComment(path: String, id: String, reply: String? = nil, resolved: Bool? = nil) async throws {
        var body: [String: Any] = ["path": path, "id": id]
        body["reply"] = reply
        body["resolved"] = resolved
        guard savingComments.insert(id).inserted else { return }
        defer { savingComments.remove(id) }
        try await post(DesignRoutes.updateComment(base), body)
        if let reply, commentReplies[path]?[id] == reply { commentReplies[path]?[id] = nil }
        commentRevision += 1
        await loadChat(path)
    }

    /// The owner links the doc to a session (juancode-khpn.7): it gets the doc's messages now,
    /// and after a relaunch, because the sidecar keeps the link like an agent's edit link.
    func link(_ path: String, to sessionId: String) async {
        do {
            try await post(DesignRoutes.linkSession(base), ["path": path, "sessionId": sessionId])
            recipients[path] = sessionId
            for (project, list) in docs {
                if let i = list.firstIndex(where: { $0.path == path }) { docs[project]?[i].recipientId = sessionId }
            }
            for (project, list) in architectureDocs {
                if let i = list.firstIndex(where: { $0.path == path }) { architectureDocs[project]?[i].recipientId = sessionId }
            }
            chatErrors[path] = nil
        } catch {
            chatErrors[path] = "Link not saved: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func post(_ url: URL, _ body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try check(data, response)
        return data
    }

    func get<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await session.data(from: url)
        try check(data, response)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func check(_ data: Data, _ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw DesignsFailure(message: message ?? "HTTP \(http.statusCode)")
        }
    }
}

private struct DesignsFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A frame large in the main area, re-rendered when an edit touches it, with the design
/// chat's pins over it (juancode-r9e3.7): click for a pin or drag a box to add one to the
/// draft. Both entry points use the same list, canvas and conversation. The image is the frame's
/// aspect ratio, so frame coordinates map onto it linearly.
struct DesignFrameViewer: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame
    @State private var threads = DesignThreads()
    @State private var showingComments = false
    private var comments: [DesignComment] {
        threads.items.filter { $0.frame.id == shown.frame.id }.map(\.comment)
    }
    /// Where on the live canvas the composer or a thread opens.
    @State private var canvasAnchor: CGPoint?
    @State private var dragging: (CGPoint, CGPoint)?
    @State private var openThread: String?
    /// The pin selected on the canvas or in the chat ("<message id>|<key>").
    @State private var ownPin: String?
    var pin: Binding<String?>? = nil
    var mapSessions: Set<String>? = nil
    var scope: Binding<Bool?> = .constant(nil)
    @AppStorage("designs.showList") private var viewerList = true
    @AppStorage("agentMap.designs.showList") private var mapList = true
    @State private var overlayList = false
    @State private var component: DesignComponentFocus?

    private var selectedPin: String? {
        get { pin?.wrappedValue ?? ownPin }
        nonmutating set { if let pin { pin.wrappedValue = newValue } else { ownPin = newValue } }
    }
    /// The draft pin whose composer is open on the canvas, by key.
    @State private var composing: String?
    @State private var status: String?
    @State private var confirming: ConfirmDelete?
    /// Relative to the fitted frame; `pan` moves its top-left corner (juancode-nhxm).
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    /// Compare (juancode-y9po.2): a read-only reference state on the left, the active
    /// frame on the right, sharing zoom and pan.
    @State private var comparing = false
    @State private var referenceId: String?
    /// Over the agents map (juancode-l4im.24): the whole-doc canvas's camera; nil fits the doc.
    @State private var docCamera: AgentMapCamera?
    @State private var docDragStart: CGPoint?
    @AppStorage(DesignCanvasSwitch.key) private var liveCanvas = false
    @State private var canvasFits = 0

    private enum ConfirmDelete { case doc, screen }

    private var store: DesignsStore { model.designs }
    private var chat: [DesignChatEntry] { store.chats[shown.path] ?? [] }
    private var pins: [DesignPinRef] {
        DesignChatPins.onCanvas(chat, draft: store.drafts[shown.path], frame: shown.frame.id, selected: selectedPin)
    }
    /// Comment ids the chat owns; the rest are drawn as plain threads.
    private var chatComments: Set<String> {
        Set(chat.flatMap { $0.pins.compactMap(\.commentId) })
    }
    private var otherComments: [DesignComment] { comments.filter { !$0.resolved && !chatComments.contains($0.id) } }
    private var live: Bool { liveCanvas && store.canvasProblem == nil }
    private var fittedView: Bool { zoom == 1 && pan == .zero }
    /// The picked reference, else the first other state (the other one of a pair); nil out
    /// of compare or when no other state is left, which shows the single view.
    private var reference: DesignFrame? {
        guard comparing else { return nil }
        let others = shown.screen.states.filter { $0.id != shown.frame.id }
        return others.first { $0.id == referenceId } ?? others.first
    }
    private static let labelHeight: CGFloat = 30

    var body: some View {
        let f = shown.frame
        let frames = live || showingComments ? docFrames : [f]
        GeometryReader { outer in
            let listWidth = DesignList.width
            let chatWidth: CGFloat = 320
            let canvasMinimum: CGFloat = 480
            let minimum = canvasMinimum + chatWidth
            let fits = outer.size.width >= minimum + listWidth
            let preference = mapSessions == nil ? $viewerList : $mapList
            let visible = fits ? preference.wrappedValue : overlayList
            ScrollView(outer.size.width < minimum ? .horizontal : []) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        header(showList: visible ? nil : {
                            if fits { preference.wrappedValue = true } else { overlayList = true }
                        })
                        Divider()
                        if mapSessions != nil { mapBar }
                        surface
                        if !live, shown.screen.states.count > 1 { stateStrip }
                        if let message = status ?? (showingComments ? nil : threads.error) {
                            Text(message).font(.caption).padding(6)
                        }
                    }
                    .frame(minWidth: canvasMinimum, maxWidth: .infinity)
                    .padding(.leading, visible && fits ? listWidth : 0)
                    .overlay(alignment: .leading) {
                        if visible {
                            DesignList(mapSessions: mapSessions, allProjects: scope,
                                       selectedComponent: component?.id, select: { item in
                                store.show(path: shown.path, frameId: item.frameId)
                                component = DesignComponentFocus(id: item.id, frame: item.frameId)
                                overlayList = false
                                comparing = false
                                zoom = 1
                                pan = .zero
                            }) {
                                preference.wrappedValue = false
                                overlayList = false
                            }
                            .frame(width: listWidth)
                            .shadow(radius: fits ? 0 : 8)
                            .padding(.top, fits ? 0 : 47)
                        }
                    }
                    DesignChatPanel(shown: shown, selected: Binding(get: { selectedPin }, set: { selectedPin = $0 }),
                                    mapStyle: mapSessions != nil, showingComments: $showingComments,
                                    threads: threads)
                        .frame(width: chatWidth, height: outer.size.height, alignment: .top)
                        .overlay(alignment: .leading) { Divider() }
                }
                .frame(width: max(minimum, outer.size.width), height: outer.size.height)
            }
            .onChange(of: fits) { overlayList = false }
            .onChange(of: f.id) {
                overlayList = false
                if component?.frame != f.id { component = nil }
            }
        }
        .background(WorkspaceTheme.panel)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { what in
            Button(what == .doc ? "Move to Trash" : "Delete", role: .destructive) { delete(what) }
        } message: { what in
            Text(what == .doc ? "The file goes to the Trash; restore it from there."
                              : "It is removed from the .fig file on disk.")
        }
        // shortcut: one request per frame on each change; ask the sidecar for the doc's threads at
        // once if docs grow past a few dozen frames.
        .task(id: "\(threadsVersion)|\(store.commentRevision)|\(threads.retry)|\(frames.map(\.id))") {
            if live { await Nap.ms(300) }
            do {
                var found: [DesignFrameThread] = []
                for frame in frames {
                    try Task.checkCancellation()
                    let list = try await store.comments(path: shown.path, frame: frame.id)
                    found += list.map { DesignFrameThread(frame: frame, comment: $0) }
                }
                try Task.checkCancellation()
                threads.items = found
                threads.error = nil
            } catch {
                guard !Task.isCancelled else { return }
                threads.error = "Comments unavailable: \(error.localizedDescription)"
            }
            threads.loaded = true
        }
        // juancode-rr1a: the viewer keeps the doc list polled itself, so an agent's edit
        // or resolve re-renders it with the rail hidden too.
        .task(id: model.designProjects) { await store.poll(projects: model.designProjects) }
        // Same-size states keep the view, so they compare at the same spot.
        // Compare belongs to one screen; entering or leaving it refits.
        .onChange(of: shown.path) { canvasAnchor = nil; threads.items = [] }
        // Once its composer or thread closes, a later one must not open at the old spot.
        .onChange(of: composing == nil && openThread == nil) { _, closed in if closed { canvasAnchor = nil } }
        .onChange(of: "\(shown.path)|\(shown.screen.id)") { comparing = false; referenceId = nil }
        .onChange(of: comparing) { zoom = 1; pan = .zero }
        .onChange(of: live) { canvasAnchor = nil; openThread = nil; composing = nil }
        .onChange(of: store.selectedComment) { _, id in
            if !live { openThread = id }
        }
        .onChange(of: f.id) { old, _ in
            if shown.screen.states.first(where: { $0.id == old }).map({ $0.width != f.width || $0.height != f.height }) ?? true {
                zoom = 1; pan = .zero
            }
        }
    }

    private var surface: some View {
        let f = shown.frame
        let version = store.version(shown.path) ?? 0
        return GeometryReader { geo in
            if live {
                DesignCanvasPane(base: store.base, doc: shown.path, frame: f.id, component: component, touch: canvasTouch, fit: canvasFits,
                                 marks: canvasMarks, onEvent: canvasEvent)
                    .overlay(alignment: .topLeading) { canvasPopover }
            } else if mapSessions != nil, reference == nil {
                docCanvas(geo.size)
            } else if let ref = reference {
                // Both fitted at one scale, so a spacing change reads at its true size.
                let pane = CGSize(width: max((geo.size.width - 1) / 2, 1), height: max(geo.size.height - Self.labelHeight, 1))
                let k = min(fitScale(ref, in: pane), fitScale(f, in: pane))
                HStack(spacing: 0) {
                    paneColumn(ref, label: "Reference", pane: pane, k: k, active: false)
                    Divider()
                    paneColumn(f, label: "Comment here", pane: pane, k: k, active: true)
                }
                .overlay(alignment: .bottom) {
                    zoomPill(linked: true) { factor in
                        zoomAbout(CGPoint(x: pane.width / 2, y: pane.height / 2), by: factor,
                                  origin: origin(f, in: pane, k: k))
                    }
                    .padding(12)
                }
            } else {
                let k = fitScale(f, in: geo.size)
                framePane(f, size: geo.size, k: k, active: true, version: version)
                    .overlay(alignment: .bottomTrailing) {
                        if !fittedView {
                            zoomPill(linked: false) { factor in
                                zoomAbout(CGPoint(x: geo.size.width / 2, y: geo.size.height / 2), by: factor,
                                          origin: origin(f, in: geo.size, k: k))
                            }
                            .padding(12)
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { editingBanner.padding(.top, 12) }
        .overlay(alignment: .bottomLeading) { if mapSessions != nil { mapEscHint.padding(12) } }
        .background(Color.black.opacity(0.25))
        // ⌘0 fits even while the pill is hidden.
        .background {
            Button("Fit") { zoom = 1; pan = .zero; docCamera = nil; canvasFits += 1 }
                .keyboardShortcut("0", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    /// A state under its label in compare: "Now / Reference" or "Proposed / Comment here".
    private func paneColumn(_ frame: DesignFrame, label: String, pane: CGSize, k: CGFloat, active: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(shown.screen.stateName(frame)).fontWeight(.semibold)
                Text("/").foregroundStyle(.tertiary)
                Text(label)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(active ? WorkspaceTheme.accent : .secondary)
            .lineLimit(1)
            .padding(.horizontal, 24).frame(height: Self.labelHeight, alignment: .bottom)
            .accessibilityElement(children: .combine)
            framePane(frame, size: pane, k: k, active: active, version: store.version(shown.path) ?? 0)
                .frame(width: pane.width, height: pane.height)
        }
    }

    /// One frame at `k` view points per design point, centered in `size`, under the shared
    /// zoom and pan. Only the active one takes comments and shows their markers.
    private func framePane(_ frame: DesignFrame, size: CGSize, k: CGFloat, active: Bool, version: Double) -> some View {
        let fit = CGSize(width: max(frame.width * k, 1), height: max(frame.height * k, 1))
        let o = origin(frame, in: size, k: k)
        // Zoomed in, a sharper render (up to 8192 px on the long side) replaces the fitted one.
        // shortcut: one detail level, not tiles; tile renders if frames ever outgrow 8192 px.
        let longest = max(frame.width, frame.height, 1)
        return DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: frame.id,
                                                      scale: zoom > 1.5 ? min(4, 8192 / longest) : min(2, 4096 / longest),
                                                      version: store.frameVersion(shown.path, frame.id)))
            .overlay { if active { GeometryReader { inner in canvas(inner.size) } } }
            .frame(width: fit.width, height: fit.height)
            .scaleEffect(zoom, anchor: .topLeading)
            .offset(x: o.x + pan.width, y: o.y + pan.height)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            // Unscaled and placed by layout, so each popover's arrow lands on its pin
            // and follows it through zoom and pan.
            .overlay(alignment: .topLeading) {
                if active { markers(k: k * zoom, at: CGPoint(x: o.x + pan.width, y: o.y + pan.height)) }
            }
            .onChange(of: selectedPin) { _, id in if active { reveal(id, frame: frame, size: size, k: k) } }
            .overlay {
                DesignZoomEvents(
                    pan: { d in pan.width += d.width; pan.height += d.height },
                    zoom: { factor, p in zoomAbout(p, by: factor, origin: o) })
            }
            .clipped()
    }

    /// Zoom out, the level, zoom in, fit (⌘0). Single view shows it only while the frame is
    /// not fitted; compare always, marked Linked.
    private func zoomPill(linked: Bool, _ step: @escaping (CGFloat) -> Void) -> some View {
        HStack(spacing: 8) {
            Button { step(1 / 1.25) } label: { Image(systemName: "minus") }
                .help("Zoom out").accessibilityLabel("Zoom out")
            Text("\(Int((zoom * 100).rounded()))%").font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
            Button { step(1.25) } label: { Image(systemName: "plus") }
                .help("Zoom in").accessibilityLabel("Zoom in")
            Button { zoom = 1; pan = .zero } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .help("Fit (⌘0). Pinch or ⌘-scroll to zoom, scroll to pan.").accessibilityLabel("Fit")
            if linked {
                Text("Linked").help("Both states zoom and pan together")
            }
        }
        .buttonStyle(.borderless).font(.system(size: 10)).foregroundStyle(.secondary)
        .padding(.horizontal, 8).frame(height: 22)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().stroke(.quaternary))
        .clickCursor()
    }

    // MARK: Canvas header and picture states

    private func header(showList: (() -> Void)?) -> some View {
        let f = shown.frame
        let states = shown.screen.states
        return HStack(spacing: 8) {
            WorkspaceButton(action: { model.openAgentMap() }) { Label("Map", systemImage: "arrow.left") }
                .help("Back to the agents map (Esc)").keyboardShortcut(.cancelAction)
            if let showList {
                Button(action: showList) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain).accessibilityLabel("Show designs").help("Show designs")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(f.name)
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text("\(shown.docName) · \(Int(f.width)) × \(Int(f.height))")
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    .help("\(URL(fileURLWithPath: shown.project).lastPathComponent) › \(shown.path)")
            }
            Spacer(minLength: 0)
            DesignCanvasSwitch().fixedSize()
            Menu {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: shown.path)]) }
                Divider()
                Button("Move \(shown.docName) to Trash…", role: .destructive) { confirming = .doc }
                Button(states.count > 1 ? "Delete \u{201C}\(shown.screen.name)\u{201D} and its states…"
                                        : "Delete \u{201C}\(shown.screen.name)\u{201D}…", role: .destructive) { confirming = .screen }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More actions").accessibilityLabel("More actions")
            Button { store.shown = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Close").clickCursor()
                .accessibilityLabel("Close design frame")
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10).frame(height: 46)
    }

    private var stateStrip: some View {
        let states = shown.screen.states
        return VStack(spacing: 0) {
            Divider()
            sectionHeader("STATES") {
                Text("← →").font(.system(size: 10)).foregroundStyle(.tertiary).help("Switch state (← →)")
                Button(comparing ? "End compare" : "Compare") { comparing.toggle() }
                    .controlSize(.small).clickCursor()
                    .help(comparing ? "Back to the single view of this state"
                                    : "Show another state beside this one, zoomed together")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { ForEach(states) { s in stateCard(s, current: s == shown.frame) } }
                    .padding(.horizontal, 10).padding(.bottom, 8)
            }
        }
    }

    /// A state as a small render over its name: what it looks like before opening it.
    private func stateCard(_ s: DesignFrame, current: Bool) -> some View {
        Button { store.shown?.frame = s } label: {
            VStack(alignment: .leading, spacing: 4) {
                DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: s.id,
                                                       scale: DesignRoutes.scale(fitting: 160, width: s.width),
                                                       version: store.frameVersion(shown.path, s.id)))
                    .aspectRatio(max(s.width, 1) / max(s.height, 1), contentMode: .fit)
                    .frame(width: 64, height: 72)
                    .background(Color.black.opacity(0.2))
                HStack(spacing: 2) {
                    Text(shown.screen.stateName(s)).fontWeight(current ? .semibold : .regular).lineLimit(1)
                    if s == reference { Text("· Ref").foregroundStyle(.secondary) }
                }
                .font(.system(size: 10.5)).frame(width: 64, alignment: .leading)
            }
            .padding(4).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(current ? WorkspaceTheme.selection : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(current ? WorkspaceTheme.accent : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain).clickCursor()
        .help(s == reference ? "\(shown.screen.stateName(s)) (reference)" : shown.screen.stateName(s))
        .accessibilityLabel(shown.screen.stateName(s))
        .accessibilityAddTraits(current ? .isSelected : [])
        .contextMenu {
            if !current { Button("Compare with This State") { referenceId = s.id; comparing = true } }
        }
    }

    // MARK: Over the agents map (juancode-l4im.10, frame 'Designs open')

    /// The map stays mounted underneath, so closing the design lands on it exactly as left.
    private var mapBar: some View {
        let owner = model.designSessionId(shown.path).flatMap { id in model.sessions.first { $0.id == id } }
        return HStack(spacing: 8) {
            Text("Designs › \(URL(fileURLWithPath: shown.project).lastPathComponent) ›").foregroundStyle(.secondary)
            Text(shown.docName).fontWeight(.semibold)
            if let owner {
                // The editing session, one click away: back on the map, travelled to and selected.
                Button {
                    store.shown = nil
                    Task {
                        if await model.reactivate(owner.id) { _ = model.focusAgentMap(owner.id) }
                    }
                } label: {
                    Label("\(owner.title) · on map", systemImage: "circle.fill")
                        .labelStyle(.titleAndIcon).foregroundStyle(WorkspaceTheme.accent)
                }
                .buttonStyle(.borderless)
                .help("Show \(owner.title) on the agents map")
            }
        }
        .font(.system(size: 11.5)).lineLimit(1)
        .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
        .clickCursor()
    }

    private var mapEscHint: some View {
        HStack(spacing: 6) {
            Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            Text("back to the agents map")
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 24)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().stroke(.quaternary))
        .accessibilityHidden(true)
    }

    // MARK: Whole-doc canvas (juancode-l4im.24, frame 'Designs open')

    /// Every screen of the doc on one canvas, its states side by side under its name, with the
    /// map's zoom pill and a minimap of frames. The shown frame is the active tile: it takes
    /// pins and comments as the single view does; a click on another tile makes it active.
    private func docCanvas(_ size: CGSize) -> some View {
        let screens = (store.pages[shown.path] ?? []).flatMap { DesignScreen.group($0.frames) }
        let layout = DesignDocLayout(screens.isEmpty ? [shown.screen] : screens)
        // Clear of the Map bar above and the zoom pill and minimap below.
        let insets = EdgeInsets(top: 56, leading: 24, bottom: 136, trailing: 24)
        let cam = docCamera ?? AgentMapCamera.fit(layout.bounds, in: size, insets: insets)
        let view = CGRect(origin: .zero, size: size)
        let active = layout.tiles.first { $0.frame.id == shown.frame.id }
        func onScreen(_ t: DesignDocLayout.Tile) -> CGRect {
            CGRect(origin: cam.toScreen(t.rect.origin), size: CGSize(width: t.rect.width * cam.zoom, height: t.rect.height * cam.zoom))
        }
        /// Centres `world` unless it is already well inside the view; zoom is kept.
        func reveal(_ world: CGPoint) {
            let p = cam.toScreen(world)
            if view.insetBy(dx: 48, dy: 48).contains(p) { return }
            withAnimation(.easeOut(duration: 0.25)) { docCamera = cam.centred(on: world, in: size) }
        }
        /// Opens on the active screen's row, or on the active state alone when the row would be
        /// smaller than 62%, readable at once; Fit shows the whole doc.
        func focusActive() {
            guard let active else { docCamera = nil; return }
            func fit(_ r: CGRect) -> AgentMapCamera {
                AgentMapCamera.fit(CGRect(x: r.minX, y: r.minY - DesignDocLayout.header, width: r.width,
                                          height: r.height + DesignDocLayout.header), in: size, insets: insets)
            }
            let row = fit(layout.tiles.filter { $0.screen.id == active.screen.id && $0.rect.minY == active.rect.minY }
                .reduce(CGRect.null) { $0.union($1.rect) })
            docCamera = row.zoom >= 0.61 ? row : fit(active.rect)
        }
        let labels = DesignDocLayout.header * cam.zoom >= 40
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 2)
                    .onChanged { v in
                        let start = docDragStart ?? cam.offset
                        docDragStart = start
                        var next = cam
                        next.offset = CGPoint(x: start.x + v.translation.width, y: start.y + v.translation.height)
                        docCamera = next
                    }
                    .onEnded { _ in docDragStart = nil })
            ForEach(layout.tiles.filter { onScreen($0).intersects(view.insetBy(dx: -200, dy: -200)) }) { t in
                let r = onScreen(t), isActive = t.frame.id == shown.frame.id
                // shortcut: two render sizes, not tiles; zoomed past 162% a frame softens.
                let longest = max(t.frame.width, t.frame.height, 1)
                docLabel(t, active: isActive, labels: labels)
                    .offset(x: r.minX, y: r.minY - (labels && t.first ? 42 : 22))
                DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: t.frame.id,
                                                       scale: min(cam.zoom < 0.5 ? 1 : 2, 4096 / longest),
                                                       version: store.frameVersion(shown.path, t.frame.id)))
                    .background(Color.black.opacity(0.2))
                    .overlay { if isActive { GeometryReader { inner in canvas(inner.size) } } }
                    .overlay {
                        if !isActive {
                            Button {
                                store.shown = ShownDesignFrame(project: shown.project, path: shown.path, docName: shown.docName,
                                                               frame: t.frame, screen: t.screen)
                            } label: { Color.clear.contentShape(Rectangle()) }
                            .buttonStyle(.plain).clickCursor()
                            .help("Comment on \(t.screen.name) / \(t.screen.stateName(t.frame))")
                            .accessibilityLabel("\(t.screen.name), \(t.screen.stateName(t.frame))")
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 3)
                        .stroke(isActive ? WorkspaceTheme.accent : Color.white.opacity(0.1), lineWidth: isActive ? 1.5 : 1))
                    .frame(width: max(r.width, 1), height: max(r.height, 1))
                    .offset(x: r.minX, y: r.minY)
            }
            if let active { markers(k: cam.zoom, at: cam.toScreen(active.rect.origin)) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .overlay {
            DesignZoomEvents(
                pan: { d in
                    var next = cam
                    next.offset = CGPoint(x: cam.offset.x + d.width, y: cam.offset.y + d.height)
                    docCamera = next
                },
                zoom: { factor, p in
                    var next = cam
                    next.setZoom(cam.zoom * factor, around: p)
                    docCamera = next
                })
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(alignment: .bottom, spacing: 8) {
                AgentMapZoomPill(camera: cam, size: size, set: { docCamera = $0 }, fitHelp: "Show every frame (⌘0)") { docCamera = nil }
                AgentMapMinimap(bounds: layout.bounds, camera: cam, viewSize: size,
                                moveTo: { docCamera = cam.centred(on: $0, in: size) }) { ctx, t in
                    for tile in layout.tiles {
                        let r = tile.rect.applying(t)
                        ctx.fill(Path(r), with: .color(.white.opacity(0.16)))
                        if tile.frame.id == active?.frame.id {
                            ctx.stroke(Path(r.insetBy(dx: -1, dy: -1)), with: .color(.accentColor), lineWidth: 1.5)
                        }
                    }
                }
            }
            .padding(12)
        }
        .onAppear(perform: focusActive)
        // A state switched from the inspector, the chat or ← →: travel to it.
        .onChange(of: shown.frame.id) { if let active { reveal(CGPoint(x: active.rect.midX, y: active.rect.midY)) } }
        .onChange(of: selectedPin) { _, id in
            if let active, let r = pins.first(where: { $0.id == id })?.pin.region {
                reveal(CGPoint(x: active.rect.minX + r.x, y: active.rect.minY + r.y))
            }
        }
        .onChange(of: component) {
            if component != nil { focusActive() }
        }
        .onChange(of: shown.path) { focusActive() }
    }

    /// A tile's caption, in screen points so it reads at any zoom: the screen's name and size
    /// over its first state, then the state's name. Zoomed far out only screen names show.
    private func docLabel(_ t: DesignDocLayout.Tile, active: Bool, labels: Bool) -> some View {
        let multi = t.screen.states.count > 1
        return VStack(alignment: .leading, spacing: 4) {
            if t.first {
                HStack(spacing: 6) {
                    Text(t.screen.name).font(.system(size: 13, weight: .semibold))
                    if labels {
                        Text(multi ? "\(t.screen.states.count) states · \(Int(t.frame.width)) × \(Int(t.frame.height))"
                                   : "\(Int(t.frame.width)) × \(Int(t.frame.height))")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                }
            }
            if labels, multi {
                Text("\(t.screen.name) / \(t.screen.stateName(t.frame))").font(.system(size: 10.5))
                    .foregroundStyle(active ? WorkspaceTheme.accent : .secondary)
            }
        }
        .lineLimit(1).fixedSize()
        .allowsHitTesting(false)
    }

    // MARK: Marks on the live canvas (juancode-wq6i.13)

    private var docFrames: [DesignFrame] { (store.pages[shown.path] ?? []).flatMap(\.frames) }
    private var threadsVersion: Double {
        max(store.version(shown.path) ?? 0, docFrames.map { store.frameVersion(shown.path, $0.id) }.max() ?? 0)
    }
    private var livePins: [DesignPinRef] {
        docFrames.flatMap {
            DesignChatPins.onCanvas(chat, draft: store.drafts[shown.path], frame: $0.id, selected: selectedPin)
        }
    }
    /// Open threads made outside the chat, numbered within their frame as the picture view does.
    private var liveThreads: [(number: Int, thread: DesignFrameThread)] {
        let open = threads.items.filter { !$0.comment.resolved && !chatComments.contains($0.comment.id) }
        return Dictionary(grouping: open, by: \.frame.id).values.flatMap { $0.enumerated().map { ($0 + 1, $1) } }
    }

    private var canvasMarks: DesignCanvasMarks {
        DesignCanvasMarks.of(
            frames: docFrames.map(\.id), pins: livePins,
            threads: liveThreads.sorted { $0.thread.id < $1.thread.id },
            selected: selectedPin ?? store.selectedComment ?? "")
    }

    private func canvasEvent(_ event: DesignCanvasEvent) {
        switch event {
        case .pin(let frame, let x, let y, let width, let height, let nodes, let at):
            canvasAnchor = at
            addPin(DesignRegion(x: x, y: y, width: width, height: height), frame: frame, nodes: nodes)
        case .view: break // the architecture page's
        case .open(let id, let at):
            canvasAnchor = at
            openThread = nil
            composing = nil
            if let p = livePins.first(where: { $0.id == id }) {
                pick(p)
            } else {
                selectedPin = nil
                store.selectedComment = id
                openThread = id
            }
        }
    }

    private func pick(_ p: DesignPinRef) {
        selectedPin = p.id
        store.selectedComment = p.pin.commentId
        openThread = p.pin.commentId
        composing = p.entryId == nil ? p.pin.key : nil
    }

    /// The draft pin's composer or a thread's replies, at the spot on the canvas.
    @ViewBuilder private var canvasPopover: some View {
        if let at = canvasAnchor {
            let draft = livePins.first { $0.entryId == nil && $0.pin.key == composing }
            let thread = threads.items.first { $0.id == openThread }
            let number = livePins.first { $0.id == selectedPin }?.number
                ?? liveThreads.first { $0.thread.id == openThread }?.number
            Color.clear.frame(width: 1, height: 1)
                .popover(isPresented: Binding(get: { draft != nil || thread != nil },
                                              set: { if !$0 { canvasAnchor = nil; composing = nil; openThread = nil } }),
                         arrowEdge: .trailing) {
                    if let draft { pinComposer(draft) } else if let thread, let number { self.thread(thread.comment, number: number) }
                }
                .position(x: at.x, y: at.y)
                .allowsHitTesting(false)
        }
    }

    /// The layers an agent's last call touched, under its session's name.
    private var canvasTouch: DesignCanvasTouch? {
        guard let e = store.editing[shown.path], let id = e.sessionId else { return nil }
        return DesignCanvasTouch(ids: e.nodes.map(\.id), who: editorName(id), at: e.at)
    }

    private func editorName(_ id: String) -> String { model.sessions.first { $0.id == id }?.title ?? "An agent" }

    /// "<session> is editing <frame>" for a few seconds after an agent's last edit.
    @ViewBuilder private var editingBanner: some View {
        if let e = store.editing[shown.path], let id = e.sessionId {
            let who = editorName(id)
            let frame = e.frames.first.flatMap { store.frameName(shown.path, $0) } ?? shown.docName
            HStack(spacing: 6) {
                Circle().fill(WorkspaceTheme.inProgress).frame(width: 6, height: 6)
                Text("\(who) is editing \(frame)").fontWeight(.semibold)
            }
            .font(.system(size: 11.5)).foregroundStyle(WorkspaceTheme.inProgress)
            .padding(.horizontal, 12).frame(height: 26)
            .background(Capsule().fill(WorkspaceTheme.inProgress.opacity(0.15)))
            .transition(.opacity)
        }
    }

    private func sectionHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, 10).frame(height: 30)
    }

    // MARK: Canvas

    /// View points per design point that fit `frame`, aspect kept, inside `size` less a 24 pt margin.
    private func fitScale(_ frame: DesignFrame, in size: CGSize) -> CGFloat {
        max(min((size.width - 48) / max(frame.width, 1), (size.height - 48) / max(frame.height, 1)), 0.001)
    }

    /// Where `frame` at scale `k` sits, centered in `size`, before zoom and pan.
    private func origin(_ frame: DesignFrame, in size: CGSize, k: CGFloat) -> CGPoint {
        CGPoint(x: (size.width - frame.width * k) / 2, y: (size.height - frame.height * k) / 2)
    }

    /// Pans a selected pin lying outside the view (zoomed in) to its middle; zoom is kept.
    private func reveal(_ id: String?, frame: DesignFrame, size: CGSize, k: CGFloat) {
        guard let r = pins.first(where: { $0.id == id })?.pin.region else { return }
        let o = origin(frame, in: size, k: k)
        let (x, y) = (r.x * k * zoom, r.y * k * zoom)
        let at = CGPoint(x: o.x + pan.width + x, y: o.y + pan.height + y)
        if at.x >= 24, at.x <= size.width - 24, at.y >= 24, at.y <= size.height - 24 { return }
        withAnimation(.easeOut(duration: 0.25)) {
            pan = CGSize(width: size.width / 2 - o.x - x, height: size.height / 2 - o.y - y)
        }
    }

    /// Zooms about `p` (container points), keeping the design point under it in place.
    private func zoomAbout(_ p: CGPoint, by factor: CGFloat, origin: CGPoint) {
        let next = min(max(zoom * factor, 0.25), 16)
        let r = next / zoom
        pan = CGSize(width: p.x - origin.x - (p.x - origin.x - pan.width) * r,
                     height: p.y - origin.y - (p.y - origin.y - pan.height) * r)
        zoom = next
    }

    private func canvas(_ size: CGSize) -> some View {
        let k = size.width / max(shown.frame.width, 1) // view points per design point
        let outline = store.editing[shown.path]?.nodes.filter { $0.frameId == shown.frame.id } ?? []
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { dragging = ($0.startLocation, $0.location) }
                    .onEnded { v in
                        dragging = nil
                        addPin(region(v.startLocation, v.location, size: size, k: k))
                    })
            ForEach(pins) { p in
                box(p.pin.region, k: k, color: p.state == "addressed" ? .secondary : .accentColor, dashed: p.state == "draft")
            }
            ForEach(otherComments) { c in box(c.region, k: k, color: .orange) }
            // The layers the agent's last call touched: its presence, fading with the badge.
            ForEach(outline, id: \.id) { n in
                Rectangle().stroke(WorkspaceTheme.inProgress, lineWidth: 2)
                    .frame(width: max(n.width * k, 2), height: max(n.height * k, 2))
                    .offset(x: n.x * k, y: n.y * k)
                    .allowsHitTesting(false)
            }
            if let (a, b) = dragging {
                Rectangle().stroke(WorkspaceTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: abs(b.x - a.x), height: abs(b.y - a.y))
                    .offset(x: min(a.x, b.x), y: min(a.y, b.y))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.6), value: outline.map(\.id))
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
    }

    /// A drag shorter than a few points is a click: a pin.
    private func region(_ a: CGPoint, _ b: CGPoint, size: CGSize, k: Double) -> DesignRegion {
        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, 0), size.width), y: min(max(p.y, 0), size.height))
        }
        let (a, b) = (clamp(a), clamp(b))
        if hypot(b.x - a.x, b.y - a.y) < 4 {
            return DesignRegion(x: (b.x / k).rounded(), y: (b.y / k).rounded(), width: 0, height: 0)
        }
        return DesignRegion(x: (min(a.x, b.x) / k).rounded(), y: (min(a.y, b.y) / k).rounded(),
                            width: (abs(b.x - a.x) / k).rounded(), height: (abs(b.y - a.y) / k).rounded())
    }

    @ViewBuilder private func box(_ r: DesignRegion, k: Double, color: Color, dashed: Bool = false) -> some View {
        if !r.isPin {
            Rectangle().fill(color.opacity(0.08))
                .overlay(Rectangle().stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: dashed ? [4, 3] : [])))
                .frame(width: r.width * k, height: r.height * k)
                .offset(x: r.x * k, y: r.y * k)
                .allowsHitTesting(false)
        }
    }

    /// The badges, in viewer points: `k` is view points per design point at this zoom,
    /// `at` where the frame's top-left corner is.
    private func markers(k: Double, at o: CGPoint) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            ForEach(pins) { p in
                Button {
                    pick(p)
                } label: {
                    DesignPinBadge(number: p.number, state: p.state, selected: selectedPin == p.id)
                }
                .buttonStyle(.plain).clickCursor()
                .help(p.pin.text)
                .popover(isPresented: Binding(get: {
                    if p.entryId == nil { return composing == p.pin.key }
                    return comments.contains { $0.id == openThread && $0.id == p.pin.commentId }
                }, set: { visible in
                    if !visible, composing == p.pin.key { composing = nil }
                    if !visible, openThread == p.pin.commentId { openThread = nil }
                }), arrowEdge: .trailing) {
                    if p.entryId == nil { pinComposer(p) }
                    else if let c = comments.first(where: { $0.id == p.pin.commentId }) { thread(c, number: p.number) }
                }
                .position(x: o.x + p.pin.region.x * k, y: o.y + p.pin.region.y * k)
            }
            ForEach(Array(otherComments.enumerated()), id: \.element.id) { i, c in
                marker(c, number: i + 1).position(x: o.x + c.region.x * k, y: o.y + c.region.y * k)
            }
        }
    }

    /// A thread made outside the chat: an orange badge opening it in a popover.
    private func marker(_ c: DesignComment, number: Int) -> some View {
        Button { selectedPin = nil; store.selectedComment = c.id; openThread = c.id } label: {
            Text("\(number)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .background(Circle().fill(Color.orange))
                .overlay(Circle().stroke(.white, lineWidth: 1.5))
        }
            .buttonStyle(.plain)
            .clickCursor()
            .help("\(c.author): \(c.text)")
            .accessibilityLabel("Comment \(number): \(c.text)")
            .popover(isPresented: Binding(get: { openThread == c.id },
                                          set: { if !$0, openThread == c.id { openThread = nil } })) {
                thread(c, number: number)
            }
    }

    // MARK: Threads

    private func thread(_ c: DesignComment, number: Int) -> some View {
        DesignThreadPopover(id: c.id, number: number, path: shown.path, threads: threads, store: store)
    }

    // MARK: Actions

    private var confirmTitle: String {
        let sc = shown.screen
        switch confirming {
        case .doc: return "Move \(shown.docName) to the Trash?"
        case .screen: return sc.states.count > 1 ? "Delete \u{201C}\(sc.name)\u{201D} and its \(sc.states.count) states?" : "Delete \u{201C}\(sc.name)\u{201D}?"
        case nil: return ""
        }
    }

    private func delete(_ what: ConfirmDelete) {
        confirming = nil
        let (path, ids) = (shown.path, shown.screen.deleteIds)
        switch what {
        case .doc:
            do { try store.trashDoc(path) } catch { status = "Could not move to Trash: \(error.localizedDescription)" }
        case .screen:
            Task {
                do { try await store.deleteFrames(path: path, ids: ids) } catch { status = "Could not delete: \(error.localizedDescription)" }
            }
        }
    }

    /// A click or drag on the frame adds a pin to the draft; its note is typed on the pin.
    private func addPin(_ r: DesignRegion, frame: String? = nil, nodes: [String] = []) {
        let key = String(UUID().uuidString.prefix(8))
        store.editDraft(shown.path) { d in
            d.pins.append(DesignChatPin(key: key, frameId: frame ?? shown.frame.id, region: r, nodeIds: nodes, text: ""))
        }
        store.selectedComment = nil
        selectedPin = "draft|" + key
        // Next turn: the badge must be on screen before its popover can present.
        Task { @MainActor in composing = key }
    }

    /// The draft pin's composer at the pin (juancode-khpn.8): ⌘↩ or "Add to draft" stages the
    /// note in the chat draft and closes, so several comments go out together on the chat's
    /// one Send; ↩ also stages, ⇧↩ is a newline. Cancel / Esc drops the pin. Clicking away
    /// keeps it.
    private func pinComposer(_ p: DesignPinRef) -> some View {
        let path = shown.path, key = p.pin.key
        let target = model.designChatTarget(path)
        let pending = store.drafts[path]?.pins.count ?? 0
        let cancel = {
            composing = nil
            if selectedPin == p.id { selectedPin = nil }
            store.editDraft(path) { $0.pins.removeAll { $0.key == key } }
        }
        let frame = docFrames.first { $0.id == p.pin.frameId } ?? shown.frame
        let screen = DesignScreen.group(docFrames).first { $0.states.contains(frame) } ?? shown.screen
        let stage = { composing = nil }
        let sendAll = {
            guard let target, !(store.drafts[path]?.isEmpty ?? true) else { return }
            composing = nil
            Task { await store.sendDraft(path, to: target) }
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Comment on \(screen.states.count > 1 ? "\(screen.name) / \(screen.stateName(frame))" : frame.name)")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            TextField("Note for pin \(p.number)…", text: Binding(
                get: { store.drafts[path]?.pins.first { $0.key == key }?.text ?? "" },
                set: { v in store.editDraft(path) { d in
                    if let i = d.pins.firstIndex(where: { $0.key == key }) { d.pins[i].text = v }
                } }), axis: .vertical)
                .textFieldStyle(.roundedBorder).font(.system(size: 12)).lineLimit(2...6)
                .multilineSubmit(stage)
                .onExitCommand(perform: cancel)
            HStack(spacing: 8) {
                // The shortcut also keeps ⌘↩ in the popover from reaching the chat's Send.
                WorkspaceButton(role: .primary, action: stage) { Text("Add to draft") }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Keep this comment in the chat draft; the chat's Send delivers every pending one (↩)")
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .help("Remove this pin (Esc)")
                Spacer(minLength: 0)
                Button("Send \(pending)", action: sendAll).buttonStyle(.link).disabled(target == nil)
                    .help(target == nil ? "Link a session in the chat first" : "Send all \(pending) pending comments now as one turn")
            }
            .controlSize(.small)
            Text("↵ add to draft · ⇧↵ new line · esc cancel")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .padding(12).frame(width: 300)
    }

}

/// A popover outlives the view value that presented it. Read the current thread on each update.
private struct DesignThreadPopover: View {
    let id: String
    let number: Int
    let path: String
    let threads: DesignThreads
    let store: DesignsStore
    @State private var status: String?

    var body: some View {
        if let thread = threads.items.first(where: { $0.id == id }) {
            content(thread.comment, frame: thread.frame.name)
        }
    }

    private func content(_ c: DesignComment, frame: String) -> some View {
        let reply = Binding(get: { store.commentReplies[path]?[c.id] ?? "" },
                            set: { store.commentReplies[path, default: [:]][c.id] = $0 })
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("#\(number)").font(.system(size: 11, weight: .bold)).foregroundStyle(WorkspaceTheme.accent)
                Text(frame)
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).foregroundStyle(WorkspaceTheme.accent)
                if c.resolved { Text("Resolved").font(.system(size: 10.5)).foregroundStyle(.green) }
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    entry(c.author, c.text)
                    ForEach(c.replies) { entry($0.author, $0.text) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(260, 80 + CGFloat(c.replies.count) * 40))
            if let status { Text(status).font(.caption).foregroundStyle(WorkspaceTheme.error) }
            if !c.nodeIds.isEmpty {
                Text("Layers: \(c.nodeIds.joined(separator: ", "))")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(2).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                TextField("Reply", text: reply, axis: .vertical)
                    .lineLimit(1...5).textFieldStyle(.plain)
                    .multilineSubmit { update(c.id, reply: reply.wrappedValue) }
                Button { update(c.id, resolved: !c.resolved) } label: {
                    Image(systemName: c.resolved ? "arrow.uturn.backward" : "checkmark")
                }
                .help(c.resolved ? "Reopen" : "Resolve").accessibilityLabel(c.resolved ? "Reopen" : "Resolve")
                Button { update(c.id, reply: reply.wrappedValue) } label: { Image(systemName: "paperplane") }
                    .disabled(reply.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Send reply (Return)").accessibilityLabel("Send reply")
            }
            .disabled(store.savingComments.contains(c.id))
            .buttonStyle(.borderless).font(.system(size: 11))
            .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
        }
        .padding(12).frame(width: 320)
    }

    private func entry(_ author: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(author).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func update(_ id: String, reply: String? = nil, resolved: Bool? = nil) {
        if reply?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { return }
        Task {
            do {
                try await store.updateComment(path: path, id: id, reply: reply, resolved: resolved)
                status = nil
            } catch {
                status = "Not saved: \(error.localizedDescription)"
            }
        }
    }

}

/// The whole doc laid out in design points (juancode-l4im.24): screens stacked in page
/// order, each one's states side by side under a header band.
struct DesignDocLayout {
    struct Tile: Identifiable {
        let frame: DesignFrame
        let screen: DesignScreen
        let rect: CGRect
        /// The screen's first state, which carries its name.
        let first: Bool
        var id: String { frame.id }
    }

    static let gap: CGFloat = 96
    static let header: CGFloat = 72
    /// shortcut: a fixed wrap of four states per row; size it by width if docs mix very wide frames.
    static let perRow = 4

    private(set) var tiles: [Tile] = []
    private(set) var bounds: CGRect = .zero

    init(_ screens: [DesignScreen]) {
        var y: CGFloat = 0
        for sc in screens {
            for start in stride(from: 0, to: sc.states.count, by: Self.perRow) {
                y += Self.header
                var x: CGFloat = 0, h: CGFloat = 0
                for f in sc.states[start..<min(start + Self.perRow, sc.states.count)] {
                    tiles.append(Tile(frame: f, screen: sc, rect: CGRect(x: x, y: y, width: f.width, height: f.height), first: f == sc.states.first))
                    x += f.width + Self.gap
                    h = max(h, f.height)
                }
                y += h + Self.gap
            }
        }
        let union = tiles.reduce(CGRect.null) { $0.union($1.rect) }
        bounds = union.isNull ? .zero : CGRect(x: union.minX, y: union.minY - Self.header,
                                               width: union.width, height: union.height + Self.header)
    }
}

/// Shared bounded in-memory cache of decoded design frame PNGs, keyed by versioned URL
/// (which carries path, frame id, render scale and `frameVersion`).
@MainActor
final class DesignFrameImageCache {
    static let shared = DesignFrameImageCache()
    static let defaultByteLimit = 256 * 1024 * 1024

    private let storage = NSCache<NSURL, NSImage>()
    let totalCostLimit: Int

    init(totalCostLimit: Int = defaultByteLimit) {
        let limit = max(1, totalCostLimit)
        self.totalCostLimit = limit
        storage.totalCostLimit = limit
    }

    func image(for url: URL) -> NSImage? {
        storage.object(forKey: url as NSURL)
    }

    func store(_ image: NSImage, for url: URL) {
        let cost = Self.byteCost(of: image)
        guard cost <= totalCostLimit else { return }
        storage.setObject(image, forKey: url as NSURL, cost: cost)
    }

    /// Estimated decoded RGBA byte size from the image's largest pixel representation.
    static func byteCost(of image: NSImage) -> Int {
        if let rep = image.representations.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        let width = max(Int(ceil(image.size.width)), 0)
        let height = max(Int(ceil(image.size.height)), 0)
        return max(1, width * height * 4)
    }
}

/// A frame render. Keeps the last image up while a newer version loads, so an
/// agent's edit swaps the picture in place instead of blinking to a spinner.
struct DesignFrameImage: View {
    let url: URL
    let cache: DesignFrameImageCache
    let session: URLSession
    @State private var image: NSImage?
    @State private var failed = false

    init(url: URL, cache: DesignFrameImageCache = .shared, session: URLSession = .shared) {
        self.url = url
        self.cache = cache
        self.session = session
        _image = State(initialValue: cache.image(for: url))
    }

    var body: some View {
        let displayed = cache.image(for: url) ?? image
        ZStack {
            if let displayed {
                Image(nsImage: displayed).resizable().interpolation(.high)
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            if let cached = cache.image(for: url) {
                image = cached
                failed = false
                return
            }
            if image == nil { failed = false }
            // A burst of agent edits moves the URL per call: wait out the burst, so only the
            // newest render is fetched (a newer URL cancels this task).
            if image != nil {
                await Nap.ms(50)
                if Task.isCancelled { return }
            }
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let loaded = NSImage(data: data) else {
                if !Task.isCancelled { failed = image == nil }
                return
            }
            cache.store(loaded, for: url)
            image = loaded
            failed = false
        }
    }
}

/// Trackpad and wheel input for the design viewer: scroll pans, pinch or ⌘-scroll zooms
/// about the cursor. It takes only scroll and magnify events; clicks and drags fall
/// through to the comment canvas under it.
struct DesignZoomEvents: NSViewRepresentable {
    let pan: (CGSize) -> Void
    let zoom: (CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> DesignZoomCatcher { DesignZoomCatcher() }
    func updateNSView(_ view: DesignZoomCatcher, context: Context) {
        view.onPan = pan
        view.onZoom = zoom
    }
}

final class DesignZoomCatcher: NSView {
    var onPan: (CGSize) -> Void = { _ in }
    var onZoom: (CGFloat, CGPoint) -> Void = { _, _ in }
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        switch NSApp.currentEvent?.type {
        case .scrollWheel?, .magnify?: super.hitTest(point)
        default: nil
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let m: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10 // a wheel notch is a line
        if event.modifierFlags.contains(.command) {
            onZoom(exp(event.scrollingDeltaY * m * 0.01), convert(event.locationInWindow, from: nil))
        } else {
            onPan(CGSize(width: event.scrollingDeltaX * m, height: event.scrollingDeltaY * m))
        }
    }

    override func magnify(with event: NSEvent) {
        onZoom(1 + event.magnification, convert(event.locationInWindow, from: nil))
    }
}
