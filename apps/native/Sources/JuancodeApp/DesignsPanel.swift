import AppKit
import SwiftUI
import JuancodeCore
import JuancodeClient

// The right rail's Designs tab (juancode-st5u.3): every project's design docs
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
    /// Pages by doc path, as of `fetchedAt[path]`.
    private(set) var pages: [String: [DesignPage]] = [:]
    private(set) var docErrors: [String: String] = [:]
    /// Every listing failed (the sidecar is down, most likely).
    private(set) var error: String?
    private(set) var loaded = false
    /// Project folders the user opened; they start collapsed. Lives here, not in the
    /// view, so it survives the rail switching tabs for as long as the app runs.
    var expandedProjects: Set<String> = []
    /// Docs the user opened inside a folder; they start collapsed too.
    var expandedDocs: Set<String> = []
    /// Any navigation clears it (`AppModel.beginNavigationChange`).
    var shown: ShownDesignFrame? { didSet { if let path = shown?.path { markSeen(path) } } }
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
    /// Whether the sidecar's event stream is connected; the poll stops listing while it is.
    private(set) var streaming = false
    /// Render stamps: a frame's PNG is refetched when its own stamp or its doc's moves, so an
    /// event naming one frame does not refetch the others.
    private(set) var frameStamps: [String: Double] = [:]
    private(set) var docStamps: [String: Double] = [:]
    /// Each doc's design chat (juancode-r9e3.7), and the owner's unsent draft.
    var chats: [String: [DesignChatEntry]] = [:]
    var drafts: [String: DesignDraft] = [:]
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

    func frameVersion(_ path: String, _ frame: String) -> Double {
        max(docStamps[path] ?? 0, frameStamps[path + "|" + frame] ?? 0)
    }

    func doc(_ path: String) -> DesignDoc? { docs.values.lazy.flatMap { $0 }.first { $0.path == path } }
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

    /// Polls every project's doc list until cancelled. A list is a readdir + stat on the
    /// sidecar; a doc's frames are refetched only when its `mtimeMs` moved (juancode-g6gr).
    /// Edits and new docs arrive pushed (`listen`); the poll lists only while that stream is
    /// down, plus once per (re)connect or project change, which `lastRefresh` = distantPast asks for.
    func poll(projects: [String]) async {
        if projects != self.projects {
            self.projects = projects
            lastRefresh = .distantPast
        }
        if stream == nil { stream = Task { [weak self] in await self?.listen() } }
        while !Task.isCancelled {
            if lastRefresh == .distantPast || (!streaming && Date().timeIntervalSince(lastRefresh) >= 2.5) {
                lastRefresh = Date()
                await refresh(projects)
            }
            await Nap.duration(.seconds(3))
        }
    }

    private func refresh(_ projects: [String]) async {
        var listed: [String: [DesignDoc]] = [:]
        var succeeded: Set<String> = []
        var failed = 0
        var failure: String?
        for project in projects {
            do {
                let found: [DesignDoc] = try await get(DesignRoutes.docs(base, project: project))
                succeeded.insert(project)
                if !found.isEmpty { listed[project] = found }
            } catch {
                if Task.isCancelled { return } // a cancelled poll is not a failure; the next one lists again
                failed += 1
                failure = error.localizedDescription
                listed[project] = docs[project] // keep what it listed last time
            }
        }
        guard projects == self.projects else { return }
        // Reconcile baseline + shown-doc seen state only for projects whose listing succeeded,
        // so a transient failure never baselines a project as empty and post-baseline new .fig
        // files stay unseen until opened.
        var seenChanged = false
        for project in projects where succeeded.contains(project) {
            if seenState.reconcile(project: project, docs: listed[project] ?? [], shownPath: shown?.path) {
                seenChanged = true
            }
        }
        if seenChanged { persistSeenState() }
        // Write on change: an unchanged poll must not wake the observers (the map body).
        if docs != listed { docs = listed }
        let nextError = !projects.isEmpty && failed == projects.count ? failure : nil
        if error != nextError { error = nextError }
        if !loaded { loaded = true }
        let all = listed.values.flatMap { $0 }
        let paths = Set(all.map(\.path))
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
        guard let mtime = e.mtimeMs else { return }
        knownMtime[e.path] = mtime
        if e.frames.isEmpty { docStamps[e.path] = mtime }
        for f in e.frames { frameStamps[e.path + "|" + f] = mtime }
        var found = false
        for (project, list) in docs {
            if let i = list.firstIndex(where: { $0.path == e.path }) {
                docs[project]?[i].mtimeMs = mtime
                if let sid = e.sessionId { docs[project]?[i].sessionId = sid }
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
            Task { await refetchPages(e.path, mtime) }
        } else {
            scheduleRefresh()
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
        try await post(DesignRoutes.updateComment(base), body)
    }

    @discardableResult
    func post(_ url: URL, _ body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(data, response)
        return data
    }

    func get<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await URLSession.shared.data(from: url)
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

enum DesignSort: String, CaseIterable {
    case changed = "Last changed", created = "Created", name = "Name"
}

struct DesignsRailPanel: View {
    @Environment(AppModel.self) private var model
    /// The selected session's project: where dropped .fig files go.
    let root: String?
    @State private var dropTargeted = false
    @State private var dropError: String?
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @AppStorage("designs.sort") private var sort: DesignSort = .changed
    @State private var confirming: PendingDelete?

    /// A delete waiting for its confirmation.
    private enum PendingDelete: Identifiable {
        case doc(DesignDoc)
        case screen(DesignDoc, DesignScreen)
        var id: String {
            switch self {
            case .doc(let d): d.path
            case .screen(let d, let s): d.path + "|" + s.id
            }
        }
        var isDoc: Bool { if case .doc = self { true } else { false } }
    }

    var body: some View {
        let store = model.designs
        Group {
            if let error = store.error {
                EmptyPanelState(icon: "exclamationmark.triangle", title: "Designs unavailable",
                                text: "The juancode sidecar did not answer: \(error)") { EmptyView() }
            } else if !store.loaded {
                ProgressView().controlSize(.small).padding(20)
            } else if store.docs.isEmpty {
                EmptyPanelState(icon: "paintpalette", title: "No design docs",
                                text: "Put .fig files under <project>/designs/ (the project's main checkout), or drop them here to add them to the selected session's project.") { EmptyView() }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        if searching {
                            TextField("Search designs", text: $query)
                                .textFieldStyle(.roundedBorder).controlSize(.small)
                                .focused($searchFocused)
                                .onExitCommand { query = ""; searching = false }
                        } else {
                            if store.unseenCount > 0 {
                                Button("Mark all seen") { store.markAllSeen() }
                                    .buttonStyle(.borderless).font(.system(size: 11)).clickCursor()
                                    .help("Clear the unseen marks on every design doc")
                            }
                            Spacer(minLength: 0)
                        }
                        Button {
                            searching.toggle()
                            if searching { searchFocused = true } else { query = "" }
                        } label: { Image(systemName: searching ? "xmark.circle.fill" : "magnifyingglass") }
                        .buttonStyle(.borderless).clickCursor()
                        .help(searching ? "Clear search" : "Search designs")
                        .accessibilityLabel(searching ? "Clear search" : "Search designs")
                        Menu {
                            Picker("Sort by", selection: $sort) {
                                ForEach(DesignSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Sort designs: \(sort.rawValue)")
                        .accessibilityLabel("Sort designs, \(sort.rawValue)")
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).frame(height: 30)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(projectOrder(store), id: \.self) { project in projectSection(project, store) }
                        }
                        .padding(6)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(4).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let dropError {
                Text(dropError).font(.system(size: 10.5)).foregroundStyle(.red).padding(8)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in importFigs(urls) } isTargeted: { dropTargeted = $0 }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { pending in
            Button(pending.isDoc ? "Move to Trash" : "Delete", role: .destructive) { delete(pending) }
        } message: { pending in
            Text(pending.isDoc ? "The file goes to the Trash; restore it from there."
                               : "It is removed from the .fig file on disk.")
        }
        .task(id: model.designProjects) { await store.poll(projects: model.designProjects) }
    }

    /// Folders and the docs in them, by `sort`: newest first for the dates (a folder by its
    /// newest doc), A–Z for names.
    private func projectOrder(_ store: DesignsStore) -> [String] {
        if sort == .name {
            return store.docs.keys.sorted { URL(fileURLWithPath: $0).lastPathComponent.localizedStandardCompare(URL(fileURLWithPath: $1).lastPathComponent) == .orderedAscending }
        }
        func newest(_ project: String) -> Double { store.docs[project]?.map(sortDate).max() ?? 0 }
        return store.docs.keys.sorted { (newest($0), $1) > (newest($1), $0) }
    }

    private func sortedDocs(_ docs: [DesignDoc]) -> [DesignDoc] {
        if sort == .name { return docs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        let dates = Dictionary(uniqueKeysWithValues: docs.map { ($0.path, sortDate($0)) })
        return docs.sorted { (dates[$0.path]!, $1.name) > (dates[$1.path]!, $0.name) }
    }

    /// Creation date comes from the file itself: the app and the sidecar share the disk.
    private func sortDate(_ doc: DesignDoc) -> Double {
        guard sort == .created else { return doc.mtimeMs }
        let created = (try? FileManager.default.attributesOfItem(atPath: doc.path)[.creationDate]) as? Date
        return created.map { $0.timeIntervalSince1970 * 1000 } ?? doc.mtimeMs
    }

    /// A project's folder: its name over its docs.
    @ViewBuilder private func projectSection(_ project: String, _ store: DesignsStore) -> some View {
        let docs = sortedDocs(store.docs[project] ?? [])
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let open = searching || store.expandedProjects.contains(project)
        Button {
            if store.expandedProjects.contains(project) { store.expandedProjects.remove(project) } else { store.expandedProjects.insert(project) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 10)
                Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(URL(fileURLWithPath: project).lastPathComponent)
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(docs.count)").font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help(project)
        .rowMenu {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project).appendingPathComponent("designs")])
            }
        }
        if open {
            ForEach(docs) { doc in docSection(project, doc, store).padding(.leading, 12) }
        }
    }

    /// Copies dropped .fig files into `<root>/designs/`, never over an existing file:
    /// a taken name gets " 2", " 3", … The poll lists them within a few seconds.
    private func importFigs(_ urls: [URL]) -> Bool {
        guard let root else { dropError = "Select a session: dropped files go to its project."; return false }
        let figs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "fig" }
        guard !figs.isEmpty else { dropError = "Only .fig files can be added."; return false }
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: root).appendingPathComponent("designs", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for src in figs {
                let stem = src.deletingPathExtension().lastPathComponent
                var dest = dir.appendingPathComponent(src.lastPathComponent)
                var n = 2
                while fm.fileExists(atPath: dest.path) {
                    dest = dir.appendingPathComponent("\(stem) \(n).fig"); n += 1
                }
                try fm.copyItem(at: src, to: dest)
            }
            dropError = nil
            return true
        } catch {
            dropError = "Could not add: \(error.localizedDescription)"
            return false
        }
    }

    private var confirmTitle: String {
        switch confirming {
        case .doc(let d): "Move \(d.name) to the Trash?"
        case .screen(_, let sc): sc.states.count > 1 ? "Delete \u{201C}\(sc.name)\u{201D} and its \(sc.states.count) states?" : "Delete \u{201C}\(sc.name)\u{201D}?"
        case nil: ""
        }
    }

    private func matches(_ text: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || text.localizedCaseInsensitiveContains(q)
    }

    @ViewBuilder private func docSection(_ project: String, _ doc: DesignDoc, _ store: DesignsStore) -> some View {
        let pages = (store.pages[doc.path] ?? []).map { page in
            (page, DesignScreen.group(page.frames).filter { sc in
                matches(doc.name) || matches(sc.name) || sc.states.contains { matches($0.name) }
            })
        }
        let count = pages.reduce(0) { $0 + $1.1.count }
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        if !searching || count > 0 {
            let open = searching || store.expandedDocs.contains(doc.path) || store.shown?.path == doc.path
            Button {
                if open { store.expandedDocs.remove(doc.path) } else { store.expandedDocs.insert(doc.path); store.markSeen(doc.path) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 10)
                    Image(systemName: "doc").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(doc.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    if store.unseen(doc) {
                        let isNew = store.isNew(doc)
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            .help(isNew ? "New design doc — not opened yet" : "Changed since you last opened it")
                            .accessibilityLabel(isNew ? "New design doc" : "Changed since you last opened it")
                    }
                    if store.pages[doc.path] != nil { Text("\(count)").font(.system(size: 9.5)).foregroundStyle(.tertiary) }
                    Spacer(minLength: 4)
                    Text(Date(timeIntervalSince1970: doc.mtimeMs / 1000), format: .relative(presentation: .named))
                        .font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1)
                }
                .padding(.horizontal, 6).frame(height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor().help(doc.path)
            .rowMenu {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: doc.path)]) }
                if let sid = doc.sessionId, model.sessions.contains(where: { $0.id == sid }) {
                    Button("Open Session") { model.selectSidebarSession(sid) }
                }
                Divider()
                Button("Move to Trash…", role: .destructive) { confirming = .doc(doc) }
            }
            ownerCaption(doc, store)
            if open {
                if let error = store.docErrors[doc.path] {
                    Text(error).font(.system(size: 10.5)).foregroundStyle(.red).padding(.horizontal, 6)
                } else if store.pages[doc.path] == nil {
                    ProgressView().controlSize(.small).padding(.horizontal, 6)
                } else {
                    ForEach(pages, id: \.0.id) { page, screens in
                        if pages.count > 1, !screens.isEmpty {
                            Text(page.name).font(.system(size: 10)).foregroundStyle(.secondary)
                                .padding(.leading, 22).frame(height: 18)
                        }
                        ForEach(screens) { sc in screenRow(project, doc, sc, store) }
                    }
                }
            }
        }
    }

    /// Which agent owns the doc (juancode-khpn.5), and while it edits, what it is editing
    /// (juancode-r9e3.2).
    @ViewBuilder private func ownerCaption(_ doc: DesignDoc, _ store: DesignsStore) -> some View {
        let editing = store.editing[doc.path]
        if let sid = editing?.sessionId ?? doc.sessionId, let s = model.sessions.first(where: { $0.id == sid }) {
            Button { model.selectSidebarSession(s.id) } label: {
                Group {
                    if let e = editing, e.sessionId == s.id {
                        Text("\(s.title) is editing \(e.frames.first.flatMap { store.frameName(doc.path, $0) } ?? "the doc")")
                            .foregroundStyle(.green)
                    } else {
                        Text(s.title).foregroundStyle(Color.accentColor)
                    }
                }
                .font(.system(size: 10)).lineLimit(1).truncationMode(.tail)
                .padding(.leading, 38).padding(.trailing, 6).frame(height: 16, alignment: .leading)
            }
            .buttonStyle(.plain).clickCursor()
            .help("Open the session that works on this design")
        }
    }

    private func screenRow(_ project: String, _ doc: DesignDoc, _ sc: DesignScreen, _ store: DesignsStore) -> some View {
        let shown = store.shown?.path == doc.path ? store.shown : nil
        let selected = shown.map { sc.states.contains($0.frame) } ?? false
        return Button { open(project, doc, selected ? shown!.frame : sc.states[0], sc) } label: {
            HStack(spacing: 5) {
                Image(systemName: sc.states.count > 1 ? "square.stack" : "square")
                    .font(.system(size: 10)).foregroundStyle(selected ? .primary : .secondary)
                Text(sc.name).font(.system(size: 11)).lineLimit(1)
                Spacer(minLength: 4)
                if sc.states.count > 1 {
                    Text("\(sc.states.count)").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                        .help("\(sc.states.count) states")
                }
            }
            .padding(.leading, 38).padding(.trailing, 6).frame(height: 22)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.appSelection : .clear))
        }
        .buttonStyle(.plain).clickCursor().help("Open \(sc.name)")
        .rowMenu {
            Button(sc.states.count > 1 ? "Delete \u{201C}\(sc.name)\u{201D} and its states…" : "Delete \u{201C}\(sc.name)\u{201D}…",
                   role: .destructive) { confirming = .screen(doc, sc) }
        }
    }

    private func open(_ project: String, _ doc: DesignDoc, _ frame: DesignFrame, _ screen: DesignScreen) {
        // The viewer draws over the session; the other main-area overlays step aside.
        model.showingGitHub = false
        model.showingBeads = false
        model.showingBrief = false
        model.showingDiffReview = false
        model.designs.shown = ShownDesignFrame(project: project, path: doc.path, docName: doc.name, frame: frame, screen: screen)
    }

    private func delete(_ pending: PendingDelete) {
        confirming = nil
        switch pending {
        case .doc(let doc):
            do {
                try model.designs.trashDoc(doc.path)
                dropError = nil
            } catch {
                dropError = "Could not move to Trash: \(error.localizedDescription)"
            }
        case .screen(let doc, let sc):
            Task {
                do {
                    try await model.designs.deleteFrames(path: doc.path, ids: sc.deleteIds)
                    dropError = nil
                } catch {
                    dropError = "Could not delete: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// A rail row's actions: its context menu, and the same menu behind an ellipsis on hover.
private struct RowMenu<Items: View>: ViewModifier {
    @ViewBuilder let items: () -> Items
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .contextMenu { items() }
            .overlay(alignment: .trailing) {
                if hovering {
                    Menu { items() } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .padding(.horizontal, 4).frame(height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.appSurface))
                        .padding(.trailing, 4)
                        .accessibilityLabel("Actions")
                }
            }
            .onHover { hovering = $0 }
    }
}

private extension View {
    func rowMenu<Items: View>(@ViewBuilder _ items: @escaping () -> Items) -> some View {
        modifier(RowMenu(items: items))
    }
}

/// A frame large in the main area, re-rendered when an edit touches it, with the design
/// chat's pins over it (juancode-r9e3.7): click for a pin or drag a box to add one to the
/// draft. One inspector on the right (juancode-gokx) holds what the frame is, its states
/// and the chat with the session working on the doc. The image is exactly the frame's
/// aspect ratio, so frame coordinates map onto it linearly.
struct DesignFrameViewer: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame
    /// Threads made outside the chat (OpenPencil, an agent's add_comment), still open.
    @State private var comments: [DesignComment] = []
    @State private var dragging: (CGPoint, CGPoint)?
    @State private var openThread: String?
    @State private var replyText = ""
    /// The pin selected on the canvas or in the chat ("<message id>|<key>").
    @State private var ownPin: String?
    /// Over the agents map the chat lives in the map's Designs panel (juancode-l4im.42), which
    /// shares the selected pin through this binding; the inspector is the map's then.
    var pin: Binding<String?>? = nil
    var inspectorShown = true
    private var selectedPin: String? {
        get { pin?.wrappedValue ?? ownPin }
        nonmutating set { if let pin { pin.wrappedValue = newValue } else { ownPin = newValue } }
    }
    /// The draft pin whose composer is open on the canvas, by key.
    @State private var composing: String?
    @State private var status: String?
    @State private var reloads = 0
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
        let version = store.version(shown.path) ?? 0
        HStack(spacing: 0) {
            GeometryReader { geo in
                if model.showingAgentMap {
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
            .overlay(alignment: .topLeading) { if model.showingAgentMap { mapBar.padding(12) } }
            .overlay(alignment: .bottomLeading) { if model.showingAgentMap { mapEscHint.padding(12) } }
            .background(Color.black.opacity(0.25))
            // ⌘0 fits even while the pill is hidden.
            .background {
                Button("Fit") { zoom = 1; pan = .zero; docCamera = nil }
                    .keyboardShortcut("0", modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
            if inspectorShown {
                Divider()
                inspector.frame(width: 300)
            } else {
                // The inspector's Esc, which the map's panel does not carry: back to the map.
                Button("Close") { store.shown = nil }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .background(Color.appSurface)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { what in
            Button(what == .doc ? "Move to Trash" : "Delete", role: .destructive) { delete(what) }
        } message: { what in
            Text(what == .doc ? "The file goes to the Trash; restore it from there."
                              : "It is removed from the .fig file on disk.")
        }
        // juancode-rr1a: the viewer keeps the doc list polled itself, so an agent's edit
        // or resolve re-renders it with the rail hidden too.
        .task(id: model.designProjects) { await store.poll(projects: model.designProjects) }
        // Same-size states keep the view, so they compare at the same spot.
        // Compare belongs to one screen; entering or leaving it refits.
        .onChange(of: "\(shown.path)|\(shown.screen.id)") { comparing = false; referenceId = nil }
        .onChange(of: comparing) { zoom = 1; pan = .zero }
        .onChange(of: f.id) { old, _ in
            if shown.screen.states.first(where: { $0.id == old }).map({ $0.width != f.width || $0.height != f.height }) ?? true {
                zoom = 1; pan = .zero
            }
        }
        .task(id: "\(shown.path)|\(f.id)|\(version)|\(reloads)") {
            do {
                comments = try await store.comments(path: shown.path, frame: f.id)
            } catch {
                if !Task.isCancelled { status = "Comments unavailable: \(error.localizedDescription)" }
            }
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
            .foregroundStyle(active ? Color.accentColor : .secondary)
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

    // MARK: Inspector

    private var inspector: some View {
        let f = shown.frame
        let states = shown.screen.states
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(states.count > 1 ? shown.screen.name : f.name)
                        .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text("\(shown.docName) · \(Int(f.width)) × \(Int(f.height))")
                        .font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        .help("\(URL(fileURLWithPath: shown.project).lastPathComponent) › \(shown.path)")
                }
                Spacer(minLength: 0)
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
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)").clickCursor()
                    .accessibilityLabel("Close design frame")
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10).frame(height: 40)
            Divider().padding(.top, 4)
            if states.count > 1 {
                sectionHeader("STATES") {
                    Text("← →").font(.system(size: 10)).foregroundStyle(.tertiary).help("Switch state (← →)")
                    // The whole-doc canvas already lays the states side by side.
                    if !model.showingAgentMap {
                        Button(comparing ? "End compare" : "Compare") { comparing.toggle() }
                            .controlSize(.small).clickCursor()
                            .help(comparing ? "Back to the single view of this state"
                                            : "Show another state beside this one, zoomed together")
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { ForEach(states) { s in stateCard(s, current: s == f) } }
                        .padding(.horizontal, 10).padding(.bottom, 8)
                }
                Divider()
            }
            DesignChatPanel(shown: shown, selected: Binding(get: { selectedPin }, set: { selectedPin = $0 }))
            if let status {
                Text(status).font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 6)
            }
        }
        .background(Color.appSurface)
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
            .background(RoundedRectangle(cornerRadius: 6).fill(current ? Color.appSelection : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(current ? Color.accentColor : .clear, lineWidth: 1.5))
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
        let owner = store.doc(shown.path)?.sessionId.flatMap { id in model.sessions.first { $0.id == id } }
        return HStack(spacing: 8) {
            Button { store.shown = nil } label: { Label("Map", systemImage: "arrow.left") }
                .controlSize(.small)
                .help("Back to the agents map (Esc)").accessibilityLabel("Back to the agents map")
            Text("Designs › \(URL(fileURLWithPath: shown.project).lastPathComponent) ›").foregroundStyle(.secondary)
            Text(shown.docName).fontWeight(.semibold)
            if let owner {
                // The editing session, one click away: back on the map, travelled to and selected.
                Button {
                    store.shown = nil
                    _ = model.focusAgentMap(owner.id)
                } label: {
                    Label("\(owner.title) · on map", systemImage: "circle.fill")
                        .labelStyle(.titleAndIcon).foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .help("Show \(owner.title) on the agents map")
            }
        }
        .font(.system(size: 11.5)).lineLimit(1)
        .padding(.horizontal, 6).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
        .clickCursor()
    }

    private var mapEscHint: some View {
        HStack(spacing: 6) {
            Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            Text("back to the agents map, exactly where you left it")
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
                        .stroke(isActive ? Color.accentColor : Color.white.opacity(0.1), lineWidth: isActive ? 1.5 : 1))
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
                    .foregroundStyle(active ? Color.accentColor : .secondary)
            }
        }
        .lineLimit(1).fixedSize()
        .allowsHitTesting(false)
    }

    /// "<session> is editing <frame>" for a few seconds after an agent's last edit.
    @ViewBuilder private var editingBanner: some View {
        if let e = store.editing[shown.path], let id = e.sessionId {
            let who = model.sessions.first { $0.id == id }?.title ?? "An agent"
            let frame = e.frames.first.flatMap { store.frameName(shown.path, $0) } ?? shown.docName
            HStack(spacing: 6) {
                Circle().fill(.green).frame(width: 6, height: 6)
                Text("\(who) is editing \(frame)").fontWeight(.semibold)
            }
            .font(.system(size: 11.5)).foregroundStyle(.green)
            .padding(.horizontal, 12).frame(height: 26)
            .background(Capsule().fill(Color.green.opacity(0.15)))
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
                Rectangle().stroke(Color.green, lineWidth: 2)
                    .frame(width: max(n.width * k, 2), height: max(n.height * k, 2))
                    .offset(x: n.x * k, y: n.y * k)
                    .allowsHitTesting(false)
            }
            if let (a, b) = dragging {
                Rectangle().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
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
                    selectedPin = p.id
                    if p.entryId == nil { composing = p.pin.key }
                } label: {
                    DesignPinBadge(number: p.number, state: p.state, selected: selectedPin == p.id)
                }
                .buttonStyle(.plain).clickCursor()
                .help(p.pin.text)
                .popover(isPresented: Binding(get: { p.entryId == nil && composing == p.pin.key },
                                              set: { if !$0, composing == p.pin.key { composing = nil } }),
                         arrowEdge: .trailing) {
                    pinComposer(p)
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
        Button { openThread = c.id; replyText = "" } label: {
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("#\(number)").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                if c.resolved { Text("Resolved").font(.system(size: 10.5)).foregroundStyle(.green) }
                Spacer()
            }
            entry(c.author, c.text)
            ForEach(c.replies) { entry($0.author, $0.text) }
            if !c.nodeIds.isEmpty {
                Text("Layers: \(c.nodeIds.joined(separator: ", "))")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(2).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                TextField("Reply", text: $replyText, axis: .vertical)
                    .lineLimit(1...5).textFieldStyle(.plain)
                    .onSubmit { update(c.id, reply: replyText) }
                Button { update(c.id, resolved: !c.resolved) } label: {
                    Image(systemName: c.resolved ? "arrow.uturn.backward" : "checkmark")
                }
                .help(c.resolved ? "Reopen" : "Resolve").accessibilityLabel(c.resolved ? "Reopen" : "Resolve")
                Button { update(c.id, reply: replyText) } label: { Image(systemName: "paperplane") }
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Send reply (Return)").accessibilityLabel("Send reply")
            }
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
    private func addPin(_ r: DesignRegion) {
        let key = String(UUID().uuidString.prefix(8))
        store.editDraft(shown.path) { d in
            d.pins.append(DesignChatPin(key: key, frameId: shown.frame.id, region: r, text: ""))
        }
        selectedPin = "draft|" + key
        // Next turn: the badge must be on screen before its popover can present.
        Task { @MainActor in composing = key }
    }

    /// The draft pin's composer at the pin: its note, Send (the whole draft, as the chat's
    /// Send) and Cancel / Esc, which drops the pin. Clicking away keeps the draft pin.
    private func pinComposer(_ p: DesignPinRef) -> some View {
        let path = shown.path, key = p.pin.key
        let target = model.designChatTarget(path)
        let canSend = target != nil && !(store.drafts[path]?.isEmpty ?? true)
        let cancel = {
            composing = nil
            if selectedPin == p.id { selectedPin = nil }
            store.editDraft(path) { $0.pins.removeAll { $0.key == key } }
        }
        let send = {
            guard canSend, let target else { return }
            composing = nil
            Task { await store.sendDraft(path, to: target) }
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Comment on \(shown.screen.states.count > 1 ? "\(shown.screen.name) / \(shown.screen.stateName(shown.frame))" : shown.frame.name)")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            TextField("Note for pin \(p.number)…", text: Binding(
                get: { store.drafts[path]?.pins.first { $0.key == key }?.text ?? "" },
                set: { v in store.editDraft(path) { d in
                    if let i = d.pins.firstIndex(where: { $0.key == key }) { d.pins[i].text = v }
                } }), axis: .vertical)
                .textFieldStyle(.roundedBorder).font(.system(size: 12)).lineLimit(2...6)
                .onSubmit(send)
                .onExitCommand(perform: cancel)
            HStack(spacing: 8) {
                Button("Send", action: send).buttonStyle(.borderedProminent).disabled(!canSend)
                    .help(target == nil ? "Link a session in the chat first" : "Send the draft's pins and message as one turn")
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .help("Remove this pin (Esc)")
                Spacer(minLength: 0)
                Text(target == nil ? "Link a session in the chat" : "↵ send · esc cancel")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .controlSize(.small)
        }
        .padding(12).frame(width: 300)
    }

    private func update(_ id: String, reply: String? = nil, resolved: Bool? = nil) {
        let reply = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
        if reply?.isEmpty == true { return }
        replyText = ""
        Task {
            do {
                try await store.updateComment(path: shown.path, id: id, reply: reply, resolved: resolved)
                status = nil
            } catch {
                status = "Not saved: \(error.localizedDescription)"
            }
            reloads += 1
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

/// A frame render. Keeps the last image up while a newer version loads, so an
/// agent's edit swaps the picture in place instead of blinking to a spinner.
struct DesignFrameImage: View {
    let url: URL
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            // A burst of agent edits moves the URL per call: wait out the burst, so only the
            // newest render is fetched (a newer URL cancels this task).
            if image != nil {
                await Nap.ms(150)
                if Task.isCancelled { return }
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let loaded = NSImage(data: data) else {
                if !Task.isCancelled { failed = image == nil }
                return
            }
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
