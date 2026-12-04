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

/// The overview's graph mode. `query` dims the members a search does not match.
struct ChainGraphView: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let query: String

    @AppStorage("chainGraph.zoom") private var zoom: Double = 1
    @AppStorage("chainGraph.vertical") private var vertical = false
    @State private var selectedEdge: String?
    @State private var focusedNode: ChainGraphNodeID?
    @FocusState private var canvasFocused: Bool
    @State private var panZoom = ChainGraphPanZoom()

    static let metrics = ChainGraphMetrics()
    private static let zoomRange: ClosedRange<Double> = 0.5...1.5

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
            let canvasWidth = geo.size.width
            let placement = ChainGraphPlacement.place(graph, metrics: Self.metrics,
                                                      width: max(canvasWidth / zoom - 24, Self.metrics.card.width),
                                                      vertical: vertical)
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    toolbar(graph, legend: canvasWidth >= 760,
                            fit: (canvasWidth - 24) / max(placement.size.width, 1),
                            head: head.flatMap { placement.nodes[$0] == nil ? nil : $0 }, proxy: proxy)
                    Divider()
                    canvas(graph, placement: placement, rows: rows, names: names, head: head)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.appPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.appDivider))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onChange(of: chain.slug) { _, _ in
            selectedEdge = nil
            focusedNode = nil
        }
    }

    // MARK: - Chrome

    private func toolbar(_ graph: ChainGraph, legend: Bool, fit: Double,
                         head: ChainGraphNodeID?, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            if let head {
                Button {
                    focusedNode = head
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(head, anchor: .center) }
                } label: {
                    Label("Head", systemImage: "crown.fill").font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Scroll to the chain's current orchestrator")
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
                Button { setZoom(zoom - 0.1) } label: { Image(systemName: "minus.magnifyingglass") }
                    .help("Zoom out (−)")
                    .accessibilityLabel("Zoom out")
                    .disabled(zoom <= Self.zoomRange.lowerBound)
                Button { setZoom(1) } label: {
                    Text("\(Int((zoom * 100).rounded()))%").font(.caption.monospacedDigit()).frame(minWidth: 34)
                }
                .help("Reset zoom (0)")
                .accessibilityLabel("Reset zoom, now \(Int((zoom * 100).rounded())) percent")
                Button { setZoom(zoom + 0.1) } label: { Image(systemName: "plus.magnifyingglass") }
                    .help("Zoom in (+)")
                    .accessibilityLabel("Zoom in")
                    .disabled(zoom >= Self.zoomRange.upperBound)
                Button { setZoom(min(fit, 1)) } label: {
                    Image(systemName: "arrow.left.and.right.square")
                }
                .help("Fit the graph to the window's width")
                .accessibilityLabel("Fit to width")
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

    private func setZoom(_ value: Double) {
        let clamped = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        withAnimation(.easeOut(duration: 0.12)) { zoom = (clamped * 10).rounded() / 10 }
    }

    // MARK: - Canvas

    private func canvas(_ graph: ChainGraph, placement: ChainGraphPlacement,
                        rows: [ChainMemberRef: ChainDetailRow], names: ChainGraphNames,
                        head: ChainGraphNodeID?) -> some View {
        let order = graph.groups.flatMap(\.nodes) + graph.unconnected
        let scale = CGFloat(zoom)
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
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
                                .id(node)
                        }
                    }
                    ChainGraphEdgeLabels(graph: graph, placement: placement, names: names,
                                         selected: $selectedEdge)
                }
                .frame(width: placement.size.width, height: placement.size.height, alignment: .topLeading)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: placement.size.width * scale, height: placement.size.height * scale,
                       alignment: .topLeading)
                .padding(12)
            }
            // A canvas smaller than the viewport sits at the top-left, not centred.
            .defaultScrollAnchor(.topLeading)
            .background(ChainGraphGrid())
            .onHover { panZoom.hovering = $0 }
            .onAppear { panZoom.install(zoomBy: { setZoom(zoom + $0) }) }
            .onDisappear { panZoom.remove() }
            .focusable()
            .focused($canvasFocused)
            .focusEffectDisabled()
            .onKeyPress(.rightArrow) { move(1, in: order, proxy: proxy) }
            .onKeyPress(.downArrow) { move(1, in: order, proxy: proxy) }
            .onKeyPress(.leftArrow) { move(-1, in: order, proxy: proxy) }
            .onKeyPress(.upArrow) { move(-1, in: order, proxy: proxy) }
            .onKeyPress(.return) { open(focusedNode) }
            .onKeyPress(characters: CharacterSet(charactersIn: "+=-0")) { press in
                switch press.characters {
                case "+", "=": setZoom(zoom + 0.1)
                case "-": setZoom(zoom - 0.1)
                default: setZoom(1)
                }
                return .handled
            }
            .gesture(MagnifyGesture().onEnded { value in setZoom(zoom * value.magnification) })
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Chain graph for \(chain.name)")
            .accessibilityHint("Arrow keys move between cards, Return opens the focused card. Command-scroll zooms, space-drag pans")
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

    private func move(_ by: Int, in order: [ChainGraphNodeID], proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !order.isEmpty else { return .ignored }
        let i = focusedNode.flatMap { order.firstIndex(of: $0) }
        let next = i.map { ($0 + by + order.count) % order.count } ?? (by >= 0 ? 0 : order.count - 1)
        focusedNode = order[next]
        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(order[next], anchor: .center) }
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
            model.selection = id
        case let .chain(slug): model.openChain(slug: slug)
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
                    HStack(spacing: 4) {
                        Text(face.footer).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let pct = face.context {
                            Text("\(pct)%").monospacedDigit().foregroundStyle(face.contextColor)
                                .help("Context window used")
                        }
                        if let when = face.when { Text(when).lineLimit(1) }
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
        .contextMenu {
            if face.opens { Button("Open", action: { Self.open(node, model: model) }) }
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
    var help = ""
    var url: URL?
    var missing = false
    var opens = true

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
                    $0.isOpen && $0.target.sessionId == ref.ref
                        && $0.standing(owner: meta, activity: model.activity(ref.ref)) == .stalled
                }
                if stalled {
                    status = ChainHandoffStanding.stalled.title
                    dot = .orange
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
        }
    }

    var dashed: Bool {
        switch kind {
        case .handoff, .dispatched: return false
        case .handoffIssue, .watchesPr, .tracksTicket, .dispatchesChain: return true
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

private struct ChainGraphGrid: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 18
            var dots = Path()
            var y: CGFloat = 0
            while y < size.height {
                var x: CGFloat = 0
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.2, height: 1.2))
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

private struct ChainGraphLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            item(.orange, dashed: false, "Open handoff")
            item(.secondary, dashed: false, "Closed")
            item(.purple, dashed: false, "Dispatched")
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

/// ⌘/⌃-scroll zooms and space-drag pans the graph while the pointer is over it. AppKit
/// event monitors, because SwiftUI has no modifier-aware scroll or held-key drag.
@MainActor
final class ChainGraphPanZoom {
    var hovering = false
    private var monitors: [Any] = []
    private var spaceDown = false
    private var lastDrag: NSPoint?

    func install(zoomBy: @escaping @MainActor (Double) -> Void) {
        remove()
        let mask: NSEvent.EventTypeMask = [.scrollWheel, .keyDown, .keyUp, .leftMouseDown,
                                           .leftMouseDragged, .leftMouseUp]
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            // Monitors run on the main thread; the event never leaves it.
            nonisolated(unsafe) let ev = event
            return MainActor.assumeIsolated { self.handle(ev, zoomBy: zoomBy) } ? nil : event
        } as Any)
    }

    func remove() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if spaceDown { releaseSpace() }
    }

    private func releaseSpace() {
        spaceDown = false
        lastDrag = nil
        NSCursor.pop()
    }

    private func handle(_ event: NSEvent, zoomBy: (Double) -> Void) -> Bool {
        // A latched space can miss its keyUp (app switch, focus change); left latched, it
        // swallowed every click in the window. Trust the key's real state instead.
        if spaceDown, event.type != .keyUp, !CGEventSource.keyState(.combinedSessionState, key: 49) {
            releaseSpace()
        }
        switch event.type {
        case .scrollWheel:
            guard hovering, !event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 200 : event.scrollingDeltaY / 20
            if dy != 0 { zoomBy(Double(dy)) }
            return true
        case .keyDown where event.keyCode == 49:
            // Space types normally in a text field.
            guard hovering || spaceDown, !(event.window?.firstResponder is NSText) else { return false }
            if !spaceDown { spaceDown = true; NSCursor.openHand.push() }
            return true
        case .keyUp where event.keyCode == 49:
            guard spaceDown else { return false }
            releaseSpace()
            return true
        case .leftMouseDown where spaceDown && hovering:
            lastDrag = NSEvent.mouseLocation
            return true
        case .leftMouseDragged where spaceDown:
            let now = NSEvent.mouseLocation
            if let last = lastDrag, let scroll = scrollView(under: event) {
                let clip = scroll.contentView
                var origin = clip.bounds.origin
                origin.x -= now.x - last.x
                // Screen y grows up; a flipped clip view's grows down.
                origin.y += (clip.isFlipped ? 1 : -1) * (now.y - last.y)
                let doc = scroll.documentView?.frame.size ?? .zero
                origin.x = min(max(origin.x, 0), max(doc.width - clip.bounds.width, 0))
                origin.y = min(max(origin.y, 0), max(doc.height - clip.bounds.height, 0))
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
            lastDrag = now
            return true
        case .leftMouseUp where spaceDown:
            lastDrag = nil
            return true
        default:
            return false
        }
    }

    private func scrollView(under event: NSEvent) -> NSScrollView? {
        guard let content = event.window?.contentView else { return nil }
        let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
        var view = hit
        while let v = view {
            if let s = v as? NSScrollView { return s }
            view = v.superview
        }
        return nil
    }
}
