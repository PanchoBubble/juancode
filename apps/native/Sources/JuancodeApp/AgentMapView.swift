import SwiftUI
import JuancodeCore

// Agents at work (juancode-l4im.4): every agent session as a pebble on one charcoal
// canvas, placed by the φ rule (`PebbleLayout`) from the map model (`AgentMap`).
// Design: designs/pebbles-v2-fable.fig, frames 'Overview', 'States and motion' and
// 'Solo session'; constants in docs/design/agents-at-work/README.md.
//
// Everything on the map is drawn in one Canvas from world coordinates through
// `AgentMapCamera`, so a few hundred sessions cost a few hundred path fills, not views.
// `AgentMapScene` keeps each pebble's world centre and diameter: hit-testing is a
// lookup through `camera.toWorld`.

/// The sidebar entry: opens the map over the detail area.
struct AgentMapSidebarRow: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        // Pebbles, not rows: an earlier session of a lineage docks on its successor's pebble.
        let rows = model.sessions.filter { $0.kind == .agent && !$0.archived }
        let ids = Set(rows.map(\.id))
        let count = rows.count - Set(rows.compactMap(\.successorOf)).intersection(ids).count
        Button { model.openAgentMap() } label: {
            HStack(spacing: SidebarStyle.rowSpacing) {
                Image(systemName: "circle.hexagongrid").font(.system(size: 11))
                    .foregroundStyle(SidebarStyle.textDim)
                    .frame(width: SidebarStyle.iconSize)
                Text("Agents at work").font(.system(size: 12, weight: model.showingAgentMap ? .semibold : .regular))
                    .foregroundStyle(SidebarStyle.textStrong)
                Spacer(minLength: 8)
                if count > 0 {
                    Text("\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(SidebarStyle.textFaint)
                }
            }
            .padding(.horizontal, SidebarStyle.rowPadX + 2)
            .frame(height: SidebarStyle.rowHeight)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(model.showingAgentMap ? SidebarStyle.selection : hovering ? SidebarStyle.headerOpen : .clear))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .onHover { hovering = $0 }
        .help("Agents at work: every session on one map")
    }
}

// MARK: - Look

/// The map's fixed charcoal look; colour means state and nothing else.
enum AgentMapStyle {
    static let canvas = Color(red: 0.106, green: 0.106, blue: 0.110)
    static let chainGround = Color.white.opacity(0.045)
    static let groupGround = Color.white.opacity(0.035)
    static let groundEdge = Color.white.opacity(0.06)
    static let hollow = Color(red: 0.067, green: 0.067, blue: 0.071)
    static let label = Color.white.opacity(0.92)
    static let labelDim = Color.white.opacity(0.5)
    static let ink = Color(red: 0.11, green: 0.10, blue: 0.09)
    static let badge = Color(red: 0.23, green: 0.23, blue: 0.24)

    static func color(_ s: MapState) -> Color {
        switch s {
        case .working: Color(red: 0.91, green: 0.76, blue: 0.33)
        case .starting: Color(red: 0.32, green: 0.78, blue: 0.71)
        case .needsYou: Color(red: 0.94, green: 0.59, blue: 0.37)
        case .stalled: Color(red: 0.65, green: 0.55, blue: 0.91)
        case .failed: Color(red: 0.90, green: 0.44, blue: 0.48)
        case .done: Color(red: 0.48, green: 0.79, blue: 0.49)
        case .idle: Color(red: 0.62, green: 0.61, blue: 0.59)
        case .exited: Color(red: 0.60, green: 0.60, blue: 0.60)
        }
    }

    static func name(_ s: MapState) -> String {
        switch s {
        case .working: "Working"
        case .starting: "Starting"
        case .needsYou: "Needs you"
        case .stalled: "Stalled"
        case .failed: "Failed"
        case .done: "Done"
        case .idle: "Idle"
        case .exited: "Exited"
        }
    }
}

/// One pebble's drawing, shared by the map and the tally.
enum PebbleArt {
    /// Draws `status` as a pebble of `diameter` at `c`. `pulse` is 0…1 through the state's
    /// motion cycle, nil for none (Reduce Motion, or no motion for this state).
    static func draw(_ ctx: inout GraphicsContext, status: MapStatus, at c: CGPoint, diameter d: Double,
                     pulse: Double?) {
        let color = AgentMapStyle.color(status.state)
        func circle(_ r: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        let hollowForm = status.processGone && (status.state == .needsYou || status.state == .failed)
        let outline = status.state == .exited
        // Halo: the working pebble breathes; needs you swells and fades its beacon.
        switch status.state {
        case .working:
            let breathe = pulse.map { 0.5 - 0.5 * cos($0 * 2 * .pi) } ?? 0.5
            ctx.fill(circle(d / 2 * (1.22 + 0.12 * breathe)), with: .color(color.opacity(0.14 + 0.06 * breathe)))
        case .needsYou:
            ctx.fill(circle(d / 2 * 1.3), with: .color(color.opacity(0.18)))
            if let p = pulse {
                ctx.stroke(circle(d / 2 * (1.1 + 0.8 * p)), with: .color(color.opacity(0.45 * (1 - p))), lineWidth: 1.5)
            }
        default: break
        }
        if hollowForm || outline {
            ctx.fill(circle(d / 2), with: .color(AgentMapStyle.canvas))
            ctx.stroke(circle(d / 2 - 0.75), with: .color(color), lineWidth: outline ? 1.2 : 1.6)
        } else {
            ctx.fill(circle(d / 2), with: .color(color))
        }
        glyph(&ctx, status, at: c, size: d * 0.42, color: hollowForm || outline ? color : AgentMapStyle.ink)
    }

    static func glyph(_ ctx: inout GraphicsContext, _ status: MapStatus, at c: CGPoint, size g: Double, color: Color) {
        func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: c.x + x * g, y: c.y + y * g) }
        func poly(_ pts: [(Double, Double)]) -> Path {
            var p = Path()
            p.addLines(pts.map { pt($0.0, $0.1) })
            p.closeSubpath()
            return p
        }
        let line = max(1, g * 0.16)
        let stroke = StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round)
        switch status.state {
        case .working:
            ctx.fill(poly([(0.12, -0.55), (-0.34, 0.08), (-0.02, 0.08), (-0.12, 0.55), (0.34, -0.1), (0.02, -0.1)]),
                     with: .color(color))
        case .starting:
            ctx.fill(poly([(-0.26, -0.42), (0.42, 0), (-0.26, 0.42)]), with: .color(color))
        case .needsYou where status.terminal:
            var p = Path()
            p.addLines([pt(-0.4, -0.28), pt(-0.1, 0), pt(-0.4, 0.28)])
            p.move(to: pt(0.02, 0.32)); p.addLine(to: pt(0.4, 0.32))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .needsYou:
            var p = Path()
            p.move(to: pt(-0.26, -0.2))
            p.addCurve(to: pt(0.28, -0.22), control1: pt(-0.24, -0.58), control2: pt(0.28, -0.6))
            p.addCurve(to: pt(0, 0.16), control1: pt(0.28, 0.02), control2: pt(0, -0.02))
            ctx.stroke(p, with: .color(color), style: stroke)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - line * 0.65, y: pt(0, 0.42).y - line * 0.65,
                                            width: line * 1.3, height: line * 1.3)), with: .color(color))
        case .stalled:
            for x in [-0.26, 0.1] {
                ctx.fill(Path(roundedRect: CGRect(x: c.x + x * g, y: c.y - 0.4 * g, width: 0.16 * g, height: 0.8 * g),
                              cornerRadius: 0.04 * g), with: .color(color))
            }
        case .failed:
            var p = Path()
            p.move(to: pt(-0.32, -0.32)); p.addLine(to: pt(0.32, 0.32))
            p.move(to: pt(0.32, -0.32)); p.addLine(to: pt(-0.32, 0.32))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .done:
            var p = Path()
            p.addLines([pt(-0.4, 0.02), pt(-0.12, 0.3), pt(0.42, -0.3)])
            ctx.stroke(p, with: .color(color), style: stroke)
        case .idle:
            var p = Path()
            p.move(to: pt(-0.36, 0)); p.addLine(to: pt(0.36, 0))
            ctx.stroke(p, with: .color(color), style: stroke)
        case .exited:
            // A box with an arrow leaving it.
            let thin = StrokeStyle(lineWidth: max(0.8, g * 0.11), lineCap: .round, lineJoin: .round)
            var p = Path()
            p.addLines([pt(0.05, -0.42), pt(-0.42, -0.42), pt(-0.42, 0.42), pt(0.05, 0.42)])
            p.move(to: pt(-0.12, 0)); p.addLine(to: pt(0.46, 0))
            p.move(to: pt(0.26, -0.2)); p.addLine(to: pt(0.46, 0)); p.addLine(to: pt(0.26, 0.2))
            ctx.stroke(p, with: .color(color), style: thin)
        }
    }

    /// The neutral fork badge a dispatcher carries on its rim; colour stays the state's.
    static func forkBadge(_ ctx: inout GraphicsContext, on c: CGPoint, diameter d: Double) {
        let r = max(4, d * 0.17)
        let b = CGPoint(x: c.x, y: c.y - d / 2 - r * 0.25)
        ctx.fill(Path(ellipseIn: CGRect(x: b.x - r - 1, y: b.y - r - 1, width: 2 * r + 2, height: 2 * r + 2)),
                 with: .color(AgentMapStyle.canvas))
        ctx.fill(Path(ellipseIn: CGRect(x: b.x - r, y: b.y - r, width: 2 * r, height: 2 * r)), with: .color(AgentMapStyle.badge))
        var y = Path()
        y.move(to: CGPoint(x: b.x - r * 0.45, y: b.y - r * 0.45)); y.addLine(to: CGPoint(x: b.x, y: b.y))
        y.addLine(to: CGPoint(x: b.x + r * 0.45, y: b.y - r * 0.45))
        y.move(to: CGPoint(x: b.x, y: b.y)); y.addLine(to: CGPoint(x: b.x, y: b.y + r * 0.5))
        ctx.stroke(y, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: max(0.8, r * 0.22), lineCap: .round))
    }
}

// MARK: - Scene (model → layout → world geometry)

/// The map in world coordinates, rebuilt only when the tree's shape changes.
struct AgentMapScene {
    struct Pebble {
        var session: MapSession
        var center: CGPoint
        var diameter: Double
    }
    struct Label {
        var text: String
        var detail: String?
        var at: CGPoint
        var anchor: UnitPoint
        var bold: Bool
    }

    var pebbles: [Pebble] = []
    /// Dispatcher hollows with seats, in world coordinates.
    var hollows: [PebbleCircle] = []
    /// Grounds as hull paths, outermost first; `isChain` for a root chain's.
    var grounds: [(path: Path, isChain: Bool)] = []
    /// Chain names, hollow names and "Unchained · n".
    var labels: [Label] = []
    var bounds: CGRect = .zero

    /// The layout's input: the model's tree, keyed by seat so a successor takes its
    /// predecessor's place. A chain is centred on its lead when the lead dispatched
    /// anything; otherwise on the chain itself, so a chain of loose members still gets its
    /// hollow and ground and only a truly unchained session is a bare pebble.
    static func tree(_ map: AgentMap) -> (nodes: [PebbleNode], sessions: [String: MapSession], chains: [String: MapChain]) {
        var sessions: [String: MapSession] = [:]
        var chains: [String: MapChain] = [:]
        func node(_ s: MapSession) -> PebbleNode {
            sessions[s.seatKey] = s
            return PebbleNode(id: s.seatKey, children: s.children.map(node) + s.subchains.map(chainNode))
        }
        func chainNode(_ c: MapChain) -> PebbleNode {
            if let lead = c.roots.first, lead.isDispatcher {
                let n = node(lead)
                chains[n.id] = c
                return PebbleNode(id: n.id, children: n.children + c.roots.dropFirst().map(node) + c.subchains.map(chainNode))
            }
            let id = "chain:" + c.slug
            chains[id] = c
            return PebbleNode(id: id, children: c.roots.map(node) + c.subchains.map(chainNode))
        }
        let nodes = map.chains.map(chainNode) + map.unchained.map(node)
        return (nodes, sessions, chains)
    }

    init() {}

    init(map: AgentMap, layout: PebbleLayoutResult, sessions: [String: MapSession], chains: [String: MapChain]) {
        var labels: [Label] = []
        var box = CGRect.null
        func grow(_ c: CGPoint, _ r: Double) { box = box.union(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }

        var unchained = CGRect.null
        var unchainedCount = 0
        for p in layout.pebbles {
            guard let s = sessions[p.id] else { continue }  // a chain's own centre is no session
            pebbles.append(Pebble(session: s, center: p.center, diameter: p.diameter))
            grow(p.center, p.diameter)
            if p.parent == PebbleLayout.origin, !p.isGroup, chains[p.id] == nil {
                unchained = unchained.union(CGRect(x: p.center.x - 21, y: p.center.y - 21, width: 42, height: 42))
                unchainedCount += 1
            }
        }
        for h in layout.hollows where h.visible && h.size > 0 {
            hollows.append(h.circle)
            grow(h.circle.center, h.circle.radius)
            // A hollow is named by its dispatcher, outside its rim at the upper left.
            if let s = sessions[h.id], chains[h.id] == nil {
                let a = 1.25 * Double.pi
                labels.append(Label(text: s.title,
                                    at: CGPoint(x: h.circle.center.x + cos(a) * (h.circle.radius + 6),
                                                y: h.circle.center.y + sin(a) * (h.circle.radius + 6)),
                                    anchor: .bottomTrailing, bold: false))
            }
        }
        // A ground follows its dispatch tree: the hull of each group's hollow with its
        // dispatcher's, joined. One hull over the whole chain would reach across its neighbours.
        let hollowById = Dictionary(layout.hollows.map { ($0.id, $0.circle) }, uniquingKeysWith: { a, _ in a })
        var groupsUnder: [String: [String]] = [:]
        for p in layout.pebbles where p.isGroup { groupsUnder[p.parent, default: []].append(p.id) }
        func stems(_ id: String) -> [(String, String)] {
            (groupsUnder[id] ?? []).flatMap { [(id, $0)] + stems($0) }
        }
        for g in layout.grounds {
            var hull = Self.hull(hollowById[g.id].map { [$0] } ?? g.hollows, pad: g.pad)
            for (a, b) in stems(g.id) {
                guard let ca = hollowById[a], let cb = hollowById[b] else { continue }
                hull = hull.union(Self.hull([ca, cb], pad: g.pad))
            }
            grounds.append((hull, g.isChain))
            let r = hull.boundingRect
            box = box.union(r)
            if let c = chains[g.id] {
                let n = Self.count(c)
                // Over the chain's own centre: its ground can reach far along its stems.
                let top = hollowById[g.id].map { CGPoint(x: $0.center.x, y: $0.center.y - $0.radius - g.pad - 6) }
                    ?? CGPoint(x: r.midX, y: r.minY - 6)
                labels.append(Label(text: c.name, detail: "\(n) session\(n == 1 ? "" : "s")",
                                    at: top, anchor: .bottom, bold: true))
            }
        }
        if unchainedCount > 0 {
            labels.append(Label(text: "Unchained · \(unchainedCount)",
                                at: CGPoint(x: unchained.midX, y: unchained.minY - 14), anchor: .bottom, bold: false))
        }
        self.labels = labels
        bounds = box.isNull ? .zero : box.insetBy(dx: -24, dy: -40)
    }

    static func count(_ s: MapSession) -> Int { 1 + s.children.reduce(0) { $0 + count($1) } + s.subchains.reduce(0) { $0 + count($1) } }
    static func count(_ c: MapChain) -> Int { c.roots.reduce(0) { $0 + count($1) } + c.subchains.reduce(0) { $0 + count($1) } }

    /// The convex hull of `circles` grown by `pad`, as a polygon fine enough to read as round.
    static func hull(_ circles: [PebbleCircle], pad: Double) -> Path {
        var pts: [CGPoint] = []
        for c in circles {
            let r = c.radius + pad
            for i in 0..<72 {
                let a = Double(i) / 72 * 2 * .pi
                pts.append(CGPoint(x: c.center.x + cos(a) * r, y: c.center.y + sin(a) * r))
            }
        }
        pts.sort { ($0.x, $0.y) < ($1.x, $1.y) }
        guard pts.count > 2 else { return Path() }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for p in pts {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in pts.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        var path = Path()
        path.addLines(Array(lower.dropLast() + upper.dropLast()))
        path.closeSubpath()
        return path
    }
}

/// Lays the map out only when its tree changes; activity alone never moves a pebble.
/// Seats go to and from `MapSeatStore` so every session keeps its place across launches.
@MainActor
final class AgentMapLayoutCache {
    private var tree: [PebbleNode]?
    private var seats: PebbleSeats?
    private var layout: PebbleLayoutResult?

    func scene(for map: AgentMap, store: MapSeatStore) -> AgentMapScene {
        let (nodes, sessions, chains) = AgentMapScene.tree(map)
        if nodes != tree || layout == nil {
            let result = PebbleLayout.layout(nodes, seats: seats ?? Self.pebbleSeats(store.seats))
            if result.seats != seats { store.save(Self.mapSeats(result.seats)) }
            tree = nodes
            seats = result.seats
            layout = result
        }
        return AgentMapScene(map: map, layout: layout!, sessions: sessions, chains: chains)
    }

    // The store keeps scope → member → Int (juancode-l4im.3); the engine's seats have three
    // tables (juancode-l4im.2). Leaf seats use the scope as is, group seats and settled
    // distances (in hundredths of a point) get their own prefixed scopes.
    private static let groupScope = "group:", distanceScope = "distance"

    static func mapSeats(_ s: PebbleSeats) -> MapSeats {
        var out: MapSeats = [:]
        for (d, m) in s.seats { out[d == PebbleLayout.origin ? MapSeats.origin : d] = m }
        for (d, m) in s.groupSeats { out[groupScope + d] = m }
        out[distanceScope] = s.groupDistance.mapValues { Int(($0 * 100).rounded(.up)) }
        return out
    }

    static func pebbleSeats(_ m: MapSeats) -> PebbleSeats {
        var s = PebbleSeats()
        for (scope, members) in m {
            if scope == distanceScope {
                s.groupDistance = members.mapValues { Double($0) / 100 }
            } else if scope.hasPrefix(groupScope) {
                s.groupSeats[String(scope.dropFirst(groupScope.count))] = members
            } else {
                s.seats[scope == MapSeats.origin ? PebbleLayout.origin : scope] = members
            }
        }
        return s
    }
}

// MARK: - Camera

/// World → screen: positions scale with zoom; pebbles stop growing past 100%.
struct AgentMapCamera: Equatable {
    var zoom: Double = 1
    /// Where the world origin sits on screen.
    var offset: CGPoint = .zero

    /// Zoom steps by √φ: … 62 · 79 · 100 · 127 · 162 % …
    static let steps: [Double] = (-8...4).map { pow(PebbleLayout.phi, Double($0) / 2) }
    static let range = steps.first!...steps.last!
    /// Session labels from about 125%.
    static let labelZoom = 1.25

    func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * zoom + offset.x, y: p.y * zoom + offset.y) }
    func toWorld(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - offset.x) / zoom, y: (p.y - offset.y) / zoom) }
    var pebbleScale: Double { min(zoom, 1) }

    mutating func setZoom(_ z: Double, around anchor: CGPoint) {
        let next = min(max(z, Self.range.lowerBound), Self.range.upperBound)
        let w = toWorld(anchor)
        zoom = next
        offset = CGPoint(x: anchor.x - w.x * next, y: anchor.y - w.y * next)
    }

    static func fit(_ bounds: CGRect, in size: CGSize, insets: EdgeInsets) -> AgentMapCamera {
        let w = max(1, size.width - insets.leading - insets.trailing)
        let h = max(1, size.height - insets.top - insets.bottom)
        guard bounds.width > 0, bounds.height > 0 else {
            return AgentMapCamera(zoom: 1, offset: CGPoint(x: insets.leading + w / 2, y: insets.top + h / 2))
        }
        let z = min(max(min(w / bounds.width, h / bounds.height), range.lowerBound), 1)
        return AgentMapCamera(zoom: z, offset: CGPoint(x: insets.leading + w / 2 - bounds.midX * z,
                                                       y: insets.top + h / 2 - bounds.midY * z))
    }
}

// MARK: - View

struct AgentMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cache = AgentMapLayoutCache()
    @State private var camera: AgentMapCamera?
    @State private var dragStart: CGPoint?
    @State private var pinchStart: Double?
    @State private var panZoom = ChainGraphPanZoom()

    private static let insets = EdgeInsets(top: 56, leading: 24, bottom: 64, trailing: 24)

    var body: some View {
        let map = model.agentMap
        let scene = cache.scene(for: map, store: model.mapSeats)
        let context = Dictionary(model.sessions.compactMap { m in m.usage?.contextFraction.map { (m.id, $0) } },
                                 uniquingKeysWith: { a, _ in a })
        GeometryReader { geo in
            let cam = camera ?? AgentMapCamera.fit(scene.bounds, in: geo.size, insets: Self.insets)
            let moving = !reduceMotion && scene.pebbles.contains { $0.session.status.state == .working || $0.session.status.state == .needsYou }
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                Canvas { ctx, size in
                    Self.draw(&ctx, size: size, scene: scene, camera: cam, context: context,
                              time: moving ? t : nil)
                }
            }
            .background(AgentMapStyle.canvas)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { v in
                    let start = dragStart ?? cam.offset
                    dragStart = start
                    var next = cam
                    next.offset = CGPoint(x: start.x + v.translation.width, y: start.y + v.translation.height)
                    camera = next
                }
                .onEnded { _ in dragStart = nil })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { v in
                    let start = pinchStart ?? cam.zoom
                    pinchStart = start
                    var next = cam
                    next.setZoom(start * v.magnification, around: v.startLocation)
                    camera = next
                }
                .onEnded { _ in pinchStart = nil })
            .onContinuousHover { phase in
                switch phase {
                case let .active(p): panZoom.pointer = p
                case .ended: panZoom.pointer = nil
                }
            }
            .onAppear {
                panZoom.install(pan: { dx, dy in
                    var next = camera ?? AgentMapCamera.fit(scene.bounds, in: geo.size, insets: Self.insets)
                    next.offset.x += dx
                    next.offset.y += dy
                    camera = next
                }, zoomBy: { factor, at in
                    var next = camera ?? AgentMapCamera.fit(scene.bounds, in: geo.size, insets: Self.insets)
                    next.setZoom(next.zoom * factor, around: at ?? CGPoint(x: geo.size.width / 2, y: geo.size.height / 2))
                    camera = next
                })
            }
            .onDisappear { panZoom.remove() }
            .overlay(alignment: .top) { header(map) }
            .overlay(alignment: .bottomLeading) { AgentMapTally(tally: map.tally).padding(16) }
            .overlay(alignment: .bottomTrailing) {
                zoomControls(cam, size: geo.size, fit: { camera = nil }).padding(16)
            }
            .overlay {
                if scene.pebbles.isEmpty {
                    Text("No agent sessions yet").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Agents at work map")
        }
        .environment(\.colorScheme, .dark)
        .onExitCommand { model.showingAgentMap = false }
    }

    private func header(_ map: AgentMap) -> some View {
        func chainCount(_ c: [MapChain]) -> Int { c.count + c.reduce(0) { $0 + chainCount($1.subchains) + $1.roots.reduce(0) { $0 + sub($1) } } }
        func sub(_ s: MapSession) -> Int { chainCount(s.subchains) + s.children.reduce(0) { $0 + sub($1) } }
        let unchained = map.unchained.reduce(0) { $0 + AgentMapScene.count($1) }
        let n = map.sessions.count
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Agents at work").font(.system(size: 14, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
            Text("\(n) session\(n == 1 ? "" : "s") · \(chainCount(map.chains)) chains · \(unchained) unchained")
                .font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
            Spacer()
            Button { model.showingAgentMap = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                .help("Close the map (Esc)")
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(AgentMapStyle.canvas.opacity(0.92))
    }

    private func zoomControls(_ cam: AgentMapCamera, size: CGSize, fit: @escaping () -> Void) -> some View {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        func step(_ up: Bool) {
            let z = up ? AgentMapCamera.steps.first { $0 > cam.zoom * 1.001 } : AgentMapCamera.steps.last { $0 < cam.zoom / 1.001 }
            guard let z else { return }
            var next = cam
            next.setZoom(z, around: center)
            camera = next
        }
        return HStack(spacing: 12) {
            Button { step(false) } label: { Image(systemName: "minus") }.help("Zoom out")
            Text("\(Int((cam.zoom * 100).rounded()))%").font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(AgentMapStyle.label).frame(minWidth: 40)
            Button { step(true) } label: { Image(systemName: "plus") }.help("Zoom in")
            Divider().frame(height: 14)
            Button("Fit", action: fit).help("Show every session")
        }
        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    /// The whole map, back to front: grounds, hollows, labels, pebbles.
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, scene: AgentMapScene, camera cam: AgentMapCamera,
                     context: [String: Double], time: Double?) {
        let world = CGAffineTransform(a: cam.zoom, b: 0, c: 0, d: cam.zoom, tx: cam.offset.x, ty: cam.offset.y)
        let view = CGRect(origin: .zero, size: size).insetBy(dx: -80, dy: -80)
        for g in scene.grounds {
            let p = g.path.applying(world)
            ctx.fill(p, with: .color(g.isChain ? AgentMapStyle.chainGround : AgentMapStyle.groupGround))
            ctx.stroke(p, with: .color(AgentMapStyle.groundEdge), lineWidth: 1)
        }
        for h in scene.hollows {
            let c = cam.toScreen(h.center), r = h.radius * cam.zoom
            guard view.intersects(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) else { continue }
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(AgentMapStyle.hollow))
        }
        // Chain names show at every zoom; hollow names once there is room for them.
        for l in scene.labels where l.bold || cam.zoom >= 0.3 {
            do {
                let at = cam.toScreen(l.at)
                guard view.contains(at) else { continue }
                var top = at
                if let d = l.detail {
                    ctx.draw(Text(d).font(.system(size: 10)).foregroundColor(AgentMapStyle.labelDim), at: at, anchor: l.anchor)
                    top.y -= 14
                }
                ctx.draw(Text(l.text).font(.system(size: l.bold ? 13 : 10.5, weight: l.bold ? .semibold : .regular))
                            .foregroundColor(l.bold ? AgentMapStyle.label : AgentMapStyle.labelDim),
                         at: top, anchor: l.anchor)
            }
        }
        let s = cam.pebbleScale
        let labels = cam.zoom >= AgentMapCamera.labelZoom
        for p in scene.pebbles {
            let c = cam.toScreen(p.center)
            guard view.contains(c) else { continue }
            let status = p.session.status
            let shell = status.processGone && (status.state == .done || status.state == .exited)
            let d = (shell ? PebbleLayout.pebble / PebbleLayout.phi : p.diameter) * s
            let pulse: Double? = time.map { t in
                let period = status.state == .needsYou ? 3.2 : 2.4
                let phase = Double(abs(p.session.seatKey.hashValue % 1000)) / 1000
                return (t / period + phase).truncatingRemainder(dividingBy: 1)
            }
            PebbleArt.draw(&ctx, status: status, at: c, diameter: d,
                           pulse: status.state == .working || status.state == .needsYou ? pulse : nil)
            if p.session.isDispatcher { PebbleArt.forkBadge(&ctx, on: c, diameter: d) }
            // The context hairline under every live session; it turns warm at 90%.
            var below = c.y + d / 2 + 4 * s
            if !status.processGone, let f = context[p.session.id] {
                let w = d * 0.55, x = c.x - w / 2, h = max(1, 2 * s)
                ctx.fill(Path(CGRect(x: x, y: below, width: w, height: h)), with: .color(.white.opacity(0.14)))
                ctx.fill(Path(CGRect(x: x, y: below, width: w * min(max(f, 0), 1), height: h)),
                         with: .color(f >= 0.9 ? AgentMapStyle.color(.needsYou) : .white.opacity(0.75)))
                below += h
            }
            if labels || p.session.isDispatcher && cam.zoom >= 0.3 {
                ctx.draw(Text(p.session.title.count > 24 ? String(p.session.title.prefix(23)) + "…" : p.session.title)
                            .font(.system(size: 10.5, weight: p.session.isDispatcher ? .semibold : .regular))
                            .foregroundColor(AgentMapStyle.label),
                         at: CGPoint(x: c.x, y: below + 3), anchor: .top)
            }
        }
    }
}

/// The state tally: every state with its glyph, name and count.
struct AgentMapTally: View {
    let tally: [MapState: Int]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(MapState.allCases, id: \.self) { s in
                HStack(spacing: 6) {
                    Canvas { ctx, size in
                        PebbleArt.draw(&ctx, status: MapStatus(state: s, processGone: s == .exited),
                                       at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: 13, pulse: nil)
                    }
                    .frame(width: 18, height: 18)
                    Text(AgentMapStyle.name(s)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    Text("\(tally[s] ?? 0)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.label)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }
}
