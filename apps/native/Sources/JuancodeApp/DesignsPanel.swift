import AppKit
import SwiftUI
import JuancodeCore

// The right rail's Designs tab (juancode-st5u.3): the selected project's design docs
// (`<project>/designs/**/*.fig`) and their frames, read from the sidecar's design
// service. A click draws the frame large over the main area (`DesignFrameViewer`).

/// The frame drawn large in the main area.
struct ShownDesignFrame: Equatable {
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
        }
        guard let project else { return }
        while !Task.isCancelled {
            await refresh(project)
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

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw DesignsFailure(message: message ?? "HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(T.self, from: data)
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
        model.designs.shown = ShownDesignFrame(path: doc.path, docName: doc.name, frame: frame)
    }
}

/// A frame large in the main area, re-rendered when its doc changes. The image is
/// exactly the frame's aspect ratio, so frame coordinates map onto it linearly.
struct DesignFrameViewer: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame

    var body: some View {
        let store = model.designs
        let f = shown.frame
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(shown.docName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                Text(f.name).fontWeight(.semibold).lineLimit(1)
                Text("\(Int(f.width)) × \(Int(f.height))").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { store.shown = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help("Close (Esc)")
                    .accessibilityLabel("Close design frame")
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: f.id,
                                                   scale: min(2, 4096 / max(f.width, f.height, 1)),
                                                   version: store.version(shown.path) ?? 0))
                .aspectRatio(f.width / max(f.height, 1), contentMode: .fit)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.appSurface)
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
