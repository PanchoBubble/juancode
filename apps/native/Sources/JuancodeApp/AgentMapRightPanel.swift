import JuancodeCore
import SwiftUI

// The map's right panel (juancode-l4im.41, .42, .46). Design: designs/pebbles-v2-fable.fig,
// frames 'PRs open', 'Designs open' and 'Assistant open'. One header with a tab per panel,
// the active one filled, so the owner switches panels in place; Tickets (juancode-l4im.45)
// has no frame and follows the PRs panel.

enum MapPanelTab: CaseIterable, Hashable {
    case prs, designs, assistant, tickets
}

/// The tab strip every right panel opens with: the panels, then esc and close.
struct AgentMapPanelTabs: View {
    let active: MapPanelTab
    let prs: Int
    var unseenDesigns: Int = 0
    let pick: (MapPanelTab) -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(MapPanelTab.allCases, id: \.self) { t in
                        let on = t == active
                        let badge = t == .designs && unseenDesigns > 0
                        Button { pick(t) } label: {
                            HStack(spacing: 5) {
                                if badge {
                                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                                }
                                Text(Self.title(t, prs: prs, unseenDesigns: unseenDesigns))
                                    .font(.system(size: 12, weight: on || badge ? .semibold : .regular))
                                    .lineLimit(1).fixedSize()
                                    .foregroundStyle(badge && !on ? Color.accentColor : (on ? AgentMapStyle.label : AgentMapStyle.labelDim))
                            }
                            .padding(.horizontal, 11).frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(badge && !on ? Color.accentColor.opacity(0.12) : Color.white.opacity(on ? 0.1 : 0)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(badge && !on ? Color.accentColor.opacity(0.35) : Color.white.opacity(on ? 0.12 : 0)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).clickCursor()
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: 4) {
                Text("esc").font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).fixedSize()
                MapCloseButton(action: close).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .help("Close the panel (Esc)").accessibilityLabel("Close the panel")
            }
        }
        .padding(.horizontal, 12).frame(height: 52)
        .overlay(alignment: .bottom) { Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1) }
    }

    static func title(_ t: MapPanelTab, prs: Int, unseenDesigns: Int = 0) -> String {
        switch t {
        case .prs: "PRs \(prs)"
        case .designs: unseenDesigns > 0 ? "Designs \(unseenDesigns)" : "Designs"
        case .assistant: "Assistant"
        case .tickets: "Tickets"
        }
    }
}

/// The map's × button. A `.plain` button hit-tests only the glyph's opaque strokes, so a bare
/// `xmark` missed most clicks (juancode-map-designs-close); this one takes the whole square.
struct MapCloseButton: View {
    var glyph: CGFloat = 11
    var side: CGFloat = 26
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: glyph, weight: .semibold))
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
    }
}

/// A scope chip as the right panels draw them: filled when on.
struct MapScopeChip: View {
    let title: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(on ? Color.white.opacity(0.14) : .clear))
                .overlay(Capsule().strokeBorder(Color.white.opacity(on ? 0.2 : 0.1)))
        }
        .buttonStyle(.plain).clickCursor()
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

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

    private var store: DesignsStore { model.designs }

    var body: some View {
        let mine = store.docs.mapValues { $0.filter { owner($0) != nil } }.filter { !$0.value.isEmpty }
        let mineCount = mine.values.reduce(0) { $0 + $1.count }
        let mineUnseen = store.seenState.unseenCount(in: mine)
        let allCount = store.docs.values.reduce(0) { $0 + $1.count }
        let all = allProjects ?? (mineCount == 0 || (mineUnseen == 0 && store.unseenCount > 0))
        let docs = all ? store.docs : mine
        VStack(alignment: .leading, spacing: 0) {
            tabs
            HStack(spacing: 6) {
                Text("Scope").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                MapScopeChip(title: "Edited on this map · \(mineCount)", on: !all) { allProjects = false }
                MapScopeChip(title: "All projects · \(allCount)", on: all) { allProjects = true }
                Spacer(minLength: 4)
                if store.unseenCount > 0 {
                    Button("Mark all seen") { store.markAllSeen() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
                        .help("Clear the New and Updated marks on every design doc")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let error = store.error {
                        note("Designs unavailable: \(error)")
                    } else if !store.loaded {
                        ProgressView().controlSize(.small).padding(8)
                    } else if docs.isEmpty {
                        note(all ? "No design docs. Put .fig files under <project>/designs/."
                                 : "No session on this map has edited a design yet.")
                    }
                    ForEach(projects(docs), id: \.self) { project in projectSection(project, docs[project] ?? []) }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
            .frame(maxHeight: store.shown == nil ? .infinity : 150)
            if let shown = store.shown {
                Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
                states(shown)
                Rectangle().fill(AgentMapStyle.groundEdge).frame(height: 1)
                HStack(spacing: 6) {
                    Text("DESIGN CHAT").font(.system(size: 10, weight: .semibold)).kerning(0.6)
                        .foregroundStyle(AgentMapStyle.labelDim)
                    if let s = store.doc(shown.path)?.sessionId.flatMap({ onMap[$0]?.title }) {
                        Text("with \(s)").font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 12)
                DesignChatPanel(shown: shown, selected: $pin, mapStyle: true)
                Text("click canvas: pin and type there · ← → states · esc cancels the pin, then returns to the map")
                    .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            } else {
                Text("pick a doc: it opens over the map, which stays where you left it")
                    .font(.system(size: 10)).foregroundStyle(AgentMapStyle.labelDim)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .background(AgentMapStyle.canvas)
        .overlay(alignment: .leading) { Rectangle().fill(AgentMapStyle.groundEdge).frame(width: 1) }
        .task(id: model.designProjects) { await store.poll(projects: model.designProjects) }
    }

    /// The map session that last edited the doc (or is editing it now).
    private func owner(_ doc: DesignDoc) -> String? {
        [store.editing[doc.path]?.sessionId, doc.sessionId].compactMap { $0 }.first { onMap[$0] != nil }
    }

    /// Newest-changed project first.
    private func projects(_ docs: [String: [DesignDoc]]) -> [String] {
        func newest(_ p: String) -> Double { docs[p]?.map(\.mtimeMs).max() ?? 0 }
        return docs.keys.sorted { (newest($0), $1) > (newest($1), $0) }
    }

    @ViewBuilder private func projectSection(_ project: String, _ docs: [DesignDoc]) -> some View {
        let open = !collapsed.contains(project)
        let unseenInProject = docs.count { store.unseen($0) }
        Button {
            if open { collapsed.insert(project) } else { collapsed.remove(project) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim).frame(width: 10)
                Text(URL(fileURLWithPath: project).lastPathComponent).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AgentMapStyle.label).lineLimit(1)
                Text("\(docs.count)").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                if unseenInProject > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                        Text("\(unseenInProject)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.accentColor)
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
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim).frame(width: 10)
                Text(doc.name).font(.system(size: 12, weight: isShown || isUnseen ? .semibold : .regular))
                    .foregroundStyle(AgentMapStyle.label).lineLimit(1).truncationMode(.middle)
                if isUnseen {
                    HStack(spacing: 4) {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                        Text(isNew ? "New" : "Updated")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    .help(isNew ? "New design doc — not opened yet" : "Changed since you last opened it")
                    .accessibilityLabel(isNew ? "New design doc" : "Changed since you last opened it")
                }
                Spacer(minLength: 4)
                Text(Date(timeIntervalSince1970: doc.mtimeMs / 1000), format: .relative(presentation: .named))
                    .font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.leading, 12).frame(height: 24).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(isShown ? 0.07 : 0)))
        }
        .buttonStyle(.plain).clickCursor().help(doc.path)
        .accessibilityAddTraits(isShown ? .isSelected : [])
        if isShown, let id = owner(doc), let s = onMap[id] {
            HStack(spacing: 6) {
                Circle().fill(AgentMapStyle.labelDim).frame(width: 8, height: 8)
                Text("edited by \(s.title) · \(s.chain ?? "unchained")").font(.system(size: 11))
                    .foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                Spacer(minLength: 4)
                Button("Show on map") { showOnMap(id) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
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
                Text("STATES").font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(AgentMapStyle.labelDim)
                Text("what each one looks like · click to travel there").font(.system(size: 10.5))
                    .foregroundStyle(AgentMapStyle.labelDim)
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
                    Text(screen.name).foregroundStyle(AgentMapStyle.labelDim)
                    Text(screen.stateName(s)).fontWeight(current ? .semibold : .regular).foregroundStyle(AgentMapStyle.label)
                }
                .font(.system(size: 10.5)).lineLimit(1).frame(width: 70, alignment: .leading)
                .overlay(alignment: .bottomTrailing) {
                    // The pins on this state, numbered as on the canvas and in the chat.
                    HStack(spacing: -4) { ForEach(pins.prefix(2)) { DesignPinBadge(number: $0.number, state: $0.state) } }
                }
            }
            .padding(6).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(current ? 0.08 : 0.03)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(current ? Color.accentColor : Color.white.opacity(0.08),
                                                                     lineWidth: current ? 1.5 : 1))
        }
        .buttonStyle(.plain).clickCursor()
        .help("\(screen.name) / \(screen.stateName(s))")
        .accessibilityLabel("\(screen.name), \(screen.stateName(s))" + (pins.isEmpty ? "" : ", \(pins.count) pin\(pins.count == 1 ? "" : "s")"))
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim).padding(8)
    }
}
