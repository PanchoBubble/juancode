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
    let close: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = model.designs
        let project = model.agentMapProject.map(mainCheckoutFolder)
        Group {
            if let shown = store.shown {
                DesignFrameViewer(shown: shown, pin: $pin, mapSessions: Set(onMap.keys), scope: $allProjects)
                    .id(shown.path)
            } else {
                VStack(spacing: 0) {
                    tabs
                    HStack(spacing: 0) {
                        DesignList(mapSessions: Set(onMap.keys), allProjects: $allProjects, hide: close)
                            .frame(width: DesignList.width)
                        VStack(spacing: 12) {
                            if let error = store.error {
                                Text("Designs unavailable: \(error)")
                            } else if !store.loaded {
                                WorkspaceProgress(value: nil, label: "Loading designs")
                            } else {
                                Text("No design to display").font(.headline)
                                Text("Choose a design or add a .fig file to your project’s designs folder.")
                            }
                            Button("Back to map", action: close)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .onChange(of: project) { _, project in
            if let path = store.requestedPath, let project, store.docs[project]?.contains(where: { $0.path == path }) != true {
                store.requestedPath = nil
            }
            guard let project, let shown = store.shown, shown.project != project else { return }
            pin = nil
            store.shown = store.openingFrame(project: project)
        }
    }
}

struct DesignList: View {
    static let width: CGFloat = 184
    let mapSessions: Set<String>?
    @Binding var allProjects: Bool?
    var selectedComponent: String?
    var select: ((DesignComponent) -> Void)?
    /// The Architecture tab's list: its topics, each with its model's views.
    var architecture = false
    let hide: () -> Void
    @State private var components = false
    @State private var filter = ""
    @State private var expanded = true
    @Environment(AppModel.self) private var model
    @State private var collapsed: Set<String> = []
    @State private var search = ""
    @AppStorage(DesignCanvasSwitch.key) private var liveCanvas = false

    private var store: DesignsStore { model.designs }
    private var listed: [String: [DesignDoc]] { architecture ? store.architectureDocs : store.docs }
    private var current: ShownDesignFrame? {
        architecture ? store.architectureShown(project: model.agentMapProject.map(mainCheckoutFolder)) : store.shown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(architecture ? "Architecture" : "Designs").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(action: hide) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain).help(architecture ? "Close architecture" : "Hide designs")
                    .accessibilityLabel(architecture ? "Close architecture" : "Hide designs")
            }.frame(height: 46).padding(.horizontal, 12)
            if select != nil {
                Picker("Design browser", selection: $components) {
                    Text("Projects").tag(false)
                    Text("Components").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                .padding(.horizontal, 9).padding(.bottom, 8)
            }
            TextField(components ? "Search components" : architecture ? "Search diagrams and views" : "Search designs and states", text: components ? $filter : $search)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .accessibilityLabel(components ? "Search components" : architecture ? "Search diagrams and views" : "Search designs, pages and states")
                .padding(.horizontal, 9).padding(.bottom, 8)
            if components, let shown = store.shown {
                componentList(shown)
            } else {
                projectList
            }
        }
        .background(WorkspaceTheme.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(WorkspaceTheme.border).frame(width: 1) }
    }

    private func componentList(_ shown: ShownDesignFrame) -> some View {
        let pages = store.pages[shown.path] ?? []
        let items = pages.flatMap { $0.components ?? [] }
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Button { expanded.toggle() } label: {
                    Label((shown.docName as NSString).deletingPathExtension,
                          systemImage: expanded ? "chevron.down" : "chevron.right")
                        .lineLimit(1).font(.system(size: 12, weight: .semibold)).frame(height: 26)
                }.buttonStyle(.plain).clickCursor()
                if expanded || !query.isEmpty {
                    if pages.first?.components == nil {
                        note("Restart the sidecar to list components.")
                    } else if matches.isEmpty {
                        Text(items.isEmpty ? "No components in this design." : "No matching components.")
                            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                            .lineLimit(1).minimumScaleFactor(0.9).padding(.vertical, 6)
                    }
                    ForEach(matches) { item in
                        let active = item.id == selectedComponent
                        Button { select?(item) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "square.grid.2x2.fill").rotationEffect(.degrees(45)).font(.system(size: 10))
                                Text(item.name).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? WorkspaceTheme.accent : WorkspaceTheme.text)
                            .padding(.horizontal, 8).frame(height: 27).contentShape(Rectangle())
                            .background(RoundedRectangle(cornerRadius: 6).fill(active ? WorkspaceTheme.selection : .clear))
                        }
                        .buttonStyle(.plain).clickCursor().help(item.name).accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 7)
        }
    }

    private var projectList: some View {
        let scoped = listed.filter { project, _ in
            (mapSessions == nil && !architecture) || (model.agentMapProject.map { mainCheckoutFolder($0) == project } ?? true)
        }
        let mine = scoped.mapValues { docs in
            docs.filter { doc in
                guard let mapSessions, let id = model.designSessionId(doc.path) else { return false }
                return mapSessions.contains(id)
            }
        }.filter { !$0.value.isEmpty }
        let mineCount = mine.values.reduce(0) { $0 + $1.count }
        let mineUnseen = store.seenState.unseenCount(in: mine)
        let allCount = scoped.values.reduce(0) { $0 + $1.count }
        // Default to every project when this map's scope would hide something to review.
        let all = mapSessions == nil || (allProjects ?? (mineCount == 0 || store.seenState.unseenCount(in: scoped) > mineUnseen))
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
        return VStack(alignment: .leading, spacing: 0) {
            if mapSessions != nil {
                Menu {
                    Button("Edited on this map · \(mineCount)") { allProjects = false }
                    Button("All projects · \(allCount)") { allProjects = true }
                } label: {
                    Text(all ? "All projects · \(allCount)" : "Edited on this map · \(mineCount)")
                }.controlSize(.small).padding(.horizontal, 8).accessibilityLabel("Scope")
            }
            if store.seenState.unseenCount(in: docs) > 0 {
                Button("Mark shown scope seen") { store.markSeen(in: docs) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.accent)
                    .padding(.horizontal, 12).padding(.vertical, 5)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let error = store.error {
                        note("Designs unavailable: \(error)")
                    } else if !store.loaded {
                        WorkspaceProgress(value: nil, label: "Loading designs").padding(8)
                    } else if docs.isEmpty {
                        note(architecture ? (query.isEmpty ? "No architecture diagrams. Put them in <project>/architecture/<topic>/model.c4." : "No matching diagrams.")
                                 : !query.isEmpty ? "No matching designs." : all ? "No design docs. Put .fig files under <project>/designs/."
                                 : "No session on this map has edited a design yet.")
                    }
                    ForEach(projects(docs), id: \.self) { project in projectSection(project, docs[project] ?? []) }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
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
        let isShown = current?.path == doc.path
        let isUnseen = store.unseen(doc)
        let isNew = store.isNew(doc)
        Button { open(project, doc) } label: {
            HStack(spacing: 6) {
                Image(systemName: isShown ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(WorkspaceTheme.secondary).frame(width: 10)
                Text(architecture ? doc.name : (doc.name as NSString).deletingPathExtension).font(.system(size: 12, weight: isShown || isUnseen ? .semibold : .regular))
                    .foregroundStyle(isShown ? WorkspaceTheme.accent : WorkspaceTheme.text).lineLimit(1).truncationMode(.middle)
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
            }
            .padding(.horizontal, 6).padding(.leading, 4).frame(height: 26).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(isShown ? WorkspaceTheme.selection : .clear))
        }
        .buttonStyle(.plain).clickCursor().help(doc.path)
        .accessibilityAddTraits(isShown ? .isSelected : [])
        if isShown, architecture {
            ForEach((store.pages[doc.path] ?? []).flatMap(\.frames)) { view in
                let active = current?.frame.id == view.id
                Button { store.openArchitecture(doc.path); store.architectureViews[doc.path] = view.id } label: {
                    Text(view.name).font(.system(size: 11, weight: active ? .semibold : .regular)).lineLimit(1)
                        .foregroundStyle(active ? WorkspaceTheme.accent : WorkspaceTheme.text)
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor().padding(.leading, 24).help(view.name)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        } else if isShown, let shown = store.shown {
            ForEach(store.pages[doc.path] ?? []) { page in
                ForEach(DesignScreen.group(page.frames)) { screen in
                    let active = shown.screen.id == screen.id
                    Button {
                        if let first = screen.states.first { store.show(path: doc.path, frameId: first.id) }
                    } label: {
                        Label(screen.name, systemImage: active ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: active ? .semibold : .regular)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 22).contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.leading, 24).help(screen.name)
                    if active, liveCanvas, store.canvasProblem == nil, screen.states.count > 1 {
                        Text("STATES   ←  →").font(.system(size: 10)).foregroundStyle(.secondary).padding(.leading, 36)
                        ForEach(screen.states) { stateCard(shown, screen, $0) }
                    }
                }
            }
        }
    }

    /// Opens the doc's first frame over the map; its other states are one click away below.
    private func open(_ project: String, _ doc: DesignDoc) {
        if architecture { return store.openArchitecture(doc.path) }
        store.markSeen(doc.path) // even when it is already shown or its frames have not loaded
        if store.shown?.path == doc.path { return }
        guard let screen = (store.pages[doc.path] ?? []).lazy.flatMap({ DesignScreen.group($0.frames) }).first,
              let frame = screen.states.first else { return }
        store.shown = ShownDesignFrame(project: project, path: doc.path, docName: doc.name, frame: frame, screen: screen)
    }

    private func stateCard(_ shown: ShownDesignFrame, _ screen: DesignScreen, _ s: DesignFrame) -> some View {
        let current = s.id == shown.frame.id
        return Button { store.show(path: shown.path, frameId: s.id) } label: {
            HStack(spacing: 7) {
                DesignFrameImage(url: DesignRoutes.png(store.base, path: shown.path, frame: s.id,
                                                       scale: DesignRoutes.scale(fitting: 200, width: s.width),
                                                       version: store.frameVersion(shown.path, s.id)))
                    .aspectRatio(max(s.width, 1) / max(s.height, 1), contentMode: .fit)
                    .frame(width: 30, height: 30)
                Text(screen.stateName(s)).font(.system(size: 11)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(4).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(current ? WorkspaceTheme.selection : .clear))
        }
        .buttonStyle(.plain).clickCursor().padding(.leading, 26)
        .help(screen.stateName(s)).accessibilityAddTraits(current ? .isSelected : [])
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(WorkspaceTheme.secondary).padding(8)
    }
}
