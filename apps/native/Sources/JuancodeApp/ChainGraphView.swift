import SwiftUI
import AppKit
import JuancodeCore
import JuancodeDesktop

// The chain graph (juancode-043.8): a chain's members as connected cards. Sessions and
// Oracles show their agent, task and live activity; PRs and tickets show their state.
// A connection is drawn only where something recorded one — a daemon handoff, the
// Beads issue a handoff names, a tracked PR's or ticket's session — and is labelled and
// inspectable. Members nothing links sit in their own "no recorded relationship"
// group: sharing a chain says they belong together, never that one depends on or owns
// another. `ChainGraph` in JuancodeCore decides the nodes, edges, groups and places;
// this file draws them and routes clicks to the chain view's member tabs.

/// The overview's graph mode: an unbounded canvas. Drag or scroll pans, ⌘/⌃-scroll and
/// pinch zoom around the pointer, Center fits the graph, and the mini map jumps.
/// `query` dims the members a search does not match.
struct ChainGraphView: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let query: String

    @AppStorage("chainGraph.zoom") private var zoom: Double = 1
    @AppStorage("chainGraph.vertical") private var vertical = false
    @AppStorage("chainGraph.minimap") private var showMinimap = true
    @State private var selectedEdge: String?
    @State private var focusedNode: ChainGraphNodeID?
    @FocusState private var canvasFocused: Bool
    @State private var panZoom = ChainGraphPanZoom()
    /// Where the graph's top-left corner sits in the viewport, in points.
    @State private var pan: CGSize = .zero
    @State private var viewport: CGSize = .zero
    @State private var dragStart: CGSize?
    @State private var pinchStart: Double?

    // Taller than the default: room for the context meter row (juancode-hd99.9).
    static let metrics = ChainGraphMetrics(card: CGSize(width: 228, height: 116))
    private static let zoomRange: ClosedRange<Double> = 0.25...2

    var body: some View {
        let graph = ChainGraph.build(chain: chain,
                                     handoffs: model.chainHandoffs.handoffs(in: chain.slug),
                                     links: model.chainGraphLinks(chain),
                                     subchains: model.chainGraphSubchains(chain),
                                     handoffsShareRank: vertical)
        let head = ChainGraph.head(chain: chain, handoffs: model.chainHandoffs.handoffs(in: chain.slug))
        let rows = Dictionary(model.chainDetailRows(chain).map { ($0.id, $0) },
                              uniquingKeysWith: { a, _ in a })
        let names = ChainGraphNames(model: model, rows: rows)
        GeometryReader { geo in
            // Laid out once for the window's width; zoom scales it instead of reflowing it.
            let placement = ChainGraphPlacement.place(graph, metrics: Self.metrics,
                                                      width: max(geo.size.width - 48, Self.metrics.card.width),
                                                      vertical: vertical)
            VStack(spacing: 0) {
                toolbar(graph, legend: geo.size.width >= 760, placement: placement,
                        head: head.flatMap { placement.nodes[$0] == nil ? nil : $0 })
                Divider()
                canvas(graph, placement: placement, rows: rows, names: names, head: head)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.appPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.appDivider))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onChange(of: chain.slug) { _, _ in
            selectedEdge = nil
            focusedNode = nil
        }
        .task { await model.refreshAutoHandoffPercent() }
    }

    // MARK: - Chrome

    private func toolbar(_ graph: ChainGraph, legend: Bool, placement: ChainGraphPlacement,
                         head: ChainGraphNodeID?) -> some View {
        HStack(spacing: 10) {
            if let head {
                Button {
                    focusedNode = head
                    center(on: placement.nodes[head])
                } label: {
                    Label("Head", systemImage: "crown.fill").font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Move to the chain's current orchestrator")
                .clickCursor()
            }
            Text(summary(graph))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if legend { ChainGraphLegend() }
            HStack(spacing: 2) {
                Button { fit(placement, in: viewport) } label: { Image(systemName: "scope") }
                    .help("Center the graph and fit it in view (C)")
                    .accessibilityLabel("Center graph")
                Button { showMinimap.toggle() } label: {
                    Image(systemName: showMinimap ? "map.fill" : "map")
                }
                .help(showMinimap ? "Hide the mini map (M)" : "Show the mini map (M)")
                .accessibilityLabel(showMinimap ? "Hide mini map" : "Show mini map")
                Button { setZoom(zoom / 1.2) } label: { Image(systemName: "minus.magnifyingglass") }
                    .help("Zoom out (−)")
                    .accessibilityLabel("Zoom out")
                    .disabled(zoom <= Self.zoomRange.lowerBound)
                Button { setZoom(1) } label: {
                    Text("\(Int((zoom * 100).rounded()))%").font(.caption.monospacedDigit()).frame(minWidth: 34)
                }
                .help("Reset zoom (0)")
                .accessibilityLabel("Reset zoom, now \(Int((zoom * 100).rounded())) percent")
                Button { setZoom(zoom * 1.2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .help("Zoom in (+)")
                    .accessibilityLabel("Zoom in")
                    .disabled(zoom >= Self.zoomRange.upperBound)
            }
            .buttonStyle(.borderless)
            .clickCursor()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func summary(_ graph: ChainGraph) -> String {
        let edges = graph.edges
        let handoffs = edges.filter { if case .handoff = $0.kind { return true } else { return false } }.count
        let open = edges.filter(\.isOpen).count
        var parts: [String] = []
        if model.supportsChainHandoffs {
            parts.append(handoffs == 0 ? "No handoffs recorded"
                         : "\(handoffs) handoff\(handoffs == 1 ? "" : "s")\(open > 0 ? " · \(open) open" : "")")
        } else {
            parts.append("Handoffs unavailable on this daemon")
        }
        let dispatches = edges.filter { $0.kind == .dispatched }.count
        if dispatches > 0 { parts.append("\(dispatches) dispatch\(dispatches == 1 ? "" : "es")") }
        let links = edges.filter { $0.kind == .watchesPr || $0.kind == .tracksTicket }.count
        if links > 0 { parts.append("\(links) tracking link\(links == 1 ? "" : "s")") }
        let nested = graph.groups.flatMap(\.nodes).filter { if case .chain = $0 { return true } else { return false } }.count
            + graph.unconnected.filter { if case .chain = $0 { return true } else { return false } }.count
        if nested > 0 { parts.append("\(nested) nested chain\(nested == 1 ? "" : "s")") }
        if !graph.unconnected.isEmpty { parts.append("\(graph.unconnected.count) unconnected") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Viewport

    /// Zooms keeping `anchor` (a viewport point; its centre when nil) fixed on screen.
    private func setZoom(_ value: Double, at anchor: CGPoint? = nil) {
        let next = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let a = anchor ?? CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let k = next / zoom
        withAnimation(anchor == nil ? .easeOut(duration: 0.12) : nil) {
            pan = CGSize(width: a.x - (a.x - pan.width) * k, height: a.y - (a.y - pan.height) * k)
            zoom = next
        }
    }

    /// Scales the whole graph into view (never past 100%) and centres it.
    private func fit(_ placement: ChainGraphPlacement, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let content = placement.size
        let z = min(max(min((size.width - 48) / max(content.width, 1),
                            (size.height - 48) / max(content.height, 1), 1),
                        Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        withAnimation(.easeOut(duration: 0.2)) {
            zoom = z
            pan = CGSize(width: (size.width - content.width * z) / 2,
                         height: (size.height - content.height * z) / 2)
        }
    }

    /// Moves a graph point (unscaled) to the middle of the viewport.
    private func center(on point: CGPoint, animated: Bool = true) {
        withAnimation(animated ? .easeOut(duration: 0.2) : nil) {
            pan = CGSize(width: viewport.width / 2 - point.x * zoom,
                         height: viewport.height / 2 - point.y * zoom)
        }
    }

    private func center(on frame: CGRect?) {
        if let frame { center(on: CGPoint(x: frame.midX, y: frame.midY)) }
    }

    // MARK: - Canvas

    private func canvas(_ graph: ChainGraph, placement: ChainGraphPlacement,
                        rows: [ChainMemberRef: ChainDetailRow], names: ChainGraphNames,
                        head: ChainGraphNodeID?) -> some View {
        let order = graph.groups.flatMap(\.nodes) + graph.unconnected
        return GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(Array(placement.boxes.enumerated()), id: \.offset) { _, box in
                    ChainGraphGroupBox(box: box, graph: graph)
                }
                ChainGraphEdges(graph: graph, placement: placement, selected: selectedEdge)
                ForEach(order, id: \.self) { node in
                    if let frame = placement.nodes[node] {
                        ChainGraphNodeCard(node: node, row: rowFor(node, rows), names: names,
                                           relationships: graph.edges.filter { $0.from == node || $0.to == node }.count,
                                           dimmed: !matches(node, rows),
                                           focused: canvasFocused && focusedNode == node,
                                           isHead: node == head)
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
                ChainGraphEdgeLabels(graph: graph, placement: placement, names: names,
                                     selected: $selectedEdge)
            }
            .frame(width: placement.size.width, height: placement.size.height, alignment: .topLeading)
            .scaleEffect(zoom, anchor: .topLeading)
            .offset(pan)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .background(ChainGraphGrid(pan: pan, zoom: zoom))
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = dragStart ?? pan
                    dragStart = start
                    pan = CGSize(width: start.width + value.translation.width,
                                 height: start.height + value.translation.height)
                }
                .onEnded { _ in dragStart = nil })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    let start = pinchStart ?? zoom
                    pinchStart = start
                    setZoom(start * value.magnification, at: value.startLocation)
                }
                .onEnded { _ in pinchStart = nil })
            .overlay(alignment: .bottomTrailing) {
                if showMinimap {
                    ChainGraphMinimap(placement: placement, viewport: geo.size, pan: pan, zoom: zoom) {
                        center(on: $0, animated: false)
                    }
                    .padding(10)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case let .active(point): panZoom.pointer = point
                case .ended: panZoom.pointer = nil
                }
            }
            .onAppear {
                panZoom.install(pan: { dx, dy in pan.width += dx; pan.height += dy },
                                zoomBy: { factor, at in setZoom(zoom * factor, at: at) })
            }
            .onDisappear { panZoom.remove() }
            .onChange(of: geo.size, initial: true) { _, size in
                if viewport == .zero { fit(placement, in: size) }
                viewport = size
            }
            // A new chain, or the first sight of this one, starts centred.
            .onChange(of: chain.slug, initial: true) { _, _ in fit(placement, in: geo.size) }
            .focusable()
            .focused($canvasFocused)
            .focusEffectDisabled()
            .onKeyPress(.rightArrow) { move(1, in: order, placement: placement) }
            .onKeyPress(.downArrow) { move(1, in: order, placement: placement) }
            .onKeyPress(.leftArrow) { move(-1, in: order, placement: placement) }
            .onKeyPress(.upArrow) { move(-1, in: order, placement: placement) }
            .onKeyPress(.return) { open(focusedNode) }
            .onKeyPress(characters: CharacterSet(charactersIn: "+=-0cm")) { press in
                switch press.characters {
                case "+", "=": setZoom(zoom * 1.2)
                case "-": setZoom(zoom / 1.2)
                case "c": fit(placement, in: geo.size)
                case "m": showMinimap.toggle()
                default: setZoom(1)
                }
                return .handled
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Chain graph for \(chain.name)")
            .accessibilityHint("Arrow keys move between cards, Return opens the focused card. Drag or scroll pans, Command-scroll zooms, C centers the graph")
        }
    }

    private func rowFor(_ node: ChainGraphNodeID, _ rows: [ChainMemberRef: ChainDetailRow]) -> ChainDetailRow? {
        if case let .member(ref) = node { return rows[ref] }
        return nil
    }

    private func matches(_ node: ChainGraphNodeID, _ rows: [ChainMemberRef: ChainDetailRow]) -> Bool {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        guard let row = rowFor(node, rows) else { return false }
        return ChainDetail.matches(row, query: query)
    }

    private func move(_ by: Int, in order: [ChainGraphNodeID], placement: ChainGraphPlacement) -> KeyPress.Result {
        guard !order.isEmpty else { return .ignored }
        let i = focusedNode.flatMap { order.firstIndex(of: $0) }
        let next = i.map { ($0 + by + order.count) % order.count } ?? (by >= 0 ? 0 : order.count - 1)
        focusedNode = order[next]
        center(on: placement.nodes[order[next]])
        return .handled
    }

    private func open(_ node: ChainGraphNodeID?) -> KeyPress.Result {
        guard let node else { return .ignored }
        ChainGraphNodeCard.open(node, model: model)
        return .handled
    }
}

/// Display names for graph nodes, shared by cards, labels and the inspector.
struct ChainGraphNames {
    let model: AppModel
    let rows: [ChainMemberRef: ChainDetailRow]

    @MainActor
    func title(_ node: ChainGraphNodeID) -> String {
        switch node {
        case let .member(ref): return rows[ref]?.title ?? ref.ref
        case .human: return "You"
        case let .outsideSession(id):
            return model.sessions.first { $0.id == id }?.title ?? "Session \(id.prefix(8))"
        case let .chain(slug): return model.chains[slug]?.name ?? slug
        }
    }
}

// MARK: - Cards

struct ChainGraphNodeCard: View {
    @Environment(AppModel.self) private var model
    let node: ChainGraphNodeID
    let row: ChainDetailRow?
    let names: ChainGraphNames
    let relationships: Int
    let dimmed: Bool
    let focused: Bool
    var isHead = false
    @State private var hovering = false

    /// Open a node: a member's tab in the chain view, an outside session as itself
    /// (which leaves the chain, like any other navigation). "You" opens nothing.
    @MainActor
    static func open(_ node: ChainGraphNodeID, model: AppModel) {
        switch node {
        case let .member(ref): model.selectChainMember(ref)
        case .human: return
        case let .outsideSession(id):
            guard model.sessions.contains(where: { $0.id == id }) else { return }
            model.openOnAgentMap(id)
        case let .chain(slug): model.openChain(slug: slug, mode: .graph)
        }
    }

    var body: some View {
        let face = ChainGraphCardFace(node: node, row: row, model: model, names: names, isHead: isHead)
        Button { Self.open(node, model: model) } label: {
            HStack(spacing: 0) {
                Rectangle().fill(isHead ? Color.yellow : face.accent).frame(width: isHead ? 5 : 3)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: isHead ? "crown.fill" : face.icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isHead ? Color.yellow : face.accent)
                        Text(face.kicker)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let status = face.status {
                            HStack(spacing: 4) {
                                if let dot = face.dot { Circle().fill(dot).frame(width: 6, height: 6) }
                                Text(status).lineLimit(1)
                            }
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.appHairline(0.1)))
                        }
                    }
                    Text(face.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let label = face.contextLabel {
                        ChainContextMeter(label: label, percent: face.contextLabel == "Context unknown" ? nil : face.context,
                                          tokens: face.contextTokens, color: face.contextColor,
                                          threshold: model.autoHandoffPercent)
                    }
                    HStack(spacing: 4) {
                        Text(face.footer).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if face.contextLabel == nil, let pct = face.context {
                            Text("\(pct)%").monospacedDigit().foregroundStyle(face.contextColor)
                                .help("Context window used")
                        }
                        // The Answer link sits here when the session is asking.
                        if face.question == nil, let when = face.when { Text(when).lineLimit(1) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovering ? Color.appPanelElevated : Color.appSurface))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(focused ? Color.accentColor : (isHead ? Color.yellow : Color.appDivider),
                              style: StrokeStyle(lineWidth: focused || isHead ? 2 : 1, dash: face.missing ? [4, 3] : [])))
            .shadow(color: .black.opacity(hovering ? 0.14 : 0.06), radius: hovering ? 6 : 2, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!face.opens)
        .opacity(dimmed ? 0.3 : (face.missing ? 0.7 : 1))
        .onHover { hovering = $0 && face.opens }
        .help(face.help)
        .clickCursor()
        .overlay(alignment: .bottomTrailing) {
            if let q = face.question {
                Button("Answer in Needs you ›") {
                    model.questionsWindow.show(.chain(q.chainSlug), select: q.id, model: model)
                }
                .buttonStyle(.borderless).font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                .padding(.trailing, 10).padding(.bottom, 6)
                .help(q.questionText)
                .clickCursor()
            }
        }
        .contextMenu {
            if face.opens { Button("Open", action: { Self.open(node, model: model) }) }
            if let q = face.question {
                Button("Answer in Needs you") { model.questionsWindow.show(.chain(q.chainSlug), select: q.id, model: model) }
            }
            if let url = face.url { Button("Open in Browser") { NSWorkspace.shared.open(url) } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(face.accessibility + ", \(relationships == 0 ? "no recorded relationships" : "\(relationships) recorded relationship\(relationships == 1 ? "" : "s")")")
        .accessibilityHint(face.opens ? "Opens this member" : "")
        .accessibilityAddTraits(.isButton)
    }
}

/// What one card says, from the member's row and the app's live state.
private struct ChainGraphCardFace {
    var icon = "questionmark"
    var kicker = ""
    var title = ""
    var status: String?
    var dot: Color?
    var accent: Color = .secondary
    var footer = ""
    var when: String?
    var context: Int?
    var contextColor: Color = .secondary
    /// "Context" on a live session, "Last context" on a sleeping one; nil hides the meter.
    var contextLabel: String?
    /// "164k / 200k" when both are measured.
    var contextTokens: String?
    var help = ""
    var url: URL?
    var missing = false
    var opens = true
    /// The session's open chain_ask question, answered in Needs you (juancode-hd99.3).
    var question: ChainHandoff?

    var accessibility: String {
        [kicker, title, status, footer].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @MainActor
    init(node: ChainGraphNodeID, row: ChainDetailRow?, model: AppModel, names: ChainGraphNames,
         isHead: Bool = false) {
        defer { if isHead { kicker = "Head · " + kicker } }
        switch node {
        case let .chain(slug):
            let child = model.chains[slug]
            let attention = child.map { model.chainAttention($0).total } ?? 0
            let members = child?.members.count ?? 0
            icon = "point.3.connected.trianglepath.dotted"
            kicker = "Nested chain"
            title = names.title(node)
            status = attention > 0 ? "\(attention) need\(attention == 1 ? "s" : "") you"
                : (child?.isActive == false ? "Closed" : "Active")
            dot = attention > 0 ? .orange : (child?.isActive == false ? .secondary : .green)
            accent = .purple
            footer = "\(members) member\(members == 1 ? "" : "s")"
                + (model.chains.children(of: slug).isEmpty ? "" : " · has nested chains")
            missing = child == nil
            help = "Open the nested chain \(title); attention counts its own nested chains too"
            opens = child != nil
        case .human:
            icon = "person.fill"
            kicker = "Human"
            title = "You"
            footer = "Named on a handoff"
            accent = .purple
            help = "A handoff names you as an owner"
            opens = false
        case let .outsideSession(id):
            let meta = model.sessions.first { $0.id == id }
            icon = "terminal"
            kicker = "Session · not in this chain"
            title = names.title(node)
            missing = meta == nil
            status = meta == nil ? "Gone" : sessionStatus(meta!, model: model)
            dot = meta.map { sessionDotColor(live: model.isLive($0.id), activity: model.activities[$0.id]) }
            footer = meta.map { (model.repoRoot(forSession: $0) as NSString).lastPathComponent } ?? id
            when = meta.map { relativeTime($0.updatedAt) }
            accent = .secondary
            help = meta == nil ? "A handoff names this session, which no longer exists"
                : "Open this session (leaves the chain)"
            opens = meta != nil
        case let .member(ref):
            let label = ChainTabLabel(row?.member ?? ChainMember(kind: ref.kind, ref: ref.ref), model: model)
            icon = label.icon
            title = row?.title ?? ref.ref
            status = row?.status
            missing = label.missing
            when = row.flatMap { $0.lastActivity }.map(relativeTime)
            url = URL(string: row?.member.url ?? model.tracked[ref.ref]?.url ?? "").flatMap { $0.scheme == nil ? nil : $0 }
            help = label.help
            switch ref.kind {
            case .session:
                let meta = model.sessions.first { $0.id == ref.ref }
                let oracle = model.isOracleSession(ref.ref)
                kicker = (oracle ? "Assistant" : "Session") + (meta.map { " · \($0.provider.rawValue)" } ?? "")
                dot = meta.map { sessionDotColor(live: model.isLive($0.id), activity: model.activities[$0.id]) }
                accent = oracle ? .purple : (dot ?? .secondary)
                footer = oracle ? "Assistant" : (row?.project ?? "")
                // A session sitting on an open handoff it is not moving (juancode-8oa5.14).
                let stalled = model.chainHandoffs.handoffs.contains {
                    $0.target.sessionId == ref.ref && $0.isStalled(owner: meta, activity: model.activity(ref.ref))
                }
                if stalled {
                    status = ChainHandoffStanding.stalled.title
                    dot = .orange
                }
                if let asked = model.chainHandoffs.handoffs.first(where: {
                    $0.isQuestion && $0.isOpen && $0.source.sessionId == ref.ref
                }) {
                    question = asked
                    status = "Blocked on you"
                    dot = .orange
                }
                if let meta, !oracle {
                    let live = model.isLive(meta.id)
                    // A sleeping session shows its last measurement; a live one with none says unknown.
                    contextLabel = live ? "Context" : (meta.dormant ? "Last context" : nil)
                    if live || meta.dormant, meta.usage?.contextPercent == nil { contextLabel = live ? "Context unknown" : nil }
                    if let t = meta.usage?.contextTokens, let w = meta.usage?.contextWindow, w > 0 {
                        contextTokens = "\(t / 1000)k / \(w / 1000)k"
                    }
                    if meta.dormant, !live { status = "Sleeping"; dot = .secondary }
                }
                if let usage = meta?.usage, let pct = usage.contextPercent {
                    context = pct
                    let handoff = UserDefaults.standard.object(forKey: contextHandoffTokensKey) as? Int
                        ?? ContextPressure.defaultHandoffTokens
                    switch usage.contextPressure(handoffTokens: handoff) {
                    case .ok: break
                    case .critical: contextColor = .red
                    default: contextColor = .orange
                    }
                }
            case .trackedPr:
                let pr = ChainPrRef(ref.ref)
                kicker = "Pull request" + (pr.number.map { " #\($0)" } ?? "")
                accent = label.tint
                footer = pr.project
                if let checks = model.tracked[ref.ref]?.snapshot.checks {
                    dot = checks.color
                }
            case .beads:
                kicker = "Beads · \(ref.ref)"
                accent = .teal
                footer = row?.project ?? "Not in a loaded tracker"
            case .linear:
                kicker = "Linear · \(ref.ref)"
                accent = .indigo
                footer = row?.project ?? ""
            case .note:
                kicker = "Note"
                accent = .orange
                footer = row?.project ?? ""
            }
            // The loop role a dispatch gave it (juancode-8oa5.7) leads the kicker.
            if let role = row?.member.role { kicker = role.capitalized + " · " + kicker }
        }
    }

    @MainActor
    private func sessionStatus(_ meta: SessionMeta, model: AppModel) -> String {
        guard model.isLive(meta.id) else { return meta.dormant ? "Sleeping" : "Exited" }
        switch model.activities[meta.id] {
        case .busy: return "Working"
        case .waitingInput: return "Needs input"
        case .idle, nil: return "Idle"
        }
    }
}

// MARK: - Groups, edges and labels

private struct ChainGraphGroupBox: View {
    let box: ChainGraphPlacement.Box
    let graph: ChainGraph

    var body: some View {
        let connected = box.group != nil
        let count = box.group.map { graph.groups[$0].nodes.count } ?? graph.unconnected.count
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appHairline(connected ? 0.035 : 0.02))
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.appHairline(connected ? 0.18 : 0.14),
                              style: StrokeStyle(lineWidth: 1, dash: connected ? [] : [5, 4]))
            HStack(spacing: 6) {
                Image(systemName: connected ? "point.3.connected.trianglepath.dotted" : "square.dashed")
                Text(connected ? "Connected by recorded relationships" : "No recorded relationship")
                    .fontWeight(.semibold)
                Text("\(count)").foregroundStyle(.tertiary)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.leading, 12).padding(.top, 9)
        }
        .frame(width: box.frame.width, height: box.frame.height)
        .offset(x: box.frame.minX, y: box.frame.minY)
        .help(connected ? "These members are joined by handoffs or tracking links"
            : "In this chain, but nothing records a handoff or link between these and anything else")
        .accessibilityHidden(true)
    }
}

/// Where an edge runs, shared by the stroke and its label so they cannot drift apart.
struct ChainGraphRoute {
    var start: CGPoint
    var c1: CGPoint
    var c2: CGPoint
    var end: CGPoint

    /// `lane` separates parallel edges between the same two nodes.
    init(from a: CGRect, to b: CGRect, lane: Int, vertical: Bool, sameRowY: CGFloat?) {
        let bend = CGFloat(lane) * 22
        if let sameRowY {
            start = CGPoint(x: a.midX, y: a.maxY)
            end = CGPoint(x: b.midX, y: b.maxY)
            // A cubic reaches three quarters of its control-point offset at the midpoint.
            let controlY = start.y + (sameRowY - start.y) * 4 / 3
            c1 = CGPoint(x: start.x, y: controlY)
            c2 = CGPoint(x: end.x, y: controlY)
        } else if vertical, a != b, b.minY >= a.maxY {
            // Down to a later rank: leave the bottom, arrive on the top.
            start = CGPoint(x: a.midX, y: a.maxY)
            end = CGPoint(x: b.midX, y: b.minY)
            let dy = max((end.y - start.y) / 2, 30)
            c1 = CGPoint(x: start.x + bend, y: start.y + dy)
            c2 = CGPoint(x: end.x + bend, y: end.y - dy)
        } else if vertical, a != b, a.minY >= b.maxY {
            // Back up to an earlier rank: leave the top, arrive on the bottom.
            start = CGPoint(x: a.midX, y: a.minY)
            end = CGPoint(x: b.midX, y: b.maxY)
            let dy = max((start.y - end.y) / 2, 30)
            c1 = CGPoint(x: start.x + 26 + bend, y: start.y - dy)
            c2 = CGPoint(x: end.x + 26 + bend, y: end.y + dy)
        } else if a == b {
            // A self-handoff: a loop over the card's top edge.
            start = CGPoint(x: a.midX - 36, y: a.minY)
            end = CGPoint(x: a.midX + 36, y: a.minY)
            c1 = CGPoint(x: a.midX - 54, y: a.minY - 46 - bend)
            c2 = CGPoint(x: a.midX + 54, y: a.minY - 46 - bend)
        } else if b.minX >= a.maxX {
            start = CGPoint(x: a.maxX, y: a.midY)
            end = CGPoint(x: b.minX, y: b.midY)
            let dx = max((end.x - start.x) / 2, 30)
            c1 = CGPoint(x: start.x + dx, y: start.y + bend)
            c2 = CGPoint(x: end.x - dx, y: end.y + bend)
        } else if a.minX >= b.maxX {
            // Back to an earlier column: leave left, arrive on the right.
            start = CGPoint(x: a.minX, y: a.midY)
            end = CGPoint(x: b.maxX, y: b.midY)
            let dx = max((start.x - end.x) / 2, 30)
            c1 = CGPoint(x: start.x - dx, y: start.y + 26 + bend)
            c2 = CGPoint(x: end.x + dx, y: end.y + 26 + bend)
        } else {
            // Same column: bow out to the right.
            start = CGPoint(x: a.maxX, y: a.midY)
            end = CGPoint(x: b.maxX, y: b.midY)
            let out = 46 + abs(bend)
            c1 = CGPoint(x: start.x + out, y: start.y)
            c2 = CGPoint(x: end.x + out, y: end.y)
        }
    }

    func point(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        let x = u * u * u * start.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x
        let y = u * u * u * start.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y
        return CGPoint(x: x, y: y)
    }

    var mid: CGPoint { point(0.5) }

    /// An edge and where it runs.
    struct Routed: Identifiable {
        let edge: ChainGraphEdge
        let route: ChainGraphRoute
        var id: String { edge.id }
    }

    /// Each edge's route, with parallel edges between one pair given separate lanes.
    static func all(_ graph: ChainGraph, _ placement: ChainGraphPlacement) -> [Routed] {
        var seen: [String: Int] = [:]
        return graph.edges.compactMap { e in
            guard let a = placement.nodes[e.from], let b = placement.nodes[e.to] else { return nil }
            let pair = [e.from.key, e.to.key].sorted().joined(separator: "|")
            let n = seen[pair, default: 0]
            seen[pair] = n + 1
            // 0, 1, -1, 2, -2… so the first edge runs straight.
            let lane = n == 0 ? 0 : (n % 2 == 1 ? (n + 1) / 2 : -(n / 2))
            return Routed(edge: e, route: ChainGraphRoute(from: a, to: b, lane: lane,
                                                          vertical: placement.vertical,
                                                          sameRowY: placement.sameRowEdgeY[e.id]))
        }
    }
}

extension ChainGraphEdge {
    var tint: Color {
        switch kind {
        case let .handoff(h): return h.isOpen ? .orange : .secondary
        case .handoffIssue: return .teal
        case .watchesPr, .tracksTicket: return .blue
        case .dispatchesChain: return .purple
        case .dispatched: return .purple
        case .succeeded: return .teal
        }
    }

    var dashed: Bool {
        switch kind {
        case .handoff, .dispatched: return false
        case .handoffIssue, .watchesPr, .tracksTicket, .dispatchesChain, .succeeded: return true
        }
    }

    var icon: String {
        switch kind {
        case let .handoff(h): return h.isOpen ? "arrow.right.circle.fill" : "checkmark.circle"
        case .handoffIssue: return "circle.hexagongrid"
        case .watchesPr: return "eye"
        case .tracksTicket: return "ticket"
        case .dispatchesChain: return "point.3.connected.trianglepath.dotted"
        case .dispatched: return "arrow.turn.down.right"
        case .succeeded: return "arrow.triangle.2.circlepath"
        }
    }
}

private struct ChainGraphEdges: View {
    let graph: ChainGraph
    let placement: ChainGraphPlacement
    let selected: String?

    var body: some View {
        let routes = ChainGraphRoute.all(graph, placement)
        Canvas { ctx, _ in
            for routed in routes {
                let edge = routed.edge, route = routed.route
                var path = Path()
                path.move(to: route.start)
                path.addCurve(to: route.end, control1: route.c1, control2: route.c2)
                let on = edge.id == selected
                let width: CGFloat = on ? 3 : (edge.isOpen ? 2 : 1.4)
                let color = on ? Color.accentColor : edge.tint.opacity(edge.isOpen ? 0.95 : 0.7)
                ctx.stroke(path, with: .color(color),
                           style: StrokeStyle(lineWidth: width, lineCap: .round,
                                              dash: edge.dashed ? [5, 4] : []))
                // Arrowhead along the curve's final tangent.
                let tip = route.end
                let back = route.point(0.94)
                let angle = atan2(tip.y - back.y, tip.x - back.x)
                let size: CGFloat = on ? 9 : 7
                var head = Path()
                head.move(to: tip)
                head.addLine(to: CGPoint(x: tip.x - size * cos(angle - .pi / 7), y: tip.y - size * sin(angle - .pi / 7)))
                head.addLine(to: CGPoint(x: tip.x - size * cos(angle + .pi / 7), y: tip.y - size * sin(angle + .pi / 7)))
                head.closeSubpath()
                ctx.fill(head, with: .color(color))
            }
        }
        .frame(width: placement.size.width, height: placement.size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// One clickable label per edge, at the curve's midpoint. Selecting one shows its
/// record in the inspector.
private struct ChainGraphEdgeLabels: View {
    let graph: ChainGraph
    let placement: ChainGraphPlacement
    let names: ChainGraphNames
    @Binding var selected: String?

    var body: some View {
        ForEach(ChainGraphRoute.all(graph, placement)) { routed in
            let edge = routed.edge, route = routed.route
            let on = edge.id == selected
            Button {
                selected = on ? nil : edge.id
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: edge.icon).font(.system(size: 9, weight: .semibold))
                    Text(edge.label).lineLimit(1).truncationMode(.tail)
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(on ? Color.white : Color.primary)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .frame(maxWidth: 150)
                .background(Capsule().fill(on ? Color.accentColor : Color.appPanelElevated))
                .overlay(Capsule().strokeBorder(on ? Color.clear : edge.tint.opacity(0.6)))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("\(edge.kind.title): \(names.title(edge.from)) → \(names.title(edge.to))\n\(edge.label)")
            .clickCursor()
            .accessibilityLabel("\(edge.kind.title) from \(names.title(edge.from)) to \(names.title(edge.to)): \(edge.label)")
            .accessibilityHint("Shows this relationship's details")
            .popover(isPresented: Binding(get: { on }, set: { if !$0, selected == edge.id { selected = nil } }),
                     arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    ChainRelationshipDetail(edge: edge, graph: graph, names: names, selected: $selected)
                }
                .padding(14)
                .frame(width: 320, alignment: .leading)
            }
            // Last: `.position` fills the whole canvas, so anything after it (clickCursor's
            // contentShape) would make each label swallow clicks meant for the cards.
            .position(route.mid)
        }
        .frame(width: placement.size.width, height: placement.size.height, alignment: .topLeading)
    }
}

/// A dot grid that moves and scales with the canvas, so the plane reads as endless.
private struct ChainGraphGrid: View {
    let pan: CGSize
    let zoom: Double

    var body: some View {
        Canvas { ctx, size in
            let step = 18 * zoom
            let dot = max(0.8, 1.2 * zoom)
            var dots = Path()
            var y = pan.height.truncatingRemainder(dividingBy: step) - step
            while y < size.height {
                var x = pan.width.truncatingRemainder(dividingBy: step) - step
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: dot, height: dot))
                    x += step
                }
                y += step
            }
            ctx.fill(dots, with: .color(Color.appHairline(0.12)))
        }
        .background(Color.appSurface)
        .accessibilityHidden(true)
    }
}

/// The whole graph in miniature with the visible area outlined; click or drag to move there.
private struct ChainGraphMinimap: View {
    let placement: ChainGraphPlacement
    let viewport: CGSize
    let pan: CGSize
    let zoom: Double
    let jump: (CGPoint) -> Void

    var body: some View {
        let content = placement.size
        let k = min(160 / max(content.width, 1), 110 / max(content.height, 1))
        let scaled = { (r: CGRect) in CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k) }
        Canvas { ctx, size in
            for box in placement.boxes {
                ctx.stroke(Path(roundedRect: scaled(box.frame), cornerRadius: 2),
                           with: .color(Color.secondary.opacity(0.35)), lineWidth: 0.5)
            }
            for frame in placement.nodes.values {
                ctx.fill(Path(roundedRect: scaled(frame), cornerRadius: 1.5),
                         with: .color(Color.secondary.opacity(0.55)))
            }
            let visible = CGRect(x: -pan.width / zoom, y: -pan.height / zoom,
                                 width: viewport.width / zoom, height: viewport.height / zoom)
            let outline = scaled(visible).intersection(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1))
            if !outline.isNull {
                ctx.fill(Path(outline), with: .color(Color.accentColor.opacity(0.08)))
                ctx.stroke(Path(outline), with: .color(Color.accentColor), lineWidth: 1)
            }
        }
        .frame(width: content.width * k, height: content.height * k)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            jump(CGPoint(x: value.location.x / k, y: value.location.y / k))
        })
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.appDivider))
        .clickCursor()
        .help("Mini map: click or drag to move around")
        .accessibilityLabel("Mini map")
    }
}

private struct ChainGraphLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            item(.orange, dashed: false, "Open handoff")
            item(.secondary, dashed: false, "Closed")
            item(.purple, dashed: false, "Dispatched")
            item(.teal, dashed: true, "Context handover")
            item(.blue, dashed: true, "Tracking")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func item(_ color: Color, dashed: Bool, _ text: String) -> some View {
        HStack(spacing: 4) {
            Path { p in p.move(to: CGPoint(x: 0, y: 4)); p.addLine(to: CGPoint(x: 16, y: 4)) }
                .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [3, 2] : []))
                .frame(width: 16, height: 8)
            Text(text).lineLimit(1)
        }
    }
}

// MARK: - Relationship detail

/// The full record of one relationship, shown in a popover on its edge label.
private struct ChainRelationshipDetail: View {
    @Environment(AppModel.self) private var model
    let edge: ChainGraphEdge
    let graph: ChainGraph
    let names: ChainGraphNames
    @Binding var selected: String?

    var body: some View {
        Label(edge.kind.title, systemImage: edge.icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(edge.tint)
        Text(edge.handoff?.summary.isEmpty == false ? edge.handoff!.summary : edge.label)
            .font(.callout.weight(.semibold))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        field("From") { nodeLink(edge.from) }
        field("To") { nodeLink(edge.to) }
        if let h = edge.handoff {
            field("State") { Text(h.state.title + (h.closureReason.map { " — \($0.replacingOccurrences(of: "_", with: " "))" } ?? "")) }
            field("Delivery") { Text(h.delivery.title) }
            if let issue = h.beadsIssue {
                field("Issue") {
                    let ref = ChainMemberRef(kind: .beads, ref: issue)
                    if model.chains[h.chainSlug]?.contains(ref) == true {
                        Button(issue) { model.selectChainMember(ref) }.buttonStyle(.link).clickCursor()
                    } else {
                        Text(issue).textSelection(.enabled)
                    }
                }
            }
            if let evidence = h.evidenceRef, !evidence.isEmpty {
                field("Evidence") {
                    if let url = URL(string: evidence), url.scheme?.hasPrefix("http") == true {
                        Link(evidence, destination: url).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text(evidence).textSelection(.enabled)
                    }
                }
            }
            if h.createdAt > 0 { field("Created") { Text(relativeTime(h.createdAt)) } }
            if h.updatedAt > 0 && h.updatedAt != h.createdAt { field("Updated") { Text(relativeTime(h.updatedAt)) } }
            if let p = h.predecessorId { field("After") { handoffLink(p) } }
            if let s = h.successorId { field("Handed to") { handoffLink(s) } }
            field("Record") { Text(h.id).font(.caption.monospaced()).textSelection(.enabled) }
        } else {
            Text(edge.kind == .watchesPr
                 ? "The tracked PR's watch names this session as the one working it."
                 : edge.kind == .dispatchesChain
                 ? "This session dispatched the nested chain's orchestrator."
                 : edge.kind == .dispatched
                 ? "The first session dispatched the second (its recorded parent)."
                 : edge.kind == .succeeded(nil)
                 ? "The second session took over from the first in a context handover. No handoff record was found for it, so its acknowledgement is unknown."
                 : "The tracked ticket names this session as the one working it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content().font(.callout)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func nodeLink(_ node: ChainGraphNodeID) -> some View {
        let title = names.title(node)
        switch node {
        case .human:
            Text(title)
        case let .outsideSession(id):
            if model.sessions.contains(where: { $0.id == id }) {
                Button(title + " (outside chain)") { ChainGraphNodeCard.open(node, model: model) }
                    .buttonStyle(.link).clickCursor()
            } else {
                Text("\(title) — gone").foregroundStyle(.secondary)
            }
        case .member, .chain:
            Button(title) { ChainGraphNodeCard.open(node, model: model) }
                .buttonStyle(.link).clickCursor().lineLimit(2)
        }
    }

    @ViewBuilder private func handoffLink(_ id: String) -> some View {
        let edgeId = "handoff:\(id)"
        if let other = graph.edges.first(where: { $0.id == edgeId }) {
            Button(other.label) { selected = edgeId }.buttonStyle(.link).clickCursor().lineLimit(1)
        } else {
            Text(id).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }
}

/// Scroll pans and ⌘/⌃-scroll zooms the graph while the pointer is over it. An AppKit
/// event monitor, because SwiftUI has no modifier-aware scroll.
@MainActor
final class ChainGraphPanZoom {
    /// The pointer in the canvas's coordinates, nil when it is elsewhere. Not observed, so
    /// pointer moves do not redraw the graph.
    var pointer: CGPoint?
    private var monitor: Any?

    func install(pan: @escaping @MainActor (CGFloat, CGFloat) -> Void,
                 zoomBy: @escaping @MainActor (Double, CGPoint?) -> Void) {
        remove()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            // Monitors run on the main thread; the event never leaves it.
            nonisolated(unsafe) let ev = event
            return MainActor.assumeIsolated { self.handle(ev, pan: pan, zoomBy: zoomBy) } ? nil : event
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pointer = nil
    }

    private func handle(_ event: NSEvent, pan: (CGFloat, CGFloat) -> Void,
                        zoomBy: (Double, CGPoint?) -> Void) -> Bool {
        guard let pointer else { return false }
        let line: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            let dy = Double(event.scrollingDeltaY * line)
            if dy != 0 { zoomBy(exp(dy / 300), pointer) }
        } else {
            pan(event.scrollingDeltaX * line, event.scrollingDeltaY * line)
        }
        return true
    }
}

/// "Context 76%" with a bar, and a white tick at the sidecar's auto-handoff line when it
/// is on (juancode-hd99.9). High usage alone never says a handover happened.
private struct ChainContextMeter: View {
    let label: String
    let percent: Int?
    let tokens: String?
    let color: Color
    let threshold: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(percent.map { "\(label) \($0)%" } ?? label)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(percent == nil ? Color.secondary : color == .secondary ? Color.primary : color)
                .lineLimit(1)
            if let percent {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.appHairline(0.15))
                        Capsule().fill(color == .secondary ? Color.accentColor : color)
                            .frame(width: geo.size.width * CGFloat(min(percent, 100)) / 100)
                        if let threshold {
                            Rectangle().fill(Color.primary).frame(width: 2, height: 8)
                                .offset(x: geo.size.width * CGFloat(threshold) / 100 - 1)
                        }
                    }
                }
                .frame(height: 4)
            }
            if let tokens { Text(tokens).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
        }
        .help(threshold.map { "Context window used. The sidecar hands a session over at \($0)%." }
            ?? "Context window used")
    }
}
