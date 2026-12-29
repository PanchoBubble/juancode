import JuancodeCore
import SwiftUI

/// The Designs tab (juancode-l4im.42): docs edited by sessions on this map, or every
/// project's, grouped by project; the open doc's states; and its design chat.
struct AgentMapDesignsPanel: View {
    let tabs: AgentMapPanelTabs
    /// Sessions on the map: id → title and innermost chain.
    let onMap: [String: (title: String, chain: String?)]
    @Binding var allProjects: Bool?
    /// The design chat's selected pin, shared with the canvas.
    @Binding var pin: String?
    let showOnMap: (String) -> Void
    @Environment(AppModel.self) private var model
    @State private var collapsed: Set<String> = []
    @State private var search = ""
    @AppStorage(DesignCanvasSwitch.key) private var liveCanvas = false

    private var store: DesignsStore { model.designs }

    var body: some View {
        let scoped = store.docs.filter { project, _ in
            model.agentMapProject.map { mainCheckoutFolder($0) == project } ?? true
        }
        let mine = scoped.mapValues { $0.filter { owner($0) != nil } }.filter { !$0.value.isEmpty }
        let mineCount = mine.values.reduce(0) { $0 + $1.count }
        let mineUnseen = store.seenState.unseenCount(in: mine)
        let allCount = scoped.values.reduce(0) { $0 + $1.count }
        let all = allProjects ?? (mineCount == 0 || (mineUnseen == 0 && store.seenState.unseenCount(in: scoped) > 0))
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let docs = (all ? scoped : mine).mapValues { docs in
            docs.filter { doc in
                query.isEmpty || doc.path.localizedCaseInsensitiveContains(query)
                    || doc.name.localizedCaseInsensitiveContains(query)
                    || (store.pages[doc.path] ?? []).contains { page in
                        page.name.localizedCaseInsensitiveContains(query)
                            || page.frames.contains { $0.name.localizedCaseInsensitiveContains(query) }
                    }
            }
        }.filter { !$0.value.isEmpty }
        VStack(alignment: .leading, spacing: 0) {
            tabs
            HStack(spacing: 6) {
                Text("Scope").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                DesignScopeChip(title: "Edited on this map · \(mineCount)", on: !all) { allProjects = false }
                DesignScopeChip(title: "All projects · \(allCount)", on: all) { allProjects = true }
                Spacer(minLength: 4)
                if store.seenState.unseenCount(in: docs) > 0 {
                    Button("Mark shown scope seen") { store.markSeen(in: docs) }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.accent).clickCursor()
                        .help("Clear the New and Updated marks on the design docs in this scope")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            DesignCanvasSwitch().padding(.horizontal, 16).padding(.bottom, 10)
            TextField("Search designs, pages and states", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search designs, pages and states")
                .padding(.horizontal, 16).padding(.bottom, 8)
            VSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if let error = store.error {
                            note("Designs unavailable: \(error)")
                        } else if !store.loaded {
                            WorkspaceProgress(value: nil, label: "Loading designs").padding(8)
                        } else if docs.isEmpty {
                            note(!query.isEmpty ? "No matching designs." : all ? "No design docs. Put .fig files under <project>/designs/."
                                     : "No session on this map has edited a design yet.")
                        }
                        ForEach(projects(docs), id: \.self) { project in projectSection(project, docs[project] ?? []) }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 10)
                }
                .frame(minHeight: 80, idealHeight: store.shown == nil ? nil : 150, maxHeight: .infinity)
                if let shown = store.shown {
                    ScrollView { states(shown) }
                        .frame(minHeight: 100, idealHeight: 190, maxHeight: .infinity)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text("DESIGN CHAT").font(.system(size: 10, weight: .semibold)).kerning(0.6)
                                .foregroundStyle(WorkspaceTheme.secondary)
                            if let s = model.designSessionId(shown.path).flatMap({ onMap[$0]?.title }) {
                                Text("with \(s)").font(.system(size: 10.5)).foregroundStyle(WorkspaceTheme.secondary)
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 12)
                        DesignChatPanel(shown: shown, selected: $pin, mapStyle: true)
                        Text(liveCanvas && store.canvasProblem == nil
                            ? "double-click text to edit · ⌘Z undo · to pin a comment, switch View to Pictures"
                            : "click canvas: pin and type there · ← → states · esc cancels the pin, then returns to the map")
                            .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                            .padding(.horizontal, 16).padding(.bottom, 10)
                    }
                    .frame(minHeight: 160, maxHeight: .infinity)
                }
            }
            if store.shown == nil {
                Text("pick a doc: it opens over the map, which stays where you left it")
                    .font(.system(size: 10)).foregroundStyle(WorkspaceTheme.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .background(WorkspaceTheme.panel)
        .overlay(alignment: .leading) { Rectangle().fill(WorkspaceTheme.border).frame(width: 1) }
        .onAppear(perform: reconcileProject)
        .onChange(of: model.agentMapProject) { _, _ in reconcileProject() }
        .task(id: model.designProjects) { await store.poll(projects: model.designProjects) }
    }

    private func reconcileProject() {
        guard let project = model.agentMapProject, let shown = store.shown,
              mainCheckoutFolder(project) != shown.project else { return }
        store.shown = nil
        store.selectedComment = nil
        pin = nil
    }

    /// The map session that last edited the doc (or is editing it now).
    private func owner(_ doc: DesignDoc) -> String? {
        model.designSessionId(doc.path)
    }

    /// Newest-changed project first.
    private func projects(_ docs: [String: [DesignDoc]]) -> [String] {
        func newest(_ p: String) -> Double { docs[p]?.map(\.mtimeMs).max() ?? 0 }
        return docs.keys.sorted { (newest($0), $1) > (newest($1), $0) }
    }

    @ViewBuilder private func projectSection(_ project: String, _ docs: [DesignDoc]) -> some View {
        let open = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !collapsed.contains(project)
        let unseenInProject = docs.count { store.unseen($0) }
        Button {
            if open { collapsed.insert(project) } else { collapsed.remove(project) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(WorkspaceTheme.secondary).frame(width: 10)
                Text(URL(fileURLWithPath: project).lastPathComponent).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.text).lineLimit(1)
                Text("\(docs.count)").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                if unseenInProject > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(WorkspaceTheme.accent).frame(width: 5, height: 5)
                        Text("\(unseenInProject)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(WorkspaceTheme.accent)
                    }
                    .help("\(unseenInProject) design\(unseenInProject == 1 ? "" : "s") to review")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help(project)
        if open {
            ForEach(docs.sorted { $0.mtimeMs > $1.mtimeMs }) { docRow(project, $0) }
        }
    }

    @ViewBuilder private func docRow(_ project: String, _ doc: DesignDoc) -> some View {
        let isShown = store.shown?.path == doc.path
        let isUnseen = store.unseen(doc)
        let isNew = store.isNew(doc)
        Button { open(project, doc) } label: {
            HStack(spacing: 6) {
                Image(systemName: isShown ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(WorkspaceTheme.secondary).frame(width: 10)
                Text(doc.name).font(.system(size: 12, weight: isShown || isUnseen ? .semibold : .regular))
                    .foregroundStyle(WorkspaceTheme.text).lineLimit(1).truncationMode(.middle)
                if isUnseen {
                    HStack(spacing: 4) {
                        Circle().fill(WorkspaceTheme.accent).frame(width: 6, height: 6)
                        Text(isNew ? "New" : "Updated")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(WorkspaceTheme.accent)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(WorkspaceTheme.accent.opacity(0.14)))
                    .help(isNew ? "New design doc — not opened yet" : "Changed since you last opened it")
                    .accessibilityLabel(isNew ? "New design doc" : "Changed since you last opened it")
                }
                Spacer(minLength: 4)
                Text(Date(timeIntervalSince1970: doc.mtimeMs / 1000), format: .relative(presentation: .named))
                    .font(.system(size: 10.5)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.leading, 12).frame(height: 24).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(isShown ? 0.07 : 0)))
        }
        .buttonStyle(.plain).clickCursor().help(doc.path)
        .accessibilityAddTraits(isShown ? .isSelected : [])
        if isShown, let id = owner(doc), let s = onMap[id] {
            HStack(spacing: 6) {
                Circle().fill(WorkspaceTheme.secondary).frame(width: 8, height: 8)
                Text("edited by \(s.title) · \(s.chain ?? "unchained")").font(.system(size: 11))
                    .foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button("Open session") {
                    Task { if await model.reactivate(id) { showOnMap(id) } }
                }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.accent).clickCursor()
                    .help("Back to the map, travelled to \(s.title)")
            }
            .padding(.leading, 36).padding(.trailing, 6).frame(height: 22)
        }
    }

    /// Opens the doc's first frame over the map; its other states are one click away below.
    private func open(_ project: String, _ doc: DesignDoc) {
        store.markSeen(doc.path) // even when it is already shown or its frames have not loaded
        if store.shown?.path == doc.path { return }
        guard let screen = (store.pages[doc.path] ?? []).lazy.flatMap({ DesignScreen.group($0.frames) }).first,
              let frame = screen.states.first else { return }
        store.shown = ShownDesignFrame(project: project, path: doc.path, docName: doc.name, frame: frame, screen: screen)
    }

    /// Every state of the open doc as a thumbnail; a click travels the canvas there.
    private func states(_ shown: ShownDesignFrame) -> some View {
        let screens = (store.pages[shown.path] ?? []).flatMap { DesignScreen.group($0.frames) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("STATES").font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(WorkspaceTheme.secondary)
                Text("what each one looks like · click to travel there").font(.system(size: 10.5))
                    .foregroundStyle(WorkspaceTheme.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(screens) { screen in
                        ForEach(screen.states) { s in stateCard(shown, screen, s) }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func stateCard(_ shown: ShownDesignFrame, _ screen: DesignScreen, _ s: DesignFrame) -> some View {
        let current = s.id == shown.frame.id
        let pins = DesignChatPins.onCanvas(store.chats[shown.path] ?? [], draft: store.drafts[shown.path], frame: s.id)
        return Button {
            store.shown = ShownDesignFrame(project: shown.project, path: shown.path, docName: shown.docName, frame: s, screen: screen)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: s.id,
                                                       scale: DesignRoutes.scale(fitting: 200, width: s.width),
                                                       version: store.frameVersion(shown.path, s.id)))
                    .aspectRatio(max(s.width, 1) / max(s.height, 1), contentMode: .fit)
                    .frame(width: 70, height: 96)
                    .background(Color.black.opacity(0.25))
                VStack(alignment: .leading, spacing: 0) {
                    Text(screen.name).foregroundStyle(WorkspaceTheme.secondary)
                    Text(screen.stateName(s)).fontWeight(current ? .semibold : .regular).foregroundStyle(WorkspaceTheme.text)
                }
                .font(.system(size: 10.5)).lineLimit(1).frame(width: 70, alignment: .leading)
                .overlay(alignment: .bottomTrailing) {
                    // The pins on this state, numbered as on the canvas and in the chat.
                    HStack(spacing: -4) { ForEach(pins.prefix(2)) { DesignPinBadge(number: $0.number, state: $0.state) } }
                }
            }
            .padding(6).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(current ? 0.08 : 0.03)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(current ? WorkspaceTheme.accent : Color.white.opacity(0.08),
                                                                     lineWidth: current ? 1.5 : 1))
        }
        .buttonStyle(.plain).clickCursor()
        .help("\(screen.name) / \(screen.stateName(s))")
        .accessibilityLabel("\(screen.name), \(screen.stateName(s))" + (pins.isEmpty ? "" : ", \(pins.count) pin\(pins.count == 1 ? "" : "s")"))
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).padding(8)
    }
}

private struct DesignScopeChip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        WorkspaceButton(role: on ? .selected : .secondary, action: action) {
            Text(title).lineLimit(1)
        }
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}
