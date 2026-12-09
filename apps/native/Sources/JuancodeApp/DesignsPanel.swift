import AppKit
import SwiftUI
import JuancodeCore

// The right rail's Designs tab (juancode-st5u.3): the selected project's design docs
// (`<project>/designs/**/*.fig`) and their frames, read from the sidecar's design
// service. A click draws the frame large over the main area (`DesignFrameViewer`).

/// The frame drawn large in the main area.
struct ShownDesignFrame: Equatable {
    /// The project the rail listed it from; the viewer keeps that list polled.
    var project: String
    var path: String
    var docName: String
    var frame: DesignFrame
}

@MainActor
@Observable
final class DesignsStore {
    private(set) var project: String?
    private(set) var docs: [DesignDoc] = []
    /// Pages by doc path, as of `fetchedAt[path]`.
    private(set) var pages: [String: [DesignPage]] = [:]
    private(set) var docErrors: [String: String] = [:]
    /// The listing failed (the sidecar is down, most likely).
    private(set) var error: String?
    private(set) var loaded = false
    /// Any navigation clears it (`AppModel.beginNavigationChange`).
    var shown: ShownDesignFrame?
    @ObservationIgnored private var fetchedAt: [String: Double] = [:]
    /// The rail and the viewer each run `poll` (juancode-rr1a); this keeps it one refresh per period.
    @ObservationIgnored private var lastRefresh = Date.distantPast
    let base = NativeAssistantClient.ownerLocalURL

    func version(_ path: String) -> Double? { docs.first { $0.path == path }?.mtimeMs }

    /// Polls the project's doc list until cancelled. The list is a readdir + stat on the
    /// sidecar; a doc's frames are refetched only when its `mtimeMs` moved (juancode-g6gr).
    /// shortcut: polling, not a pushed event; switch to a sidecar event if 3 s lag or the
    /// idle requests ever matter.
    func poll(project: String?) async {
        if project != self.project {
            self.project = project
            docs = []; pages = [:]; docErrors = [:]; fetchedAt = [:]; error = nil; loaded = false
            lastRefresh = .distantPast
        }
        guard let project else { return }
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastRefresh) >= 2.5 {
                lastRefresh = Date()
                await refresh(project)
            }
            await Nap.duration(.seconds(3))
        }
    }

    private func refresh(_ project: String) async {
        let listed: [DesignDoc]
        do {
            listed = try await get(DesignRoutes.docs(base, project: project))
        } catch {
            guard project == self.project else { return }
            self.error = error.localizedDescription
            loaded = true
            return
        }
        guard project == self.project else { return }
        docs = listed; error = nil; loaded = true
        let paths = Set(listed.map(\.path))
        pages = pages.filter { paths.contains($0.key) }
        fetchedAt = fetchedAt.filter { paths.contains($0.key) }
        for doc in listed where fetchedAt[doc.path] != doc.mtimeMs {
            // Marked before the fetch: a broken doc is retried when it changes, not every poll.
            fetchedAt[doc.path] = doc.mtimeMs
            do {
                let p: [DesignPage] = try await get(DesignRoutes.frames(base, path: doc.path))
                guard project == self.project else { return }
                pages[doc.path] = p
                docErrors[doc.path] = nil
            } catch {
                guard project == self.project else { return }
                docErrors[doc.path] = error.localizedDescription
            }
        }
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

struct DesignsRailPanel: View {
    @Environment(AppModel.self) private var model
    /// The selected session's project.
    let root: String?

    var body: some View {
        let store = model.designs
        Group {
            if root == nil {
                EmptyPanelState(icon: "paintpalette", title: "No project",
                                text: "Select a session to see its project's designs.") { EmptyView() }
            } else if let error = store.error {
                EmptyPanelState(icon: "exclamationmark.triangle", title: "Designs unavailable",
                                text: "The juancode sidecar did not answer: \(error)") { EmptyView() }
            } else if !store.loaded {
                ProgressView().controlSize(.small).padding(20)
            } else if store.docs.isEmpty {
                EmptyPanelState(icon: "paintpalette", title: "No design docs",
                                text: "Put .fig files under designs/ in this project.") { EmptyView() }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(store.docs) { doc in docSection(doc, store) }
                    }
                    .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: root) { await store.poll(project: root) }
    }

    @ViewBuilder private func docSection(_ doc: DesignDoc, _ store: DesignsStore) -> some View {
        Text(doc.name).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            .help(doc.path)
        if let error = store.docErrors[doc.path] {
            Text(error).font(.system(size: 10.5)).foregroundStyle(.red)
        } else if let pages = store.pages[doc.path] {
            ForEach(pages) { page in
                if pages.count > 1 {
                    Text(page.name).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                ForEach(page.frames) { frame in frameRow(doc, frame, store) }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func frameRow(_ doc: DesignDoc, _ frame: DesignFrame, _ store: DesignsStore) -> some View {
        let selected = store.shown?.path == doc.path && store.shown?.frame.id == frame.id
        return Button { open(doc, frame) } label: {
            VStack(alignment: .leading, spacing: 3) {
                DesignFrameImage(url: DesignRoutes.png(store.base, path: doc.path, frame: frame.id,
                                                       scale: DesignRoutes.scale(fitting: 600, width: frame.width),
                                                       version: doc.mtimeMs))
                    .aspectRatio(frame.width / max(frame.height, 1), contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 160)
                HStack {
                    Text(frame.name).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(Int(frame.width)) × \(Int(frame.height))").foregroundStyle(.secondary)
                }
                .font(.system(size: 10.5))
            }
            .padding(6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.appSelection : Color.primary.opacity(0.04)))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .help("Open \(frame.name)")
    }

    private func open(_ doc: DesignDoc, _ frame: DesignFrame) {
        // The viewer draws over the session; the other main-area overlays step aside.
        model.showingGitHub = false
        model.showingBeads = false
        model.showingToday = false
        model.showingDiffReview = false
        guard let root else { return }
        model.designs.shown = ShownDesignFrame(project: root, path: doc.path, docName: doc.name, frame: frame)
    }
}

/// A frame large in the main area, re-rendered when its doc changes, with its comment
/// threads over it (juancode-st5u.4): click for a pin or drag a box to comment; a marker
/// opens its thread; the open threads list beside the frame and go to the selected
/// session. The image is exactly the frame's aspect ratio, so frame coordinates map
/// onto it linearly.
struct DesignFrameViewer: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame
    @State private var comments: [DesignComment] = []
    @State private var dragging: (CGPoint, CGPoint)?
    @State private var draft: DesignRegion?
    @State private var draftText = ""
    @State private var openThread: String?
    @State private var replyText = ""
    @State private var showResolved = false
    @State private var status: String?
    @State private var reloads = 0

    private var store: DesignsStore { model.designs }
    private var open: [DesignComment] { comments.filter { !$0.resolved } }

    var body: some View {
        let f = shown.frame
        let version = store.version(shown.path) ?? 0
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(shown.docName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                Text(f.name).fontWeight(.semibold).lineLimit(1)
                Text("\(Int(f.width)) × \(Int(f.height))").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Toggle("Resolved", isOn: $showResolved).toggleStyle(.checkbox)
                    .help("Show resolved comments")
                Button { store.shown = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)")
                    .accessibilityLabel("Close design frame")
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            HStack(spacing: 0) {
                DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: f.id,
                                                       scale: min(2, 4096 / max(f.width, f.height, 1)),
                                                       version: version))
                    .aspectRatio(f.width / max(f.height, 1), contentMode: .fit)
                    .overlay { GeometryReader { geo in canvas(geo.size) } }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                todoList.frame(width: 240)
            }
        }
        .background(Color.appSurface)
        // juancode-rr1a: the viewer keeps the doc list polled itself, so an agent's edit
        // or resolve re-renders it with the rail hidden too.
        .task(id: shown.project) { await store.poll(project: shown.project) }
        .task(id: "\(shown.path)|\(f.id)|\(version)|\(reloads)") {
            do {
                comments = try await store.comments(path: shown.path, frame: f.id)
            } catch {
                if !Task.isCancelled { status = "Comments unavailable: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: Canvas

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
            ForEach(Array(comments.enumerated()), id: \.element.id) { i, c in
                if showResolved || !c.resolved { marker(c, number: i + 1, k: k) }
            }
            if let (a, b) = dragging {
                Rectangle().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: abs(b.x - a.x), height: abs(b.y - a.y))
                    .offset(x: min(a.x, b.x), y: min(a.y, b.y))
                    .allowsHitTesting(false)
            }
            if let draft { draftMarker(draft, k: k) }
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

    @ViewBuilder private func marker(_ c: DesignComment, number: Int, k: Double) -> some View {
        let color: Color = c.resolved ? .secondary : .orange
        box(c.region, k: k, color: color)
        Button { openThread = c.id; replyText = ""; draft = nil } label: { badge("\(number)", color: color) }
            .buttonStyle(.plain)
            .clickCursor()
            .help(c.text)
            .accessibilityLabel("Comment \(number): \(c.text)")
            .offset(x: c.region.x * k - 9, y: c.region.y * k - 9)
            .popover(isPresented: Binding(get: { openThread == c.id },
                                          set: { if !$0, openThread == c.id { openThread = nil } })) {
                thread(c, number: number)
            }
    }

    @ViewBuilder private func draftMarker(_ r: DesignRegion, k: Double) -> some View {
        box(r, k: k, color: .accentColor)
        badge("+", color: .accentColor)
            .offset(x: r.x * k - 9, y: r.y * k - 9)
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
            }
            entry(c.author, c.text)
            ForEach(c.replies) { entry($0.author, $0.text) }
            if !c.nodeIds.isEmpty {
                Text("Layers: \(c.nodeIds.joined(separator: ", "))")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(2).textSelection(.enabled)
            }
            TextField("Reply", text: $replyText, axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.roundedBorder)
                .onSubmit { update(c.id, reply: replyText) }
            HStack {
                Button(c.resolved ? "Reopen" : "Resolve") { update(c.id, resolved: !c.resolved) }
                Spacer()
                Button("Send to agent") { send([c]) }
                    .help("Send this comment to the selected session")
            }
        }
        .padding(12).frame(width: 320)
    }

    private func entry(_ author: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(author).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The frame's to-do list: its open threads, oldest first.
    private var todoList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Open comments").font(.system(size: 11, weight: .semibold))
                Text("\(open.count)").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("Send all") { send(open) }
                    .controlSize(.small)
                    .disabled(open.isEmpty)
                    .help("Send every open comment to the selected session")
            }
            .padding(10)
            Divider()
            if open.isEmpty {
                Text("Click the frame for a pin, or drag a box, to comment.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(comments.enumerated()), id: \.element.id) { i, c in
                        if !c.resolved {
                            Button { openThread = c.id; replyText = ""; draft = nil } label: {
                                HStack(alignment: .top, spacing: 6) {
                                    badge("\(i + 1)", color: .orange).scaleEffect(0.85)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(c.text).font(.system(size: 11.5)).lineLimit(2)
                                        Text(c.replies.isEmpty ? c.author : "\(c.author) · \(c.replies.count) repl\(c.replies.count == 1 ? "y" : "ies")")
                                            .font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(6)
                                .contentShape(Rectangle())
                                .background(RoundedRectangle(cornerRadius: 5)
                                    .fill(openThread == c.id ? Color.appSelection : .clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(4)
            }
            if let status {
                Divider()
                Text(status).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Actions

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

    /// Hands the comments to the session the viewer is over; the agent edits the doc,
    /// replies and resolves, and the next poll re-renders the frame and its threads.
    private func send(_ cs: [DesignComment]) {
        guard !cs.isEmpty else { return }
        guard let id = model.selection, let session = model.liveSession(id), session.isRunning else {
            status = "Select a running session to send comments to."
            return
        }
        let text = DesignCommentPrompt.text(path: shown.path, frame: shown.frame, comments: cs)
        let n = cs.count
        status = "Sending…"
        Task {
            let outcome = await withCheckedContinuation { c in session.submit(text) { c.resume(returning: $0) } }
            switch outcome {
            case .delivered: status = "Sent \(n) comment\(n == 1 ? "" : "s") to the session"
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
