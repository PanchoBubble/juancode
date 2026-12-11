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
    var designProjects: [String] { Array(Set(sessions.map { repoRoot(forSession: $0) })).sorted() }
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
    /// Each doc's `mtimeMs` when the owner last looked at it; newer means an agent changed it
    /// since (juancode-qm7c). A doc first listed counts as seen. Kept across launches.
    private(set) var seen = UserDefaults.standard.dictionary(forKey: "designs.seenMtimeMs") as? [String: Double] ?? [:]
    /// Comment id → the session it was sent to, so "Send all" skips what is already out.
    /// In memory only: a relaunch can send a comment again.
    var sentTo: [String: String] = [:]
    /// Doc path → the session the owner picked to get its comments (juancode-khpn.1).
    var recipients: [String: String] = [:]
    @ObservationIgnored private var fetchedAt: [String: Double] = [:]
    /// The rail and the viewer each run `poll` (juancode-rr1a); this keeps it one refresh per period.
    @ObservationIgnored private var lastRefresh = Date.distantPast
    let base = NativeAssistantClient.ownerLocalURL

    func doc(_ path: String) -> DesignDoc? { docs.values.lazy.flatMap { $0 }.first { $0.path == path } }
    func version(_ path: String) -> Double? { doc(path)?.mtimeMs }
    func unseen(_ doc: DesignDoc) -> Bool { seen[doc.path].map { doc.mtimeMs > $0 } ?? false }
    private func markSeen(_ path: String) {
        guard let mtime = version(path), seen[path] != mtime else { return }
        seen[path] = mtime
        UserDefaults.standard.set(seen, forKey: "designs.seenMtimeMs")
    }

    /// Polls every project's doc list until cancelled. A list is a readdir + stat on the
    /// sidecar; a doc's frames are refetched only when its `mtimeMs` moved (juancode-g6gr).
    /// shortcut: polling, not a pushed event; switch to a sidecar event if 3 s lag or the
    /// idle requests ever matter.
    func poll(projects: [String]) async {
        if projects != self.projects {
            self.projects = projects
            lastRefresh = .distantPast
        }
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastRefresh) >= 2.5 {
                lastRefresh = Date()
                await refresh(projects)
            }
            await Nap.duration(.seconds(3))
        }
    }

    private func refresh(_ projects: [String]) async {
        var listed: [String: [DesignDoc]] = [:]
        var failed = 0
        var failure: String?
        for project in projects {
            do {
                let found: [DesignDoc] = try await get(DesignRoutes.docs(base, project: project))
                if !found.isEmpty { listed[project] = found }
            } catch {
                if Task.isCancelled { return } // a cancelled poll is not a failure; the next one lists again
                failed += 1
                failure = error.localizedDescription
                listed[project] = docs[project] // keep what it listed last time
            }
        }
        guard projects == self.projects else { return }
        docs = listed
        error = !projects.isEmpty && failed == projects.count ? failure : nil
        loaded = true
        let all = listed.values.flatMap { $0 }
        let paths = Set(all.map(\.path))
        // The doc on screen is being looked at, so its changes (the owner's own comments too) are seen.
        for doc in all where seen[doc.path] == nil || shown?.path == doc.path { markSeen(doc.path) }
        pages = pages.filter { paths.contains($0.key) }
        fetchedAt = fetchedAt.filter { paths.contains($0.key) }
        docErrors = docErrors.filter { paths.contains($0.key) }
        for doc in all where fetchedAt[doc.path] != doc.mtimeMs {
            // Marked before the fetch: a broken doc is retried when it changes, not every poll.
            fetchedAt[doc.path] = doc.mtimeMs
            do {
                let p: [DesignPage] = try await get(DesignRoutes.frames(base, path: doc.path))
                pages[doc.path] = p
                docErrors[doc.path] = nil
            } catch {
                // Cancelled (the rail or viewer went away mid-fetch): unmark so the next poll refetches.
                if Task.isCancelled { fetchedAt[doc.path] = nil; return }
                docErrors[doc.path] = error.localizedDescription
            }
        }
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

    private func post(_ url: URL, _ body: [String: Any]) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(data, response)
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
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
                if open { store.expandedDocs.remove(doc.path) } else { store.expandedDocs.insert(doc.path) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 10)
                    Image(systemName: "doc").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(doc.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    if store.unseen(doc) {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            .help("Changed since you last opened it")
                            .accessibilityLabel("Changed since you last opened it")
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

/// A frame large in the main area, re-rendered when its doc changes, with its comment
/// threads over it (juancode-st5u.4): click for a pin or drag a box to comment; a marker
/// opens its thread. One inspector on the right (juancode-gokx) holds everything about
/// the frame: what it is, its states, its comments and the send to the session. The image
/// is exactly the frame's aspect ratio, so frame coordinates map onto it linearly.
struct DesignFrameViewer: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame
    @State private var comments: [DesignComment] = []
    @State private var dragging: (CGPoint, CGPoint)?
    @State private var draft: DesignRegion?
    @State private var draftText = ""
    @State private var openThread: String?
    @State private var replyText = ""
    /// The Open / All filter: All lists resolved threads too, and draws their markers.
    @State private var showResolved = false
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

    private enum ConfirmDelete { case doc, screen }

    private var store: DesignsStore { model.designs }
    /// The session that last ran a design tool on the doc, while it is still in the sidebar.
    private var docSession: SessionMeta? {
        store.doc(shown.path)?.sessionId.flatMap { id in model.sessions.first { $0.id == id } }
    }
    /// Where Send goes: the session the owner picked, else the design's own while it runs.
    /// Never the sidebar selection: that is whatever was open before, so comments on one
    /// doc reached the agent of another (juancode-khpn.1).
    private var target: (any LiveSession)? {
        [store.recipients[shown.path], docSession?.id].compactMap { $0 }
            .lazy.compactMap { model.liveSession($0) }.first { $0.isRunning }
    }
    /// Who the To menu offers: the design's session, then the project's other running ones.
    private var candidates: [SessionMeta] {
        let running = { (id: String) in model.liveSession(id)?.isRunning == true }
        let own = docSession.map { [$0] }?.filter { running($0.id) } ?? []
        return own + model.liveSessions(inProject: shown.project).filter { s in running(s.id) && !own.contains { $0.id == s.id } }
    }
    private var open: [DesignComment] { comments.filter { !$0.resolved } }
    private var unsent: [DesignComment] { open.filter { store.sentTo[$0.id] == nil } }
    /// The session the newest send went to, while it is still in the sidebar.
    @State private var sentSessionId: String?
    private var sentSession: SessionMeta? { sentSessionId.flatMap { id in model.sessions.first { $0.id == id } } }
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
                if let ref = reference {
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
            .background(Color.black.opacity(0.25))
            // ⌘0 fits even while the pill is hidden.
            .background {
                Button("Fit") { zoom = 1; pan = .zero }
                    .keyboardShortcut("0", modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
            Divider()
            inspector.frame(width: 260)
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
                                                      version: version))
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
            if let session = docSession {
                HStack(spacing: 6) {
                    Image(systemName: "terminal").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text("Edited by").foregroundStyle(.secondary)
                    // Selecting it leaves the viewer (any navigation does), landing on the session.
                    Button(session.title) { model.selectSidebarSession(session.id) }
                        .buttonStyle(.link).lineLimit(1).truncationMode(.tail).clickCursor()
                        .help("Open the session that last worked on this design")
                }
                .font(.system(size: 10.5))
                .padding(.horizontal, 10).frame(height: 22)
            }
            Divider().padding(.top, 4)
            if states.count > 1 {
                sectionHeader("STATES") {
                    Text("← →").font(.system(size: 10)).foregroundStyle(.tertiary).help("Switch state (← →)")
                    Button(comparing ? "End compare" : "Compare") { comparing.toggle() }
                        .controlSize(.small).clickCursor()
                        .help(comparing ? "Back to the single view of this state"
                                        : "Show another state beside this one, zoomed together")
                }
                ForEach(states) { s in
                    Button { store.shown?.frame = s } label: {
                        HStack(spacing: 6) {
                            Image(systemName: s == f ? "circle.inset.filled" : "circle")
                                .font(.system(size: 9)).foregroundStyle(s == f ? Color.accentColor : .secondary)
                            Text(shown.screen.stateName(s)).font(.system(size: 11)).lineLimit(1)
                            Spacer(minLength: 0)
                            if s == reference {
                                Text("Reference").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10).frame(height: 22).contentShape(Rectangle())
                        .background(s == f ? Color.appSelection : .clear)
                    }
                    .buttonStyle(.plain).clickCursor()
                    .accessibilityAddTraits(s == f ? .isSelected : [])
                    .contextMenu {
                        if s != f {
                            Button("Compare with This State") { referenceId = s.id; comparing = true }
                        }
                    }
                }
                Divider().padding(.top, 4)
            }
            sectionHeader("COMMENTS") {
                Picker("Comments", selection: $showResolved) {
                    Text("Open \(open.count)").tag(false)
                    Text("All \(comments.count)").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if (showResolved ? comments : open).isEmpty {
                        Text("Click the frame for a pin, or drag a box, to comment.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
                    }
                    ForEach(Array(comments.enumerated()), id: \.element.id) { i, c in
                        if showResolved || !c.resolved { listRow(c, number: i + 1) }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            sendFooter.padding(10)
        }
        .background(Color.appSurface)
    }

    private func sectionHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, 10).frame(height: 30)
    }

    /// The one primary: send the unsent open comments, naming where they go. Once all
    /// are out it reads "Sent" with the session's link, in place of the old status line.
    @ViewBuilder private var sendFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let status, !status.hasPrefix("Sent ") {
                Text(status).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if unsent.isEmpty, let s = sentSession {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark").foregroundStyle(.green)
                    Text("Sent to").foregroundStyle(.secondary)
                    // Selecting it leaves the viewer, landing on the session.
                    Button(s.title) { model.selectSidebarSession(s.id) }
                        .buttonStyle(.link).lineLimit(1).truncationMode(.tail).clickCursor()
                        .help("Open the session the comments went to")
                }
                .font(.system(size: 11)).frame(maxWidth: .infinity).frame(height: 28)
            } else {
                recipientMenu
                Button { send(unsent) } label: {
                    Label(unsent.isEmpty ? "No open comments to send"
                                         : target.map { "Send \(unsent.count) to \($0.meta.title)" } ?? "Send \(unsent.count)",
                          systemImage: "paperplane.fill")
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity).frame(height: 22)
                }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .disabled(unsent.isEmpty || target == nil)
                .help("Send the open comments not sent yet to the session named above")
            }
        }
    }

    /// The visible choice of who gets the comments; the design's own session comes first.
    private var recipientMenu: some View {
        HStack(spacing: 4) {
            Text("To").foregroundStyle(.secondary)
            Menu {
                ForEach(candidates, id: \.id) { s in
                    Button(s.id == docSession?.id ? "\(s.title) (edited this design)" : s.title) {
                        store.recipients[shown.path] = s.id
                    }
                }
                if candidates.isEmpty { Text("No running session in this project") }
            } label: {
                Text(target?.meta.title ?? "Choose a session").lineLimit(1).truncationMode(.tail)
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
            .help("The session the comments go to")
            .accessibilityLabel("Send comments to")
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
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
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { dragging = ($0.startLocation, $0.location) }
                    .onEnded { v in
                        dragging = nil
                        draft = region(v.startLocation, v.location, size: size, k: k)
                        draftText = ""
                        openThread = nil
                    })
            ForEach(Array(comments.enumerated()), id: \.element.id) { _, c in
                if showsMarker(c) { box(c.region, k: k, color: c.resolved ? .secondary : .orange) }
            }
            if let (a, b) = dragging {
                Rectangle().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: abs(b.x - a.x), height: abs(b.y - a.y))
                    .offset(x: min(a.x, b.x), y: min(a.y, b.y))
                    .allowsHitTesting(false)
            }
            if let draft { box(draft, k: k, color: .accentColor) }
        }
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

    @ViewBuilder private func box(_ r: DesignRegion, k: Double, color: Color) -> some View {
        if !r.isPin {
            Rectangle().fill(color.opacity(0.08))
                .overlay(Rectangle().stroke(color, lineWidth: 1.5))
                .frame(width: r.width * k, height: r.height * k)
                .offset(x: r.x * k, y: r.y * k)
                .allowsHitTesting(false)
        }
    }

    private func badge(_ label: String, color: Color) -> some View {
        Text(label).font(.system(size: 10, weight: .bold, design: .rounded)).foregroundStyle(.white)
            .frame(minWidth: 18, minHeight: 18)
            .background(Circle().fill(color))
            .overlay(Circle().stroke(.white, lineWidth: 1.5))
    }

    /// A resolved thread opened from the sidebar needs its marker for the popover.
    private func showsMarker(_ c: DesignComment) -> Bool { showResolved || !c.resolved || openThread == c.id }

    /// The badges, in viewer points: `k` is view points per design point at this zoom,
    /// `at` where the frame's top-left corner is.
    private func markers(k: Double, at o: CGPoint) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            ForEach(Array(comments.enumerated()), id: \.element.id) { i, c in
                if showsMarker(c) {
                    marker(c, number: i + 1).position(x: o.x + c.region.x * k, y: o.y + c.region.y * k)
                }
            }
            if let draft {
                draftMarker(draft).position(x: o.x + draft.x * k, y: o.y + draft.y * k)
            }
        }
    }

    private func marker(_ c: DesignComment, number: Int) -> some View {
        let color: Color = c.resolved ? .secondary : .orange
        return Button { openThread = c.id; replyText = ""; draft = nil } label: { badge("\(number)", color: color) }
            .buttonStyle(.plain)
            .clickCursor()
            .help(c.text)
            .accessibilityLabel("Comment \(number): \(c.text)")
            .popover(isPresented: Binding(get: { openThread == c.id },
                                          set: { if !$0, openThread == c.id { openThread = nil } })) {
                thread(c, number: number)
            }
    }

    private func draftMarker(_ r: DesignRegion) -> some View {
        badge("+", color: .accentColor)
            .popover(isPresented: Binding(get: { draft != nil }, set: { if !$0 { draft = nil } })) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Comment", text: $draftText, axis: .vertical)
                        .lineLimit(3...8)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { post(r) }
                    HStack {
                        Text(r.isPin ? "Pin" : "\(Int(r.width)) × \(Int(r.height))")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { draft = nil }
                        Button("Comment") { post(r) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(12).frame(width: 300)
            }
    }

    // MARK: Threads

    private func thread(_ c: DesignComment, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("#\(number)").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                if c.resolved { Text("Resolved").font(.system(size: 10.5)).foregroundStyle(.green) }
                Spacer()
                Button(store.sentTo[c.id] == nil ? "Send to agent" : "Send again") { send([c]) }
                    .buttonStyle(.link).font(.system(size: 10.5)).clickCursor()
                    .help("Send this comment to the session named under Comments")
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

    /// One thread in the sidebar; a resolved one is dimmed with a green check.
    private func listRow(_ c: DesignComment, number: Int) -> some View {
        Button { openThread = c.id; replyText = ""; draft = nil } label: {
            HStack(alignment: .top, spacing: 6) {
                if c.resolved {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 18, height: 18)
                } else {
                    badge("\(number)", color: .orange).scaleEffect(0.85)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.text).font(.system(size: 11.5)).lineLimit(2)
                    Text(c.replies.isEmpty ? c.author : "\(c.author) · \(c.replies.count) repl\(c.replies.count == 1 ? "y" : "ies")")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !c.resolved, store.sentTo[c.id] != nil {
                    Image(systemName: "paperplane.fill").font(.system(size: 9)).foregroundStyle(.secondary)
                        .help("Sent to an agent")
                }
            }
            .opacity(c.resolved ? 0.6 : 1)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(openThread == c.id ? Color.appSelection : .clear)
        }
        .buttonStyle(.plain)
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

    private func post(_ r: DesignRegion) {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = nil
        Task {
            do {
                try await store.addComment(path: shown.path, frame: shown.frame.id, region: r, text: text)
                status = nil
            } catch {
                draftText = text
                status = "Comment not saved: \(error.localizedDescription)"
            }
            reloads += 1
        }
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

    /// Hands the comments to the chosen session (`target`); the agent edits the doc, replies and resolves, and the next poll re-renders
    /// the frame and its threads.
    private func send(_ cs: [DesignComment]) {
        guard !cs.isEmpty else { return }
        sentSessionId = nil
        guard let session = target else {
            status = "Choose the session to send comments to."
            return
        }
        let text = DesignCommentPrompt.text(path: shown.path, frame: shown.frame, comments: cs)
        let n = cs.count
        status = "Sending…"
        Task {
            let outcome = await withCheckedContinuation { c in session.submit(text) { c.resume(returning: $0) } }
            switch outcome {
            case .delivered:
                for c in cs { store.sentTo[c.id] = session.meta.id }
                sentSessionId = session.meta.id
                status = "Sent \(n) comment\(n == 1 ? "" : "s") to"
            case .rejected(let reason), .aborted(let reason): status = "Not sent: \(reason)"
            }
        }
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
