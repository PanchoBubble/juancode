import SwiftUI
import JuancodeCore
import JuancodeClient

// Agents at work (juancode-l4im.4): every agent session as a pebble on one charcoal
// canvas, placed by the φ rule (`PebbleLayout`) from the map model (`AgentMap`).
// Design: designs/pebbles-v2-fable.fig, frames 'Overview', 'States and motion' and
// 'Solo session'; constants in docs/design/agents-at-work/README.md.
//
// Everything on the map is drawn in one Canvas from world coordinates through
// `AgentMapCamera`, so a few hundred sessions cost a few hundred path fills, not views.
// `AgentMapScene` keeps each pebble's world centre and diameter: hit-testing is a
// lookup through `camera.toWorld`.

/// A sidebar click the open map follows (juancode-l4im.12): a session row selects its pebble, a
/// chain card (by slug) flies to the chain and fades the rest. Neither changes zoom or seats.
enum AgentMapSidebarPick: Equatable {
    case session(String)
    case chain(String)
    /// A project header: focuses its territory (juancode-tsoj.5).
    case project(String)
}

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
    /// v3 pebble inks (agents-at-work-v3-fable.fig): #F4F2EC provider mark, #ECE9E3 lead ring,
    /// #161617 core, #3A2719 needs-you umber core, #1B1B1C badge glyph and outline.
    static let providerInk = Color(red: 0.9569, green: 0.9490, blue: 0.9255)
    static let leadRing = Color(red: 0.9255, green: 0.9137, blue: 0.8902)
    static let core = Color(red: 22 / 255, green: 22 / 255, blue: 23 / 255)
    static let needsCore = Color(red: 0.2275, green: 0.1529, blue: 0.0980)
    static let badgeInk = Color(red: 27 / 255, green: 27 / 255, blue: 28 / 255)
    /// Context use from which the hairline turns warm (Neon: earlier than 90%).
    static let contextWarning = 0.85

    /// A project's quiet accent (juancode-l4im.60): the one place colour names something other
    /// than state, so it stays on ground edges, a project name and small dots, never a fill.
    static func project(_ project: String) -> Color {
        Color(hue: MapProjects.hue(project), saturation: 0.42, brightness: 0.86)
    }

    static func color(_ s: MapState) -> Color {
        switch s {
        case .working: Color(red: 0.9098, green: 0.7608, blue: 0.3294)  // #E8C254
        case .starting: Color(red: 0.32, green: 0.78, blue: 0.71)
        case .needsYou: Color(red: 0.9412, green: 0.5882, blue: 0.3686)  // #F0965E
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

// MARK: - Scene (model → layout → world geometry)

/// The map in world coordinates, rebuilt only when the tree's shape changes.
struct AgentMapScene {
    struct Pebble {
        var session: MapSession
        var center: CGPoint
        var diameter: Double
        /// Its number on the map, depth first in dispatch order: the small figure above-left of
        /// it up close, and "14 · Orchestrator" under a dispatcher (juancode-l4im.40).
        var number = 0
        /// It dispatched sessions that sit in its own hollow, which names it.
        var hasHollow = false
        /// Its dispatcher's session id, if it was dispatched by another pebble on the map.
        var parentId: String? = nil
        /// How much its hollow lets it grow (`MapShelf.fillScale`): live pebbles fill their cell.
        var fill = 1.0
        /// In a low-zoom compacted scene (`MapCompaction.layout`), its on-screen diameter over that zoom.
        var compacted: Double? = nil
        /// A tween frame's leaver (juancode-m3mt.10): how far through leaving, 0…1.
        var leaving: Double? = nil

        /// Its size on screen at `cam`: one rule for drawing and hit-testing.
        func screenDiameter(_ cam: AgentMapCamera) -> Double {
            compacted.map { $0 * cam.zoom }
                ?? MapShelf.cellDiameter(base: diameter, fill: fill, zoom: cam.zoom, lead: diameter > PebbleLayout.pebble)
        }
    }
    struct Label {
        var text: String
        var at: CGPoint
    }
    struct OriginAnchor: Equatable, Identifiable {
        var origin: MapAssistantOrigin
        /// World point the purple Assistant origin pill stands over: above its highest target.
        var position: CGPoint
        /// How far above `position` the pill sits, in screen points, so it keeps its distance
        /// from the rims at any zoom and on a compacted scene alike.
        var lift: Double = 56
        /// World positions on the drawn top rims (a chain's ground over its hollow, or a bare
        /// pebble) of what it spawned, where the dotted tethers land.
        var targets: [CGPoint]
        /// Every session id spawned by this origin (for click-to-highlight focus).
        var sessions: Set<String>
        /// Number of spawned top-level chains/groups currently shown.
        var spawnedCount: Int

        var id: String { origin.id }

        /// The pill's centre on screen.
        func pill(_ cam: AgentMapCamera) -> CGPoint {
            let p = cam.toScreen(position)
            return CGPoint(x: p.x, y: p.y - lift)
        }
    }

    var pebbles: [Pebble] = []
    /// Tween frames only: pebbles shrinking out. Drawn faded and nothing else: no label, link,
    /// tether or hit, which is why they are not in `pebbles`.
    var leavers: [Pebble] = []
    /// Dispatcher hollows with seats, in world coordinates.
    var hollows: [PebbleCircle] = []
    /// Reserved seats nobody sits in, drawn as a small "seat kept" ring (juancode-l4im.18).
    var kept: [CGPoint] = []
    /// Grounds as hull paths with precomputed world bounding rects, outermost first; `isChain`
    /// for a root chain's, `chain` the slug of the chain whose ground it is.
    /// `project` is its top-level group's, set only while the map shows several (juancode-l4im.60).
    var grounds: [(path: Path, bounds: CGRect, isChain: Bool, chain: String?, project: String?)] = []
    /// Floating labels: only "N solo sessions" now; chain and hollow names are docked `rimTabs`.
    var labels: [Label] = []
    /// Chain headers and hollow names docked on their rims (AgentMapSceneChrome.swift).
    var rimTabs: [RimTab] = []
    /// Finished-work shelves docked on their hollows' bottom rims.
    var shelfChips: [ShelfChip] = []
    /// One frame per project while the map shows several.
    var territories: [Territory] = []
    /// Purple Assistant origin pills and their tether targets, in world coordinates.
    var originAnchors: [OriginAnchor] = []
    var bounds: CGRect = .zero
    /// Dispatch stems, dispatcher → its groups' rims (AgentMapLinks.swift).
    var stems: [Stem] = []
    /// Handoffs, successors and PR watches from the model.
    var links: [MapLink] = []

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

    /// Every chain's descendant session ids in one pass over `map`, instead of walking the full
    /// tree per chain.
    static func chainMemberMap(_ map: AgentMap) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        func walkSession(_ s: MapSession) -> Set<String> {
            var set: Set<String> = [s.id]
            for child in s.children { set.formUnion(walkSession(child)) }
            for sub in s.subchains { set.formUnion(walkChain(sub)) }
            return set
        }
        @discardableResult
        func walkChain(_ c: MapChain) -> Set<String> {
            var set: Set<String> = []
            for r in c.roots { set.formUnion(walkSession(r)) }
            for sub in c.subchains { set.formUnion(walkChain(sub)) }
            out[c.slug] = set
            return set
        }
        for c in map.chains { walkChain(c) }
        for s in map.unchained { _ = walkSession(s) }
        return out
    }

    /// `numbers`: each session's stored pebble number (`MapSeatStore.numbers`); nil numbers
    /// them in dispatch order. `attribution`: each session's project (`MapProjects.attribution`),
    /// empty when the map shows one project and naming it would be clutter.
    init(map: AgentMap, layout: PebbleLayoutResult, sessions: [String: MapSession], chains: [String: MapChain],
         numbers: [String: Int]? = nil, attribution: [String: String] = [:],
         groups: [MapProjects.Group] = [], shelves: [MapShelf.Host: MapShelf] = [:],
         compacted: [String: Double] = [:], chainMembers: [String: Set<String>]? = nil,
         leaving: [String: MapSession] = [:], badgeRow: Double = 30) {
        // A tween frame's leavers draw as bare shapes; the rest of the scene never sees them.
        var layout = layout
        var gone: (pebbles: [PebblePlacement], hollows: [PebbleCircle], grounds: [PebbleGround]) = ([], [], [])
        if layout.pebbles.contains(where: { $0.leaving != nil }) || layout.hollows.contains(where: { $0.leaving != nil })
            || layout.grounds.contains(where: { $0.leaving != nil }) {
            gone.pebbles = layout.pebbles.filter { $0.leaving != nil }
            gone.hollows = layout.hollows.filter { $0.leaving != nil && $0.visible && $0.size > 0 }.map(\.circle)
            gone.grounds = layout.grounds.filter { $0.leaving != nil }
            layout.pebbles.removeAll { $0.leaving != nil }
            layout.hollows.removeAll { $0.leaving != nil }
            layout.grounds.removeAll { $0.leaving != nil }
        }
        // A group's project: its lead's, or for a chain centred on itself, its first member's.
        func project(_ id: String) -> String? { (sessions[id]?.id ?? chains[id]?.roots.first?.id).flatMap { attribution[$0] } }
        let chainGroupBySlug = Dictionary(groups.compactMap { g in g.chainSlug.map { ($0, g) } }, uniquingKeysWith: { a, _ in a })
        let chainMembers = chainMembers ?? Self.chainMemberMap(map)
        let topLevel = Set(layout.pebbles.filter { $0.parent == PebbleLayout.origin }.map(\.id))
        var labels: [Label] = []
        var box = CGRect.null
        func grow(_ c: CGPoint, _ r: Double) { box = box.union(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }

        var solo: [String: (rect: CGRect, count: Int)] = [:]
        let numbers = numbers ?? Dictionary(map.sessions.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { a, _ in a })
        let withHollow = Set(layout.hollows.filter { $0.visible && $0.size > 0 }.map(\.id))
        // Each hollow's pebbles (its dispatcher at the centre and its leaves) grow together into the room it has.
        // Compacted scenes carry explicit per-pebble diameters, so `fill` is never read on them.
        var fill: [String: Double] = [:]
        if compacted.isEmpty {
            let pebbleById = Dictionary(layout.pebbles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var leavesByParent: [String: [PebblePlacement]] = [:]
            for p in layout.pebbles where !p.isGroup { leavesByParent[p.parent, default: []].append(p) }
            for h in layout.hollows where h.visible && h.size > 0 {
                var members: [PebblePlacement] = []
                if let center = pebbleById[h.id] { members.append(center) }
                if let leaves = leavesByParent[h.id] {
                    for p in leaves where p.id != h.id { members.append(p) }
                }
                let k = MapShelf.fillScale(hollow: h.circle, members: members.map { PebbleCircle(center: $0.center, radius: $0.diameter / 2) })
                for m in members { fill[m.id] = k }
                fill[h.id] = k
            }
        }
        pebbles.reserveCapacity(layout.pebbles.count)
        for p in layout.pebbles {
            guard let s = sessions[p.id] else { continue }  // a chain's own centre is no session
            let parentId = p.parent == PebbleLayout.origin ? nil : sessions[p.parent]?.id
            pebbles.append(Pebble(session: s, center: p.center, diameter: p.diameter, number: numbers[s.id] ?? 0,
                                  hasHollow: withHollow.contains(p.id), parentId: parentId, fill: fill[p.id] ?? 1,
                                  compacted: compacted[p.id]))
            grow(p.center, p.diameter)
            if p.parent == PebbleLayout.origin, !p.isGroup, chains[p.id] == nil {
                let key = project(p.id) ?? ""
                var g = solo[key] ?? (.null, 0)
                g.rect = g.rect.union(CGRect(x: p.center.x - 21, y: p.center.y - 21, width: 42, height: 42))
                g.count += 1
                solo[key] = g
            }
        }
        kept = layout.kept.map(\.center)
        for h in layout.hollows where h.visible && h.size > 0 {
            hollows.append(h.circle)
            grow(h.circle.center, h.circle.radius)
            let c = h.circle.center
            // Its finished work docks on its bottom rim: the dispatcher's own and, for a chain's
            // hollow, the chain's loose members.
            let hosts = [sessions[h.id].map { MapShelf.Host.session($0.seatKey) }, chains[h.id].map { .chain($0.slug) }]
                .compactMap { $0 }.filter { shelves[$0] != nil }
            if !hosts.isEmpty {
                shelfChips.append(ShelfChip(hosts: Set(hosts), sessions: hosts.flatMap { shelves[$0]!.sessions },
                                            expanded: hosts.allSatisfy { shelves[$0]!.expanded },
                                            at: CGPoint(x: c.x, y: c.y + h.circle.radius)))
            }
            // A hollow says whose cell it is on its top rim; a chain's own hollow is named by its header.
            if let s = sessions[h.id], chains[h.id] == nil {
                // An unchained group has no chain header, so its own name says its project.
                let owner = topLevel.contains(h.id) ? project(h.id) : nil
                rimTabs.append(RimTab(text: Self.cellName(s) + (owner.map { " · " + MapProjects.name($0) } ?? ""),
                                      at: CGPoint(x: c.x, y: c.y - h.circle.radius), kind: .hollow, project: owner))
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
        var originBuckets: [String: (origin: MapAssistantOrigin, targets: [CGPoint], sessions: Set<String>)] = [:]
        var originOrder: [String] = []
        func recordOrigin(_ origin: MapAssistantOrigin, target: CGPoint, members: Set<String>) {
            if var bucket = originBuckets[origin.id] {
                bucket.targets.append(target)
                bucket.sessions.formUnion(members)
                originBuckets[origin.id] = bucket
            } else {
                originOrder.append(origin.id)
                originBuckets[origin.id] = (origin, [target], members)
            }
        }
        var groundRectById: [String: CGRect] = [:]
        let groundPadById = Dictionary(layout.grounds.map { ($0.id, $0.pad) }, uniquingKeysWith: { a, _ in a })
        let state = Dictionary(map.sessions.map { ($0.id, $0.status.state) }, uniquingKeysWith: { a, _ in a })
        for g in layout.grounds {
            let tree = hollowById[g.id].map { [$0] + stems(g.id).compactMap { hollowById[$0.1] } }
            let hull = Self.ground(tree ?? g.hollows, pad: g.pad)
            let r = hull.boundingRect
            grounds.append((hull, r, g.isChain, chains[g.id]?.slug, project(g.id)))
            groundRectById[g.id] = r
            box = box.union(r)
            if let c = chains[g.id] {
                // Docked on the ground's top edge right above the chain's own hollow (Overview:
                // names are docked, never floating); a nested chain's tab hangs off its stem.
                let top = hollowById[g.id].map { CGPoint(x: $0.center.x, y: $0.center.y - $0.radius - g.pad) }
                    ?? CGPoint(x: r.midX, y: r.minY)
                // Chain and repo project (never "oracle"), plus concise multi-repo breakdown for cross-repo chains.
                let owner = project(g.id)
                let group = chainGroupBySlug[c.slug]
                let repoLabel = owner.map(MapProjects.name)
                    ?? (group?.project.map(MapProjects.name) ?? (c.project.isEmpty ? nil : c.project))
                let named = owner != nil && repoLabel != nil && repoLabel != c.name
                let memberIds = chainMembers[c.slug] ?? []
                var working = 0, needsYou = 0
                for id in memberIds {
                    switch state[id] {
                    case .working: working += 1
                    case .needsYou: needsYou += 1
                    default: break
                    }
                }
                rimTabs.append(RimTab(text: named ? "\(c.name) · \(repoLabel!)" : c.name, at: top,
                                      kind: g.isChain ? .chain : .subchain, project: owner, chain: c.slug,
                                      working: working, needsYou: needsYou,
                                      detail: group?.multiRepoSummary,
                                      rim: hollowById[g.id].map { PebbleCircle(center: $0.center, radius: $0.radius + g.pad) }))
                // Only onto a drawn hollow's rim: a chain with none has no tether.
                if let origin = c.origin, withHollow.contains(g.id) {
                    let members = group.map { Set($0.sessions) } ?? memberIds
                    recordOrigin(origin, target: top, members: members)
                }
            }
        }
        func sessionIds(_ s: MapSession) -> Set<String> {
            var set: Set<String> = [s.id]
            for child in s.children { set.formUnion(sessionIds(child)) }
            for sub in s.subchains { set.formUnion(chainMembers[sub.slug] ?? []) }
            return set
        }
        for p in layout.pebbles where p.parent == PebbleLayout.origin && chains[p.id] == nil {
            guard let s = sessions[p.id], let origin = s.origin else { continue }
            // Its drawn top rim: its ground over its hollow, else the pebble's own.
            let pad = groundPadById[p.id] ?? 0
            let top = withHollow.contains(p.id)
                ? hollowById[p.id].map { CGPoint(x: $0.center.x, y: $0.center.y - $0.radius - pad) }
                : CGPoint(x: p.center.x, y: p.center.y - (compacted[p.id] ?? p.diameter) / 2)
            guard let top else { continue }
            recordOrigin(origin, target: top, members: sessionIds(s))
        }
        var placedAnchors: [OriginAnchor] = []
        for id in originOrder {
            guard let bucket = originBuckets[id], !bucket.targets.isEmpty else { continue }
            let minX = bucket.targets.map(\.x).min() ?? 0
            let maxX = bucket.targets.map(\.x).max() ?? 0
            let minY = bucket.targets.map(\.y).min() ?? 0
            let pos = CGPoint(x: (minX + maxX) / 2, y: minY)
            var lift: Double = bucket.targets.count > 1 ? 66 : 56
            // shortcut: pills stack when their world points are close; at a far zoom-out two
            // further apart can still touch on screen.
            while placedAnchors.contains(where: { abs($0.position.x - pos.x) < 160 && abs($0.position.y - pos.y) < 30 && $0.lift == lift }) {
                lift += 34
            }
            placedAnchors.append(OriginAnchor(
                origin: bucket.origin,
                position: pos,
                lift: lift,
                targets: bucket.targets,
                sessions: bucket.sessions,
                spawnedCount: bucket.targets.count
            ))
        }
        self.originAnchors = placedAnchors
        for (_, g) in solo.sorted(by: { $0.key < $1.key }) {
            labels.append(Label(text: "\(g.count) solo session\(g.count == 1 ? "" : "s")",
                                at: CGPoint(x: g.rect.midX, y: g.rect.minY - 14)))
        }
        self.labels = labels
        territories = Self.territories(layout: layout, chains: chains, project: project, groundRects: groundRectById,
                                       groups: groups, statuses: state, badgeRow: badgeRow)
        for t in territories { box = box.union(t.rect) }
        bounds = box.isNull ? .zero : box.insetBy(dx: -24, dy: -40)
        self.stems = Self.stems(layout, sessions: sessions, attribution: attribution)
        links = map.links
        for p in gone.pebbles {
            guard let s = sessions[p.id] ?? leaving[p.id] else { continue }
            // Its hollow's fill, so it starts the size it was drawn.
            leavers.append(Pebble(session: s, center: p.center, diameter: p.diameter, fill: fill[p.parent] ?? 1,
                                  compacted: compacted[p.id], leaving: p.leaving))
        }
        hollows += gone.hollows
        grounds.insert(contentsOf: gone.grounds.map { g in
            let hull = Self.ground(g.hollows, pad: g.pad)
            return (hull, hull.boundingRect, g.isChain, nil, nil)
        }, at: 0)
    }

    /// Whose cell a hollow is: "lead · Relay recovery", "implementer · Storage"; the title alone
    /// when the dispatcher has no role.
    static func cellName(_ s: MapSession) -> String {
        guard let role = s.role, !role.isEmpty else { return s.title }
        return "\(role == "orchestrator" ? "lead" : role) · \(s.title)"
    }

    static func count(_ s: MapSession) -> Int { 1 + s.children.reduce(0) { $0 + count($1) } + s.subchains.reduce(0) { $0 + count($1) } }
    static func count(_ c: MapChain) -> Int { c.roots.reduce(0) { $0 + count($1) } + c.subchains.reduce(0) { $0 + count($1) } }

    /// A ground that hugs its hollows (juancode-l4im.55): each hollow grown by `pad`, joined to
    /// its neighbours by a fillet of radius `pad` (the closing of the discs), so no ground
    /// reaches past the margin except to round a join. Hollows too far apart for that are joined
    /// by the shortest necks that keep the ground one piece. The old convex hull of each pair
    /// filled the whole notch between two hollows: the stray wedge.
    static func ground(_ circles: [PebbleCircle], pad: Double) -> Path {
        let discs = circles.map { (c: $0.center, r: $0.radius + pad) }
        var path = Path()
        for d in discs { path.addEllipse(in: CGRect(x: d.c.x - d.r, y: d.c.y - d.r, width: 2 * d.r, height: 2 * d.r)) }
        let n = discs.count
        guard n > 1 else { return path }
        struct EdgePair: Hashable { var a: Int; var b: Int }
        func dist(_ i: Int, _ j: Int) -> Double { hypot(discs[i].c.x - discs[j].c.x, discs[i].c.y - discs[j].c.y) }
        func gap(_ i: Int, _ j: Int) -> Double { dist(i, j) - discs[i].r - discs[j].r }
        var edges = Set<EdgePair>()
        for i in 0..<n { for j in i + 1..<n where gap(i, j) <= 2 * pad { edges.insert(EdgePair(a: i, b: j)) } }
        // Prim's minimum spanning tree by gap, so a far group still joins by its shortest neck.
        var joined: Set<Int> = [0]
        while joined.count < n {
            var best: (i: Int, j: Int)?, bestGap = Double.infinity
            for i in joined {
                for j in 0..<n where !joined.contains(j) {
                    let g = gap(i, j)
                    if g < bestGap { bestGap = g; best = (i, j) }
                }
            }
            guard let (i, j) = best else { break }
            edges.insert(EdgePair(a: min(i, j), b: max(i, j)))
            joined.insert(j)
        }
        for e in edges {
            let (a, b) = (discs[e.a], discs[e.b])
            let d = dist(e.a, e.b)
            guard d > abs(a.r - b.r) else { continue }  // one disc inside the other
            // The fillet circles touch both discs: centred where the discs grown by f cross.
            let f = max(pad, (d - a.r - b.r) / 2 + 1)
            let (ra, rb) = (a.r + f, b.r + f)
            let x = (d * d + ra * ra - rb * rb) / (2 * d), h = (ra * ra - x * x).squareRoot()
            let u = CGPoint(x: (b.c.x - a.c.x) / d, y: (b.c.y - a.c.y) / d)
            let m = CGPoint(x: a.c.x + u.x * x, y: a.c.y + u.y * x)
            let p1 = CGPoint(x: m.x - u.y * h, y: m.y + u.x * h), p2 = CGPoint(x: m.x + u.y * h, y: m.y - u.x * h)
            var quad = Path()
            quad.addLines([a.c, p1, b.c, p2])
            quad.closeSubpath()
            var fillets = Path()
            for p in [p1, p2] { fillets.addEllipse(in: CGRect(x: p.x - f, y: p.y - f, width: 2 * f, height: 2 * f)) }
            path = path.union(quad.subtracting(fillets))
        }
        // Three mutual neighbours: fill the pocket between them, as the Overview frame does.
        for e in edges { for k in e.b + 1..<n where edges.contains(EdgePair(a: e.a, b: k)) && edges.contains(EdgePair(a: e.b, b: k)) {
            var tri = Path()
            tri.addLines([discs[e.a].c, discs[e.b].c, discs[k].c])
            tri.closeSubpath()
            path = path.union(tri)
        } }
        return path
    }
}

/// Lays the map out only when its tree changes; activity alone never moves a pebble.
/// Seats go to and from `MapSeatStore` so every session keeps its place across launches.
@MainActor
final class AgentMapLayoutCache {
    private struct GroundSpec {
        var id: String
        var hollowIds: [String]
        var fallback: [PebbleCircle]
        var pad: Double
    }
    private struct TopProject: Equatable {
        var id: String
        var project: String
        var worldCenter: CGPoint
        var diameter: Double
    }
    private struct Inputs {
        var map: AgentMap
        var layout: PebbleLayoutResult
        var sessions: [String: MapSession]
        var chains: [String: MapChain]
        var numbers: [String: Int]
        var attribution: [String: String]
        var groups: [MapProjects.Group]
        var shelves: [MapShelf.Host: MapShelf]
        var hollows: [MapCompaction.Hollow]
        var plan: MapCompaction.Plan
        var chainMembers: [String: Set<String>]
        var worldHollowById: [String: PebbleCircle]
        var groundSpecs: [GroundSpec]
        var topLevelProjects: [TopProject]
        var hasTerritories: Bool
    }

    private var tree: [PebbleNode]?
    private var seats: PebbleSeats?
    private var layout: PebbleLayoutResult?
    /// The last scene and the map and filter it came from: hulls and labels are rebuilt only
    /// when one of them changes, never on a body pass that changed neither (juancode-3rvh.4).
    private var last: (map: AgentMap, kept: [Int]?, attribution: [String: String], groups: [MapProjects.Group],
                       shelves: [MapShelf.Host: MapShelf], scene: AgentMapScene)?
    private var folded: Set<String> = []
    /// What the last scene was built from, to rebuild it compacted at another zoom (juancode-tsoj.10).
    private var inputs: Inputs?
    private var compactedScenes: [Double: AgentMapScene] = [:]
    private var compactedOrder: [Double] = []
    private static let compactedLimit = 48
    private var fits: [String: AgentMapCamera] = [:]
    private var tween: Tween?
    /// The zoom key the last tween frame was drawn at: what a retarget past the depth cap freezes.
    private var drawnKey: Double?
    /// The last tween frame, so the layers and overlays drawing one display frame share one build.
    private var lastFrame: (tween: ObjectIdentifier, key: Double, at: Date, scene: AgentMapScene)?
    /// Scenes built (compacted or tween frames), for tests to count cache misses.
    private(set) var builds = 0

    private typealias Ends = (layout: PebbleLayoutResult, diameters: [String: Double])

    /// A layout change easing in (juancode-8f6n.3): what the canvas draws until it lands. Both
    /// ends are taken at the drawn zoom, so a zoom alone never tweens and a tween survives one.
    private final class Tween {
        static let duration: TimeInterval = 0.36
        /// The old layout at a zoom key.
        let from: (Double) -> Ends
        let to: Inputs
        let start: Date
        /// How many tweens this one retargets mid-flight, to bound the chain of `from`s.
        let depth: Int
        /// Sessions of the `from` side, so leavers can still draw (juancode-m3mt.10).
        let leaving: [String: MapSession]
        /// Seat keys now folded onto a shelf: their leavers travel into its chip.
        let folded: Set<String>
        /// Where each label sits on the target, placed once and translated while this runs (juancode-m3mt.13).
        let labels: MapLabelPlan
        private var memo: [Double: (from: Ends, to: Ends)] = [:]

        init(from: @escaping (Double) -> Ends, to: Inputs, start: Date, depth: Int, leaving: [String: MapSession],
             arrived: Set<String>) {
            self.from = from
            self.to = to
            self.start = start
            self.depth = depth
            self.leaving = leaving
            folded = Set(to.shelves.values.filter { !$0.expanded }.flatMap { $0.sessions.map(\.seatKey) })
            labels = MapLabelPlan(start: start, duration: Self.duration, arriving: Set(to.sessions.keys).subtracting(arrived))
        }

        var end: Date { start.addingTimeInterval(Self.duration) }

        /// 0…1 through the tween (cubic ease-out, as pebble moves had); nil once it has landed.
        func progress(at now: Date) -> Double? {
            let p = now.timeIntervalSince(start) / Self.duration
            guard p < 1 else { return nil }
            let q = max(0, p)
            return 1 - (1 - q) * (1 - q) * (1 - q)
        }

        /// The layout `k` of the way through, at zoom `key`.
        func blend(_ key: Double, _ k: Double) -> Ends {
            let e = memo[key] ?? (from(key), AgentMapLayoutCache.ends(to, key))
            memo[key] = e
            var d = e.to.diameters.isEmpty ? [:] : e.to.diameters.reduce(into: [String: Double]()) { out, kv in
                out[kv.key] = e.from.diameters[kv.key].map { $0 * (1 - k) + kv.value * k } ?? kv.value
            }
            // Leavers shrink from their compacted size, as `interpolated` shrinks their diameter.
            if !d.isEmpty { for (id, v) in e.from.diameters where d[id] == nil { d[id] = v * (1 - k) } }
            return (e.to.layout.interpolated(from: e.from.layout, t: k, folded: folded), d)
        }
    }

    /// `i`'s layout as a camera at zoom `key` places it (`compacted`'s geometry).
    nonisolated private static func ends(_ i: Inputs, _ key: Double) -> Ends {
        MapCompaction.layout(i.layout, plan: i.plan, zoom: key)
    }

    /// Log-spaced zoom keys across `compactZoom`...`freezeZoom`, 1.6% apart: a flight or pinch
    /// revisits a handful of compacted scenes instead of building one per exact zoom.
    private static let keySteps = 64.0
    static func key(_ zoom: Double) -> Double {
        let lo = MapCompaction.compactZoom, hi = MapCompaction.freezeZoom
        let z = MapCompaction.layoutZoom(zoom), span = log(hi / lo)
        let t = (log(z / lo) / span * keySteps).rounded() / keySteps
        return t <= 0 ? lo : t >= 1 ? hi : lo * exp(t * span)
    }

    /// When the running layout tween lands; nil when none runs.
    func tweenEnd(after now: Date = Date()) -> Date? {
        guard let tween, tween.progress(at: now) != nil else { return nil }
        return tween.end
    }

    /// The running tween's label placement, nil when none runs.
    func labelPlan(after now: Date) -> MapLabelPlan? {
        guard let tween, tween.progress(at: now) != nil else { return nil }
        return tween.labels
    }

    /// What the canvas draws at `zoom` at `now`: mid-tween the layout eased from the old one,
    /// else `compacted(zoom)`. Only the last tween frame is kept: every layer and overlay drawing
    /// the same display frame (dates within 4 ms) shares it.
    func frame(_ zoom: Double, at now: Date) -> AgentMapScene {
        guard let tween, let i = inputs, let k = tween.progress(at: now) else { return compacted(zoom) }
        let key = Self.key(zoom), id = ObjectIdentifier(tween)
        if let f = lastFrame, f.tween == id, f.key == key, abs(f.at.timeIntervalSince(now)) < 0.004 { return f.scene }
        let perf = PerfMonitor.begin(.mapFrameBuild)
        defer { PerfMonitor.end(.mapFrameBuild, perf) }
        builds += 1
        drawnKey = key
        let e = tween.blend(key, k)
        let scene = AgentMapScene(map: i.map, layout: e.layout, sessions: i.sessions, chains: i.chains,
                                  numbers: i.numbers, attribution: i.attribution, groups: i.groups, shelves: i.shelves,
                                  compacted: e.diameters, chainMembers: i.chainMembers, leaving: tween.leaving)
        lastFrame = (id, key, now, scene)
        return scene
    }

    /// `keep` admits top-level groups by index (`MapProjects.groups`); nil shows them all.
    /// Live chains' settled members fold onto their hollows' shelves (`MapShelf`) unless their
    /// shelf is in `expanded` or they are in `onMap` (the selection).
    func scene(for full: AgentMap, store: MapSeatStore, keep: ((Int) -> Bool)? = nil,
               attribution: [String: String] = [:], groups: [MapProjects.Group] = [],
               expanded: Set<MapShelf.Host> = [], onMap: Set<String> = [], animate: Bool = false,
               now: Date = Date()) -> AgentMapScene {
        let (map, shelves) = MapShelf.fold(full, expanded: expanded, keep: onMap)
        let kept = keep.map { (0..<(map.chains.count + map.unchained.count)).filter($0) }
        if let last, last.kept == kept, last.attribution == attribution, last.groups == groups, last.map == map,
           last.shelves == shelves { return last.scene }
        let perf = PerfMonitor.begin(.mapSceneBuild)
        defer { PerfMonitor.end(.mapSceneBuild, perf) }
        let (nodes, sessions, chains) = AgentMapScene.tree(map)
        let folded = Set(shelves.values.filter { !$0.expanded }.flatMap { $0.sessions.map(\.seatKey) })
        if nodes != tree || folded != self.folded || layout == nil {
            let result = PebbleLayout.layout(nodes, seats: seats ?? Self.pebbleSeats(store.seats), links: map.layoutLinks,
                                             folded: folded)
            if result.seats != seats { store.save(Self.mapSeats(result.seats)) }
            tree = nodes
            self.folded = folded
            seats = result.seats
            layout = result
        }
        // Laid out whole, then filtered: a project filter never moves a seat (juancode-l4im.27).
        let shown = keep.map { layout!.keeping(nodes, where: $0) } ?? layout!
        let numbers = store.numbers(for: full.sessions.map(\.id))
        let chainMembers = AgentMapScene.chainMemberMap(map)
        let scene = AgentMapScene(map: map, layout: shown, sessions: sessions, chains: chains, numbers: numbers,
                                  attribution: attribution, groups: groups, shelves: shelves,
                                  chainMembers: chainMembers)
        last = (map, kept, attribution, groups, shelves, scene)
        // Grounds keep off each chain header while packed (`MapCompaction.Hollow.header`).
        let hollowOf = Dictionary(chains.map { ($0.value.slug, $0.key) }, uniquingKeysWith: { a, _ in a })
        let headers = Dictionary(scene.rimTabs.compactMap { t in
            t.kind == .hollow ? nil : t.chain.flatMap { hollowOf[$0] }.map { ($0, AgentMapChrome.headerExtent(t)) }
        }, uniquingKeysWith: { a, _ in a })
        func project(_ id: String) -> String? { (sessions[id]?.id ?? chains[id]?.roots.first?.id).flatMap { attribution[$0] } }
        let hollows = MapCompaction.hollows(from: shown, drawn: Set(sessions.keys), headers: headers, project: project)
        let sameCompaction = inputs?.hollows == hollows
        let plan = sameCompaction ? inputs!.plan : MapCompaction.Plan(hollows: hollows)
        let worldHollowById = Dictionary(shown.hollows.map { ($0.id, $0.circle) }, uniquingKeysWith: { a, _ in a })
        var groupsUnder: [String: [String]] = [:]
        for p in shown.pebbles where p.isGroup { groupsUnder[p.parent, default: []].append(p.id) }
        func descendantGroups(_ id: String) -> [String] {
            (groupsUnder[id] ?? []).flatMap { [$0] + descendantGroups($0) }
        }
        let groundSpecs = shown.grounds.map { g -> GroundSpec in
            let ids = worldHollowById[g.id] != nil
                ? [g.id] + descendantGroups(g.id).filter { worldHollowById[$0] != nil }
                : []
            return GroundSpec(id: g.id, hollowIds: ids, fallback: g.hollows, pad: g.pad)
        }
        let topLevelProjects: [TopProject] = shown.pebbles.compactMap { p in
            guard p.parent == PebbleLayout.origin, let key = project(p.id) else { return nil }
            return TopProject(id: p.id, project: key, worldCenter: p.center, diameter: p.diameter)
        }
        let hasTerritories = Set(topLevelProjects.map(\.project)).count > 1
        let sameGeometry = sameCompaction
            && inputs?.layout == shown
            && inputs?.hasTerritories == hasTerritories
            && inputs?.topLevelProjects == topLevelProjects
        let old = inputs
        defer { if animate, let old, old.layout != shown || !sameCompaction { startTween(from: old, now: now) } }
        if !animate { tween = nil }
        inputs = Inputs(map: map, layout: shown, sessions: sessions, chains: chains, numbers: numbers,
                        attribution: attribution, groups: groups, shelves: shelves,
                        hollows: hollows, plan: plan, chainMembers: chainMembers, worldHollowById: worldHollowById,
                        groundSpecs: groundSpecs, topLevelProjects: topLevelProjects,
                        hasTerritories: hasTerritories)
        compactedScenes = [:]
        compactedOrder = []
        lastFrame = nil
        if !sameGeometry { fits = [:] }
        return scene
    }

    /// Eases from `old` to the new `inputs`; a tween still running is retargeted from where it is.
    private func startTween(from old: Inputs, now: Date) {
        guard let to = inputs else { return }
        let from: (Double) -> Ends
        let depth: Int
        var leaving = old.sessions
        if let prev = tween, let k = prev.progress(at: now) {
            leaving.merge(prev.leaving) { a, _ in a }
            if prev.depth < 3 {
                from = { prev.blend($0, k) }
                depth = prev.depth + 1
            } else if let key = drawnKey {
                // Past the cap: freeze the running blend at the zoom being drawn so the chain of `from`s
                // ends here. Another zoom key within the same 0.36 s falls back to the old layout.
                let frozen = prev.blend(key, k)
                from = { $0 == key ? frozen : Self.ends(old, $0) }
                depth = 0
            } else {
                from = { Self.ends(old, $0) }
                depth = 0
            }
        } else {
            from = { Self.ends(old, $0) }
            depth = 0
        }
        tween = Tween(from: from, to: to, start: now, depth: depth, leaving: leaving, arrived: Set(old.sessions.keys))
    }

    /// The last scene as a camera at `zoom` draws it: its hollows packed and spread
    /// (`MapCompaction.layout`) in that zoom's world units, so draw, hit-test, docked chrome,
    /// territories and links all follow the one transform. Outside `compactZoom`...`freezeZoom`
    /// the world coordinates are invariant, so every zoom ≤ 18% and every zoom ≥ 50% hits one
    /// cached scene, and zooming in past 50% only magnifies.
    func compacted(_ zoom: Double) -> AgentMapScene {
        guard last != nil else { return AgentMapScene() }
        let key = Self.key(zoom)
        if let s = compactedScenes[key] {
            if compactedOrder.last != key, let idx = compactedOrder.firstIndex(of: key) {
                compactedOrder.remove(at: idx)
                compactedOrder.append(key)
            }
            return s
        }
        let perf = PerfMonitor.begin(.mapCompactedBuild)
        defer { PerfMonitor.end(.mapCompactedBuild, perf) }
        builds += 1
        let s = build(key)
        if compactedOrder.count >= Self.compactedLimit {
            let evict = compactedOrder.removeFirst()
            compactedScenes.removeValue(forKey: evict)
        }
        compactedScenes[key] = s
        compactedOrder.append(key)
        return s
    }

    private func build(_ zoom: Double) -> AgentMapScene {
        guard let i = inputs else { return last?.scene ?? AgentMapScene() }
        let c = MapCompaction.layout(i.layout, plan: i.plan, zoom: zoom)
        return AgentMapScene(map: i.map, layout: c.layout, sessions: i.sessions, chains: i.chains, numbers: i.numbers,
                             attribution: i.attribution, groups: i.groups, shelves: i.shelves,
                             compacted: c.diameters, chainMembers: i.chainMembers,
                             badgeRow: MapCompaction.badgeRow(zoom: zoom))
    }

    /// Exact compacted world bounds at `zoom` without building `Path` hulls or `AgentMapScene`,
    /// used by `fit(in:insets:)` bisection so Fit never builds throwaway scenes.
    func compactedBounds(at zoom: Double) -> CGRect {
        guard let last else { return .zero }
        let z = Self.key(zoom)
        if let cached = compactedScenes[z] { return cached.bounds }
        guard let i = inputs else { return last.scene.bounds }
        let placed = i.plan.compact(zoom: z)
        var hollowById: [String: PebbleCircle] = [:]
        hollowById.reserveCapacity(i.hollows.count)
        var circleFrom: [String: (from: PebbleCircle, to: PebbleCircle)] = [:]
        circleFrom.reserveCapacity(i.hollows.count)
        var center: [String: CGPoint] = [:]
        for (h, p) in zip(i.hollows, placed) {
            let c = CGPoint(x: p.center.x / z, y: p.center.y / z)
            let to = PebbleCircle(center: c, radius: p.radius / z)
            hollowById[h.id] = to
            circleFrom[h.id] = (h.circle, to)
            for s in p.seats { center[s.id] = CGPoint(x: c.x + s.offset.x / z, y: c.y + s.offset.y / z) }
        }
        var box = CGRect.null
        func grow(_ c: CGPoint, _ r: Double) { box = box.union(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        func carry(_ pt: CGPoint, in id: String) -> CGPoint {
            guard let (from, to) = circleFrom[id] else { return pt }
            let u = from.radius > 0 ? to.radius / from.radius : 1
            return CGPoint(x: to.center.x + (pt.x - from.center.x) * u, y: to.center.y + (pt.y - from.center.y) * u)
        }
        for p in i.layout.pebbles where i.sessions[p.id] != nil {
            let c = center[p.id] ?? circleFrom[p.id]?.to.center ?? carry(p.center, in: p.parent)
            grow(c, p.diameter)
        }
        for h in i.layout.hollows where h.visible && h.size > 0 {
            let c = hollowById[h.id] ?? h.circle
            grow(c.center, c.radius)
        }
        var groundRectById: [String: CGRect] = [:]
        let moved = circleFrom.values
        for g in i.groundSpecs {
            let pad = MapCompaction.groundPad(g.pad, zoom: z) / z
            var r = CGRect.null
            if !g.hollowIds.isEmpty {
                for hid in g.hollowIds {
                    guard let c = hollowById[hid] ?? i.worldHollowById[hid] else { continue }
                    let rr = c.radius + pad
                    r = r.union(CGRect(x: c.center.x - rr, y: c.center.y - rr, width: 2 * rr, height: 2 * rr))
                }
            } else {
                for fc in g.fallback {
                    let c = moved.first { $0.from == fc }?.to ?? fc
                    let rr = c.radius + pad
                    r = r.union(CGRect(x: c.center.x - rr, y: c.center.y - rr, width: 2 * rr, height: 2 * rr))
                }
            }
            if !r.isNull {
                groundRectById[g.id] = r
                box = box.union(r)
            }
        }
        if i.hasTerritories {
            var projectRects: [String: CGRect] = [:]
            for item in i.topLevelProjects {
                let r: CGRect
                if let gr = groundRectById[item.id] {
                    r = gr
                } else {
                    let c = center[item.id] ?? circleFrom[item.id]?.to.center ?? item.worldCenter
                    r = CGRect(x: c.x - item.diameter / 2, y: c.y - item.diameter / 2, width: item.diameter, height: item.diameter)
                }
                projectRects[item.project] = (projectRects[item.project] ?? .null).union(r)
            }
            let pad = PebbleLayout.chainGap / 2
            for r in projectRects.values where !r.isNull {
                box = box.union(CGRect(x: r.minX - pad, y: r.minY - pad - 30, width: r.width + 2 * pad, height: r.height + 2 * pad + 30))
            }
        }
        return box.isNull ? .zero : box.insetBy(dx: -24, dy: -40)
    }

    /// A point of the map at zoom `from` (in that zoom's compacted world units) carried to zoom
    /// `to` via inverse-distance-weighted (Shepard) interpolation over every hollow and seat
    /// displacement. Exact at every hollow and pebble (zero drift under the cursor), C∞ smooth
    /// across empty space (zero nearest-landmark Voronoi seam jumps or lever-arm amplification),
    /// and computed directly from `MapCompaction.Plan` without building `AgentMapScene` hulls.
    func carry(_ p: CGPoint, from: Double, to: Double) -> CGPoint {
        guard let i = inputs else { return p }
        let za = Self.key(from), zb = Self.key(to)
        if za == zb { return p }
        let pa = i.plan.compact(zoom: za), pb = i.plan.compact(zoom: zb)
        guard pa.count == pb.count else { return p }
        var wx = 0.0, wy = 0.0, wSum = 0.0
        func add(_ a: CGPoint, _ b: CGPoint) -> CGPoint? {
            let dx = p.x - a.x, dy = p.y - a.y
            let d2 = dx * dx + dy * dy
            if d2 < 1e-9 { return b }
            let w = 1.0 / d2
            wx += w * (b.x - a.x)
            wy += w * (b.y - a.y)
            wSum += w
            return nil
        }
        for (ha, hb) in zip(pa, pb) {
            let ca = CGPoint(x: ha.center.x / za, y: ha.center.y / za)
            let cb = CGPoint(x: hb.center.x / zb, y: hb.center.y / zb)
            if let exact = add(ca, cb) { return exact }
            for (sa, sb) in zip(ha.seats, hb.seats) {
                let saPt = CGPoint(x: ca.x + sa.offset.x / za, y: ca.y + sa.offset.y / za)
                let sbPt = CGPoint(x: cb.x + sb.offset.x / zb, y: cb.y + sb.offset.y / zb)
                if let exact = add(saPt, sbPt) { return exact }
            }
        }
        guard wSum > 0 else { return p }
        return CGPoint(x: p.x + wx / wSum, y: p.y + wy / wSum)
    }

    /// Fit for the compacted map: its on-screen size grows with zoom, so the largest zoom whose
    /// compacted bounds fit, by bisection under the world scene's own Fit.
    func fit(in size: CGSize, insets: EdgeInsets) -> AgentMapCamera {
        let world = AgentMapCamera.fit(last?.scene.bounds ?? .zero, in: size, insets: insets)
        guard inputs != nil else { return world }
        let key = "\(size.width)x\(size.height):\(insets.top),\(insets.leading),\(insets.bottom),\(insets.trailing)"
        if let f = fits[key] { return f }
        let w = max(1, size.width - insets.leading - insets.trailing), h = max(1, size.height - insets.top - insets.bottom)
        func fitsBounds(_ b: CGRect, at z: Double) -> Bool { b.width * z <= w + 0.5 && b.height * z <= h + 0.5 }
        var lo = MapCompaction.compactZoom, hi = max(world.zoom, lo)
        if fitsBounds(compactedBounds(at: hi), at: hi) {
            lo = hi
        } else {
            let loBounds = compactedBounds(at: lo)
            if fitsBounds(loBounds, at: lo) {
                for _ in 0..<12 {
                    let mid = (lo + hi) / 2
                    if fitsBounds(compactedBounds(at: mid), at: mid) { lo = mid } else { hi = mid }
                }
            } else {
                // Below `compactZoom` the compacted map only scales, so its Fit is the plain one.
                lo = max(AgentMapCamera.fitFloor, min(w / loBounds.width, h / loBounds.height))
            }
        }
        let f = AgentMapCamera.fit(compacted(lo).bounds, in: size, insets: insets, zoom: lo)
        if fits.count > 16 { fits = [:] }
        fits[key] = f
        return f
    }

    /// Tidy (juancode-l4im.18), only ever from the owner's button: repack the current map and
    /// replace the stored seats. The caller swaps in a fresh cache, which reads them back.
    static func tidy(_ map: AgentMap, store: MapSeatStore) {
        store.replace(mapSeats(PebbleLayout.tidy(AgentMapScene.tree(map).nodes, links: map.layoutLinks).seats))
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
            if scope == MapSeats.numbers { continue }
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

/// A map point carried from one zoom's coordinates to another's: (point, from, to).
typealias MapCarry = (CGPoint, Double, Double) -> CGPoint

/// World → screen: positions scale with zoom; pebbles stop growing past 100%.
struct AgentMapCamera: Equatable {
    var zoom: Double = 1
    /// Where the world origin sits on screen.
    var offset: CGPoint = .zero

    /// Zoom steps by √φ: … 62 · 79 · 100 · 127 · 162 % …, down to about 6%; zooming in has no
    /// design cap (juancode-m3mt.2), only the numeric `ceiling`.
    static let steps: [Double] = (-12...4).map { pow(PebbleLayout.phi, Double($0) / 2) }
    static let floor = steps.first!
    /// shortcut: a numeric guard, not a design cap; a lead pebble is meters wide by here. Raise it if anyone hits it.
    static let ceiling = 1000.0
    /// Fit goes below `floor` if that is what frames the whole map.
    static let fitFloor = 0.01
    /// Session labels from about 125%.
    static let labelZoom = 1.25
    /// "N solo sessions" fades in across 26–32% instead of popping at 30% (T4); it follows the
    /// user's own zoom, so Reduce Motion keeps it.
    static func soloLabelOpacity(_ zoom: Double) -> Double { min(max((zoom - 0.26) / 0.06, 0), 1) }

    func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * zoom + offset.x, y: p.y * zoom + offset.y) }
    func toWorld(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - offset.x) / zoom, y: (p.y - offset.y) / zoom) }
    var pebbleScale: Double { min(zoom, 1) }

    /// `carry` moves a point from one zoom's compacted coordinates into another's
    /// (`AgentMapLayoutCache.carry`), so the point under `anchor` stays under it. A camera Fit
    /// put below `floor` may stay there.
    mutating func setZoom(_ z: Double, around anchor: CGPoint, carry: MapCarry = { p, _, _ in p }) {
        let next = min(max(z, min(Self.floor, zoom)), Self.ceiling)
        let w = carry(toWorld(anchor), zoom, next)
        zoom = next
        offset = CGPoint(x: anchor.x - w.x * next, y: anchor.y - w.y * next)
    }

    /// `zoom` fixes the zoom instead of solving for it, and only centres `bounds`.
    static func fit(_ bounds: CGRect, in size: CGSize, insets: EdgeInsets, zoom: Double? = nil) -> AgentMapCamera {
        let w = max(1, size.width - insets.leading - insets.trailing)
        let h = max(1, size.height - insets.top - insets.bottom)
        guard bounds.width > 0, bounds.height > 0 else {
            return AgentMapCamera(zoom: 1, offset: CGPoint(x: insets.leading + w / 2, y: insets.top + h / 2))
        }
        let z = zoom ?? min(max(min(w / bounds.width, h / bounds.height), fitFloor), 1)
        return AgentMapCamera(zoom: z, offset: CGPoint(x: insets.leading + w / 2 - bounds.midX * z,
                                                       y: insets.top + h / 2 - bounds.midY * z))
    }
}

// MARK: - View

extension AgentMapCamera {
    /// The same zoom with `world` at the centre of a view of `size`.
    /// One √φ zoom step in or out around the view's centre; nil past `floor` or `ceiling`.
    func stepped(_ up: Bool, in size: CGSize, carry: MapCarry = { p, _, _ in p }) -> AgentMapCamera? {
        let z = up ? Self.steps.first { $0 > zoom * 1.001 } ?? zoom * PebbleLayout.phi.squareRoot()
            : Self.steps.last { $0 < zoom / 1.001 }
        guard let z, z <= Self.ceiling else { return nil }
        var next = self
        next.setZoom(z, around: CGPoint(x: size.width / 2, y: size.height / 2), carry: carry)
        return next
    }

    func centred(on world: CGPoint, in size: CGSize) -> AgentMapCamera {
        AgentMapCamera(zoom: zoom, offset: CGPoint(x: size.width / 2 - world.x * zoom, y: size.height / 2 - world.y * zoom))
    }
}

struct AgentMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cache = AgentMapLayoutCache()
    /// One-shot transitions: settle, cross-fade, shrink to shell (AgentMapMotion.swift).
    @State private var motion = PebbleMotion()
    /// Bumped when the last transition ends, so the timeline pauses again.
    @State private var motionTick = 0
    @State private var camera: AgentMapCamera?
    /// The camera easing toward `camera` after a travel (AgentMapMotion.swift).
    @State private var flight: CameraFlight?
    /// What the last body built, read by gestures and by the parts' actions when they fire. Not
    /// observed: writing it redraws nothing (juancode-m3mt.17).
    private final class Latest {
        var size: CGSize = .zero
        var frame: Frame?
    }
    @State private var dragStart: CGPoint?
    @State private var pinchStart: AgentMapCamera?
    @State private var panZoom = ChainGraphPanZoom()
    @State private var latest = Latest()
    // Selection and navigation (juancode-l4im.6). None of it moves a pebble.
    @State private var selected: String?
    @State private var hovered: String?
    /// The truncated label under the pointer, shown in full (juancode-l4im.48).
    @State private var hoveredLabel: MapTruncatedLabels.Label?
    /// The chain under the pointer, for the right-click menu (juancode-l4im.58).
    @State private var hoveredChain: String?
    /// A pebble's Hand Off… / Delete… awaiting the same confirmation the sidebar asks.
    @State private var handingOff: MapSession?
    @State private var deleting: SessionMeta?
    @State private var truncatedLabels = MapTruncatedLabels()
    /// Where the shelf chips were last drawn, for the tap.
    @State private var shelfRects = MapShelfRects()
    /// Finished-work shelves the owner opened: their sessions are back in their seats.
    @State private var expandedShelves: Set<MapShelf.Host> = []
    /// The hovered (else selected) session's latest tool, from one bounded read (juancode-l4im.23).
    /// A state picked in the tally: the others fade to 32%, except Needs you.
    @State private var spotlight: MapState?
    /// The camera before a request chip or the sidebar travelled to a session; Esc goes back.
    @State private var travelledFrom: AgentMapCamera?
    /// The focus lens (juancode-tsoj.5): a chain, origin or project; everything outside it dims,
    /// Esc undoes it. Kept on the model so the sidebar outlines the same scope.
    private var focusScope: MapFocusScope? {
        get { model.agentMapFocusScope }
        nonmutating set { model.agentMapFocusScope = newValue }
    }
    /// A chain tab or territory pill under the pointer, previewed at half strength.
    @State private var hoverScope: MapFocusScope?
    /// An origin pill under the pointer, likewise.
    @State private var hoverPill: MapFocusScope?
    /// When the selection and the focus last changed, for their eases (juancode-l4im.59).
    @State private var selectionStamp: (id: String?, at: Date) = (nil, .distantPast)
    @State private var focusStamp: (scope: MapFocusScope?, from: MapFocusScope?, at: Date) = (nil, nil, .distantPast)
    /// The hollow whose History panel is open ("" for the origin), nil when closed (juancode-l4im.8).
    @State private var historyHollow: String?
    @FocusState private var focused: Bool
    @State private var panelWidth = AgentMapPanelWidth.work
    /// The open session panel's tab, for `sessionTabOf` only, so a resumed session gets its own back.
    @State private var sessionTab = AgentMapSessionPanel.Tab.terminal
    @State private var sessionTabOf: String?
    /// Sessions tucked to the map's edge by a canvas click (AgentMapTuckedHandle.swift).
    @State private var tucks = AgentMapTucks()
    /// The width the owner dragged the session panel to (Work at that size), 0 for none (juancode-l4im.37).
    @AppStorage("agentMap.sessionPanel.width") private var panelFreeWidth = 0.0
    /// The link key strip (juancode-l4im.38); L toggles it.
    @AppStorage("agentMap.linkKey") private var linkKey = true
    /// Purple Assistant origin pills and dotted tether threads on the canvas.
    @AppStorage("agentMap.originTethers.v2") private var showOriginTethers = false
    /// Follow the repo of the session selected in the sidebar.
    @AppStorage("agentMap.followSidebar") private var followSidebarProject = false
    // The right panel's open tab (juancode-l4im.41): it takes the session panel's place.
    @State private var panel: MapPanelTab?
    // The PRs panel (juancode-l4im.9).
    @AppStorage("agentMap.prsPanel.width") private var prsWidth = AgentMapPanelWidth.peekWidth
    @State private var prScope: MapPrScope?
    @State private var selectedPr: String?
    // The Assistant (juancode-l4im.11): also in the session panel's place, at its snap widths.
    /// The Assistant panel's dragged width; it opens at 521.
    @State private var assistantWidth = AgentMapPanelWidth.peekWidth
    @State private var assistantScope: MapAssistantScope?
    // The top bar's Find (juancode-l4im.26) and the design the Designs button reopens.
    @State private var lastDesign: ShownDesignFrame?
    /// A pebble or chain asked for (Needs you, Find, the sidebar) that the project filter hides:
    /// the map says so and offers Reveal (juancode-l4im.27).
    @State private var hiddenAsk: HiddenAsk?
    // The Designs tab (juancode-l4im.42): its scope chip and the chat pin shared with the canvas.
    @State private var designsAll: Bool?
    @State private var designPin: String?
    // The Tickets tab (juancode-l4im.45): its scope, the picked ticket and the pebbles on it.
    @State private var ticketScope: MapTicketScope?
    @State private var pickedTicket: String?
    @State private var ticketFocus: Set<String>?
    // In-place question card drafts and measured height (reconciled by question ID).
    @State private var questionStore = AgentMapQuestionStore()
    @State private var questionCardSize = CGSize(width: 360, height: 320)
    // Last settled panel state + active settle window so an animated resize of an already-open
    // session panel holds PTY resize until the slide finishes.
    @State private var settledPanelMotion: AgentMapPanelMotion?
    @State private var panelResizeSettling = false
    /// Live pebbles' latest tools for the LIVE NOW strip and the on-map cues (AgentMapLiveActivity.swift).
    @State private var live = AgentMapLiveActions()
    @AppStorage("agentMap.liveOnly") private var liveOnly = false

    /// Under the top bar and the LIVE NOW strip.
    nonisolated private static let barsHeight = 52 + AgentMapLiveStrip.height
    private static let insets = EdgeInsets(top: barsHeight + 4, leading: 24, bottom: 64, trailing: 24)

    /// Where a pebble counts as on screen: below the header, above the bottom controls.
    nonisolated fileprivate static func viewport(_ size: CGSize) -> CGRect {
        CGRect(x: 12, y: barsHeight, width: max(0, size.width - 24), height: max(0, size.height - barsHeight - 56))
    }

    /// One render's worth of map: what every helper below reads.
    private struct Frame {
        var map: AgentMap
        /// The map as the sidebar's project filter shows it, for the header and the tally (juancode-l4im.52).
        var shown: AgentMap
        /// Compacted for `cam.zoom` (`AgentMapLayoutCache.compacted`): what is drawn and hit.
        var scene: AgentMapScene
        /// The scene in world geometry: seat motion's.
        var world: AgentMapScene
        var nav: MapNavigation
        var byId: [String: AgentMapScene.Pebble]
        var cam: AgentMapCamera
        var size: CGSize
        /// Each pebble's project while the map shows several (juancode-l4im.60).
        var attribution: [String: String] = [:]
        /// Top-level project & origin groups for accurate picker/header counts.
        var groups: [MapProjects.Group] = []
        /// What the focus lens lights (else the hovered preview's), juancode-tsoj.5.
        var lens: MapFocusResolution?

        func onScreen(_ id: String) -> Bool {
            byId[id].map { AgentMapView.viewport(size).contains(cam.toScreen($0.center)) } ?? false
        }
        func screen(_ id: String) -> (center: CGPoint, radius: Double)? {
            byId[id].map { (cam.toScreen($0.center), $0.screenDiameter(cam) / 2) }
        }
    }

    var body: some View {
        let _ = PerfMonitor.record(.mapBody)
        let store = model.mapStore
        let map = store.map
        let project = model.agentMapProject
        let origin = model.agentMapOrigin
        let groups = store.groups
        let shown = MapProjects.showing(map, groups: groups, project: project, origin: origin)
        // Whose project each pebble is (juancode-l4im.60), only on All projects: a filter already says it.
        let attribution = project == nil ? MapProjects.attribution(groups) : [:]
        let filtering = project != nil || origin != nil || liveOnly
        let states = liveOnly ? Dictionary(map.sessions.map { ($0.id, $0.status.state) }, uniquingKeysWith: { a, _ in a }) : [:]
        let world = cache.scene(for: map, store: model.mapSeats,
                                keep: filtering ? { groups[$0].matches(project: project, origin: origin)
                                    && (!liveOnly || MapLiveCue.keeps(groups[$0].sessions, states: states)) } : nil,
                                attribution: attribution, groups: groups,
                                expanded: expandedShelves, onMap: selected.map { [$0] } ?? [], animate: !reduceMotion)
        let nav = store.nav
        let sessionById = Dictionary(world.pebbles.map { ($0.session.id, $0.session) }, uniquingKeysWith: { a, _ in a })
        let focusLens = focusScope.map { $0.resolve(in: shown, groups: groups) }
        let lens = focusLens ?? (hoverPill ?? hoverScope).map { $0.resolve(in: shown, groups: groups) }
        GeometryReader { outer in
            // One right panel (juancode-l4im.41): a tab, else the session panel (juancode-l4im.7)
            // on selection. An open design keeps its Designs tab beside it (juancode-l4im.46).
            // PRs and Tickets open beside the session panel, pushing it left (juancode-l4im.61).
            let design = model.designs.shown
            let tab = panel ?? (design != nil ? .designs : nil)
            let beside = tab == .prs || tab == .tickets
            let pebble = tab != nil && !beside ? nil : selected.flatMap { sessionById[$0] }
            let total = outer.size.width
            let tw: Double = switch tab {
            case .assistant: min(max(assistantWidth, min(AgentMapPanelWidth.peekWidth, total)), total)
            case .prs: AgentMapPanelWidth.prsWidth(prsWidth, in: total, besideSession: pebble != nil)
            case .some: min(AgentMapPanelWidth.peekWidth, total)
            case nil: 0
            }
            // What the session panel may take: the whole window, or what the side panel leaves.
            let room = total - tw
            let sw = pebble == nil ? 0 : tab == nil ? panelWidth.width(in: total, free: panelFreeWidth)
                : panelWidth.width(in: total, free: panelFreeWidth, beside: tw)
            let pw = tw + sw
            // Only a picked PR is read here (its chip and watch link are on the map); the PRs
            // panel lists the rest in its own part, so a PRs refresh leaves the canvas alone.
            let selectedPrRow = selectedPr.flatMap { id in prRows(scene: world, nav: nav).first { $0.id == id } }
            let watch = selectedPrRow.flatMap { r in
                r.watcher.flatMap { w in r.tracked.map { (session: w, prKey: $0.id) } }
            }
            let mapSize = CGSize(width: max(0, total - pw), height: outer.size.height)
            let cam = camera ?? cache.fit(in: mapSize, insets: Self.insets)
            let scene = cache.compacted(cam.zoom)
            let byId = Dictionary(scene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
            let f = Frame(map: map, shown: shown, scene: scene, world: world, nav: nav, byId: byId,
                          cam: cam, size: mapSize,
                          attribution: attribution, groups: groups, lens: lens)
            let _ = { latest.size = mapSize; latest.frame = f }()
            // Under the top bar, which spans the map and the panel as in every frame.
            let top: CGFloat = pw < total ? 52 : 0
            let panelMotion = AgentMapPanelMotion(sessionOpen: pebble != nil, tab: tab, panelWidth: panelWidth,
                                                  tucked: tucks.ids)
            let panelAnimation = AgentMapPanelMotion.animation(reduceMotion: reduceMotion)
            let panelResizing = !reduceMotion && panelMotion.sessionOpen
                && (panelResizeSettling || panelMotion.defersTerminalResize(from: settledPanelMotion, reduceMotion: reduceMotion))
            let panelHeight = max(0, outer.size.height - top)
            ZStack(alignment: .topTrailing) {
                if pw < total {
                    ZStack {
                        overlays(f, selectedPrRow: selectedPrRow, covered: design != nil,
                                 canvas(f, watch: watch, covered: design != nil).focusable().focused($focused).focusEffectDisabled()
                            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return, .delete, .tab, Self.backTab,
                                               "=", "+", "-", "0", "l"]) {
                                key($0, f)
                            })
                        // A design takes over the canvas (juancode-l4im.10); the map stays mounted beneath.
                        if let design {
                            DesignFrameViewer(shown: design, pin: $designPin, inspectorShown: false)
                                .id(design.path)
                                .padding(.top, top)
                        }
                    }
                    .frame(width: mapSize.width, height: outer.size.height)
                    .clipped()
                    .frame(width: outer.size.width, height: outer.size.height, alignment: .topLeading)
                    .transition(.opacity)
                    .zIndex(0)
                }
                if let pebble, sw > 0 {
                    // Focus has no map; its minimap is the only part of the panel that follows the camera.
                    let focusCamera: AgentMapCamera?? = panelWidth == .focus ? .some(camera) : nil
                    MapPartHost(key: SessionPanelKey(session: pebble, map: map, width: panelWidth,
                                                     tab: sessionTabOf == pebble.id ? sessionTab : .terminal,
                                                     total: total, height: panelHeight, deferResize: panelResizing,
                                                     focusCamera: focusCamera)) {
                        sessionPanel(pebble, total: total, height: panelHeight, deferResize: panelResizing)
                    }
                    .equatable()
                    .id(pebble.id)
                    .transition(.identity)
                        .frame(width: sw, height: panelHeight)
                        .overlay(alignment: .leading) {
                            DragResizeHandle(axis: .vertical,
                                             value: Binding(get: { sw }, set: { w in
                                                 let landed = AgentMapPanelWidth.settle(w, in: room)
                                                 if let free = landed.free { panelFreeWidth = free }
                                                 else if landed.mode == .work { panelFreeWidth = 0 }
                                                 panelWidth = landed.mode
                                             }),
                                             min: min(AgentMapPanelWidth.minFree, room), max: room, previewOnly: true)
                                .offset(x: -7)
                        }
                        .padding(.top, top)
                        .offset(x: -tw)
                        .transition(.move(edge: .trailing))
                        .zIndex(1)
                }
                if let tab {
                    MapPartHost(key: RightPanelKey(tab: tab, map: map, groups: groups, selected: selected,
                                                   prScope: prScope, selectedPr: selectedPr, assistantScope: assistantScope,
                                                   designsAll: designsAll, designPin: designPin,
                                                   ticketScope: ticketScope, pickedTicket: pickedTicket)) {
                        rightPanel(tab)
                    }
                    .equatable()
                        .frame(width: tw, height: panelHeight)
                        .clipped()
                        .overlay(alignment: .leading) {
                            if tab == .assistant {
                                DragResizeHandle(axis: .vertical,
                                                 value: Binding(get: { tw }, set: { assistantWidth = $0 }),
                                                 min: min(AgentMapPanelWidth.peekWidth, total), max: total, previewOnly: true)
                                    .offset(x: -7)
                            } else if tab == .prs {
                                let bounds = AgentMapPanelWidth.prsWidthBounds(in: total, besideSession: pebble != nil)
                                DragResizeHandle(axis: .vertical,
                                                 value: Binding(get: { tw }, set: { prsWidth = $0 }),
                                                 min: bounds.lowerBound, max: bounds.upperBound, previewOnly: true)
                                    .offset(x: -7)
                            }
                        }
                        .padding(.top, top)
                        .transition(.move(edge: .trailing))
                        .zIndex(2)
                }
                let tucked = tucks.ids.compactMap { byId[$0]?.session }
                if !tucked.isEmpty, pebble == nil, pw < total {
                    // On the map's trailing edge, which is an open side panel's leading seam.
                    AgentMapTuckedHandle(sessions: tucked,
                                         pullWidth: panelWidth.width(in: room, free: panelFreeWidth),
                                         tool: actionLabel, resume: { resume($0) }, dismiss: { tucks.close($0) },
                                         hover: { hovered = $0 })
                        .frame(maxHeight: .infinity, alignment: .center)
                        .padding(.top, top)
                        .offset(x: -tw)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .zIndex(2.5)
                }
                if pw < total {
                    let hk = headerKey(f, tab: tab)
                    MapPartHost(key: hk) { header(hk) }
                        .equatable()
                        .frame(maxWidth: .infinity)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(3)
                }
            }
            .frame(width: outer.size.width, height: outer.size.height, alignment: .topTrailing)
            .background(AgentMapStyle.canvas)
            .clipped()
            .animation(panelAnimation, value: panelMotion)
            .task(id: panelMotion) {
                let shouldDefer = panelResizeSettling
                    || panelMotion.defersTerminalResize(from: settledPanelMotion, reduceMotion: reduceMotion)
                if shouldDefer && panelMotion.sessionOpen && !reduceMotion {
                    panelResizeSettling = true
                    LayoutTransitionGate.shared.begin(for: .milliseconds(AgentMapPanelMotion.gateDurationMs))
                    await Nap.ms(AgentMapPanelMotion.settleDelayMs)
                    guard !Task.isCancelled else { return }
                }
                settledPanelMotion = panelMotion
                panelResizeSettling = false
            }
            // An auto-fitted view eases to its new fit when the layout changes (juancode-m3mt.9).
            .onChange(of: camera == nil ? CameraFlight.AutoFit(camera: cam, size: mapSize) : nil) { old, new in
                let now = Date()
                if let next = CameraFlight.fitFlight(from: old, to: new, active: flight, at: now, animate: !reduceMotion,
                                                     landing: cache.tweenEnd(after: now)) {
                    flight = next
                }
            }
            // The map keeps its zoom and position as the panel opens, snaps or closes:
            // a fitted view is pinned at the width it had; if opening/widening a panel covers
            // the selected pebble, ease it back into the visible map area.
            .onChange(of: pw) { old, new in
                var baseCam = camera
                if baseCam == nil, old < total {
                    baseCam = cache.fit(in: CGSize(width: total - old, height: outer.size.height), insets: Self.insets)
                    camera = baseCam
                }
                let newSize = CGSize(width: max(0, total - new), height: outer.size.height)
                let currentTarget = baseCam ?? cache.fit(in: newSize, insets: Self.insets)
                guard new > old, new < total, let s = selected,
                      let p = cache.compacted(currentTarget.zoom).pebbles.first(where: { $0.session.id == s }) else { return }
                if !Self.viewport(newSize).contains(currentTarget.toScreen(p.center)) {
                    fly(to: currentTarget.centred(on: p.center, in: newSize), from: currentTarget, in: newSize,
                        duration: AgentMapPanelMotion.duration, curve: .panelEaseOut)
                }
            }
            // Esc steps back: from a travelled-to request to the old view, then off the
            // selection, then off the map.
            .onExitCommand {
                if historyHollow != nil {
                    historyHollow = nil
                } else if let back = travelledFrom {
                    fly(to: back, from: f.cam, in: f.size)
                    travelledFrom = nil
                    focusScope = nil
                } else if focusScope != nil {
                    focusScope = nil
                } else if ticketFocus != nil {
                    ticketFocus = nil
                    pickedTicket = nil
                } else if selectedPr != nil {
                    selectedPr = nil
                } else if panel != nil {
                    closePanel()
                } else if selected != nil {
                    tuckSelected()
                } else {
                    model.showingAgentMap = false
                }
            }
        }
        .onChange(of: selected == nil) { _, closed in if closed { panelWidth = .work } }
        // Archived or removed sessions leave the edge.
        .onChange(of: Set(nav.titles.keys)) { _, ids in tucks.reconcile(liveIds: ids) }
        // The sidebar's Needs you row highlights with its pebble (juancode-l4im.15).
        .onChange(of: selected) { _, id in
            selectionStamp = (id, Date())
            // An open session is off the edge, however it was opened.
            if let id { tucks.close(id) }
        }
        .onChange(of: focusScope) { old, scope in focusStamp = (scope, old, Date()) }
        // The sidebar outlines the chains the lens lights, not a hover preview.
        .onChange(of: focusLens?.chains, initial: true) { _, chains in
            model.agentMapFocusChains = chains ?? []
        }
        .onChange(of: selected, initial: true) { _, id in
            let pebble = id.flatMap { id in model.agentMap.sessions.first { $0.id == id } }
            model.agentMapSelection = pebble.map { Set([$0.id] + $0.predecessors) } ?? []
        }
        .onDisappear { model.agentMapSelection = [] }
        // A hovered or selected session's tool comes from the pushed rows; one bounded read
        // only when nothing was pushed for it (or the core does not push).
        .task(id: actionKey) { await readAction(actionKey) }
        // The daemon's tool-row pushes, for as long as the map is up (juancode-m3mt.21).
        .task {
            live.reset()
            let (stream, feed) = AsyncStream.makeStream(of: (String, [MapCurrentAction.Record]).self)
            let stop = model.core.subscribeToolRecords { feed.yield(($0, $1)) }
            for await (id, rows) in stream { live.apply(id, rows) }
            stop()
        }
        // A design takes over the canvas (juancode-l4im.10): its scrolls must not pan the map beneath.
        .onChange(of: model.designs.shown == nil) { _, closed in if closed { focused = true } else { panZoom.pointer = nil } }
        .onChange(of: model.designs.shown) { _, d in if let d { lastDesign = d } }
        // Model reads that only panels and drafts need, in a part of their own: a new question,
        // a sidebar pick or a design project change never re-runs the map (juancode-m3mt.17).
        .background { MapPartHost(key: followSidebarProject) { watchers }.equatable() }
        .environment(\.colorScheme, .dark)
    }

    private var watchers: some View {
        Color.clear
            .onChange(of: model.agentMapSidebarProject) { _, next in
                if followSidebarProject, let next { model.agentMapProject = next }
            }
            .onChange(of: followSidebarProject) { _, on in
                if on, let next = model.agentMapSidebarProject { model.agentMapProject = next }
            }
            .onChange(of: AgentMapQuestion.openIds(handoffs: model.assistantQuestions, proseQuestions: model.proseQuestions),
                      initial: true) { _, ids in
                questionStore.reconcile(openIds: ids)
            }
            // A PR review opened from the PRs panel covers the map; closing it hands the keyboard back.
            .onChange(of: model.showingDiffReview) { _, on in if !on { focused = true } }
            // Keep design listings and SSE events active while the map is open so new/updated
            // .fig docs light up the top-bar Designs badge without opening Designs first.
            .task(id: model.designProjects) { await model.designs.poll(projects: model.designProjects) }
    }

    /// Everything the right panel takes from the map's state; what it lists it reads itself.
    private struct RightPanelKey: Equatable, Sendable {
        var tab: MapPanelTab
        var map: AgentMap
        var groups: [MapProjects.Group]
        var selected: String?
        var prScope: MapPrScope?
        var selectedPr: String?
        var assistantScope: MapAssistantScope?
        var designsAll: Bool?
        var designPin: String?
        var ticketScope: MapTicketScope?
        var pickedTicket: String?
    }

    /// Everything the session panel takes from the map's state; the camera only in Focus, for its minimap.
    private struct SessionPanelKey: Equatable, Sendable {
        var session: MapSession
        var map: AgentMap
        var width: AgentMapPanelWidth
        var tab: AgentMapSessionPanel.Tab
        var total: Double
        var height: Double
        var deferResize: Bool
        var focusCamera: AgentMapCamera??
    }

    /// The queue the rail's PRs panel shows, each row placed on the map through its watch link.
    private func prRows(scene: AgentMapScene, nav: MapNavigation) -> [MapPrRow] {
        let watchers = Dictionary(scene.links.compactMap { l -> (String, String)? in
            guard case let .prWatch(key, _) = l.kind else { return nil }
            return (key, l.from)
        }, uniquingKeysWith: { a, _ in a })
        let decisions = model.viewerPrDecisionIDs
        func place(_ r: ViewerPr, cwd: String?, tracked t: TrackedPr?, needsYou: Bool) -> MapPrRow {
            let w = t.flatMap { watchers[$0.id] }
            return MapPrRow(row: r, cwd: cwd, tracked: t, watcher: w,
                            watcherTitle: w.flatMap { nav.titles[$0] }
                                ?? t.flatMap { t in model.sessions.first { $0.id == t.sessionId }?.title },
                            chains: w.flatMap { nav.chains[$0] } ?? [], needsYou: needsYou)
        }
        var rows = model.viewerPrs.rows.map { r in
            let cwd = model.folder(forRepo: r.repo)
            return place(r, cwd: cwd, tracked: cwd.flatMap { model.trackedPr(cwd: $0, number: r.pr.number) },
                         needsYou: decisions.contains(r.id))
        }
        // Watched PRs outside the viewer queue (someone else's PR an agent watches) get a row too (juancode-l4im.22).
        var seen = Set(rows.map { $0.id.lowercased() })
        for t in model.trackedList {
            let r = t.asViewerPr
            guard seen.insert(r.id.lowercased()).inserted else { continue }
            rows.append(place(r, cwd: t.cwd, tracked: t,
                              needsYou: t.state == .needsDecision || model.activity(t.sessionId) == .waitingInput))
        }
        return rows
    }

    /// The open tab of the right panel (juancode-l4im.41).
    @ViewBuilder private func rightPanel(_ tab: MapPanelTab) -> some View {
        let _ = PerfMonitor.record(.mapRightPanel)
        let f = current
        switch tab {
        case .prs: prsPanel(prRows(scene: f.world, nav: f.nav), nav: f.nav)
        case .assistant: assistantPanel(f)
        case .designs: designsPanel(f)
        case .tickets: ticketsPanel(f)
        }
    }

    /// The frame the last body built. The parts' actions read it when they fire: an equal key
    /// keeps their old closures, and the camera has moved since (juancode-m3mt.17).
    private var current: Frame { latest.frame! }

    private func tabs(_ active: MapPanelTab) -> AgentMapPanelTabs {
        AgentMapPanelTabs(active: active, prs: model.viewerPrs.rows.count, unseenDesigns: model.designs.unseenCount, pick: { t in
            panel = t
            // Designs reopens the last design over the map; the other tabs sit beside an open one.
            if t == .designs, model.designs.shown == nil, let lastDesign { model.designs.shown = lastDesign }
        }, close: closePanel)
    }

    /// Closing the panel closes an open design with it: back to the map as it was left.
    private func closePanel() {
        if panel == .prs { selectedPr = nil } // one click closes the PR pick with its panel
        panel = nil
        model.designs.shown = nil
        focused = true
    }

    /// The Designs tab (juancode-l4im.42): Show on map leaves the design and travels to the editor.
    private func designsPanel(_ f: Frame) -> some View {
        var onMap: [String: (title: String, chain: String?)] = [:]
        for s in f.map.sessions {
            for id in [s.id] + s.predecessors { onMap[id] = (s.title, f.nav.chains[s.id]?.last) }
        }
        return AgentMapDesignsPanel(
            tabs: tabs(.designs), onMap: onMap, allProjects: $designsAll, pin: $designPin,
            showOnMap: { id in
                let f = current
                let pebble = f.map.sessions.first { $0.id == id || $0.predecessors.contains(id) }?.id ?? id
                closePanel()
                travel(pebble, f)
            })
    }

    /// The Tickets tab (juancode-l4im.45): the selection's chain epic, else the filtered project
    /// or the map's projects.
    private func ticketsPanel(_ f: Frame) -> some View {
        let epic = selected.flatMap { model.chain(of: .session, ref: $0)?.epic }
        var counts: [String: Int] = [:]
        let metas = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for s in f.map.sessions {
            if let meta = metas[s.id] { counts[model.repoRoot(forSession: meta), default: 0] += 1 }
        }
        // The sidebar's project filter (juancode-l4im.27) narrows it to that project.
        let projects = model.agentMapProject.map { [$0] } ?? counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
        return AgentMapTicketsPanel(
            tabs: tabs(.tickets), map: f.map, epic: epic, projects: projects,
            scope: $ticketScope, picked: $pickedTicket,
            pick: { ids in
                let f = current
                let on = ids.filter { f.byId[$0] != nil }
                ticketFocus = on.isEmpty ? nil : Set(on)
                if let first = on.first { travel(first, f) }
            })
    }

    /// The PRs panel (juancode-l4im.9): Review opens the existing diff review over the map,
    /// which stays mounted underneath, so closing it lands here with the PR still selected.
    private func prsPanel(_ rows: [MapPrRow], nav: MapNavigation) -> some View {
        let chain = selected.flatMap { nav.chains[$0]?.first }
        let fallback: MapPrScope = chain.map { .chain($0) } ?? .onMap
        return AgentMapPrsPanel(
            rows: rows, chain: chain,
            scope: Binding(get: {
                // A chain scope outlives its selection only while that chain is still the selected one.
                if case let .chain(c) = prScope, c != chain { return fallback }
                return prScope ?? fallback
            }, set: { prScope = $0 }),
            selectedPr: $selectedPr,
            fetchedAt: model.viewerPrsFetchedAt,
            review: { r in
                selectedPr = r.id
                if let cwd = r.cwd {
                    // The watcher is the recipient; the review's agent picker can still change it.
                    if let t = r.tracked {
                        model.diffReview.chooseAgent(t.sessionId, for: DiffReviewModel.prReviewId(cwd: cwd, number: r.pr.number))
                    }
                    model.openPrDiffReview(r.pr, cwd: cwd)
                } else if let address = PrAddress(parsing: r.pr.url) {
                    Task { _ = await model.reviewPr(at: address) }
                }
            },
            openTerminal: { r in
                selectedPr = r.id
                if let w = r.watcher, current.byId[w] != nil {
                    openTerminal(w)
                } else if let t = r.tracked {
                    model.openTrackingSession(t)
                }
            },
            showOnMap: { r in
                selectedPr = r.id
                let f = current
                guard let w = r.watcher, let p = f.byId[w] else { return }
                fly(to: f.cam.centred(on: p.center, in: f.size), from: f.cam, in: f.size)
                focused = true
            },
            track: { text in
                guard let address = PrAddress(parsing: text) else {
                    return "Paste a GitHub PR URL: https://github.com/owner/repo/pull/123"
                }
                return await model.trackPr(at: address)
            },
            tabs: tabs(.prs))
            // Floored to one search a minute inside `refreshViewerPrs`.
            .onAppear { model.refreshViewerPrs() }
    }

    /// The Assistant panel (juancode-l4im.11): the scope follows the selection unless a chip
    /// the selection still offers was picked.
    private func assistantPanel(_ f: Frame) -> some View {
        let nav = f.nav
        let chips = AgentMapAssistantPanel.chips(selected: selected, nav: nav)
        let scope = assistantScope.flatMap { s in chips.contains { $0.scope == s } ? s : nil } ?? chips[0].scope
        return AgentMapAssistantPanel(
            chips: chips,
            scope: Binding(get: { scope }, set: { assistantScope = $0 }),
            hooks: AssistantMapHooks(
                scopeNote: AgentMapAssistantPanel.note(scope, nav: nav),
                sessions: nav.titles.map { (id: $0.key, title: $0.value) },
                select: { id in
                    let f = current
                    guard let p = f.byId[id] else { return }
                    selected = id
                    if f.size.width > 0 { fly(to: f.cam.centred(on: p.center, in: f.size), from: f.cam, in: f.size) }
                }),
            tabs: tabs(.assistant),
            map: f.map, groups: f.groups, nav: nav,
            questions: $questionStore,
            openTerminal: { openTerminal($0) })
    }

    /// The selected session in the side panel (juancode-l4im.7).
    private func sessionPanel(_ s: MapSession, total: Double, height: Double, deferResize: Bool) -> some View {
        PerfMonitor.record(.mapSessionPanel)
        let f = current, nav = f.nav, scene = f.world, byId = f.byId
        let parent = nav.dispatcher(of: s.id)
        let siblings = (nav.children[parent ?? ""] ?? [s.id]).compactMap { byId[$0]?.session }
        // Focus has no map; its minimap stands for the map as Work shows it.
        let mapSize = CGSize(width: total - AgentMapPanelWidth.work.width(in: total), height: height)
        let cam = camera ?? cache.fit(in: mapSize, insets: Self.insets)
        return AgentMapSessionPanel(
            session: s, crumb: nav.crumb(s.id), dispatcher: parent, unchained: parent == nil && nav.chains[s.id] == nil,
            siblings: siblings,
            siblingsTitle: "\(parent.flatMap { nav.titles[$0] } ?? "Unchained") · \(siblings.count)",
            width: $panelWidth,
            tab: Binding(get: { sessionTabOf == s.id ? sessionTab : .terminal },
                         set: { sessionTab = $0; sessionTabOf = s.id }),
            minimap: panelWidth == .focus && !scene.pebbles.isEmpty
                ? AnyView(minimap(cache.compacted(cam.zoom), cam: cam, size: mapSize))
                : nil,
            select: { selected = $0 },
            backToMap: {
                focused = true
            },
            tuck: tuckSelected,
            close: { selected = nil },
            deferResize: deferResize)
    }

    /// Travel to a request: remember the view to come back to, centre it, select it.
    private func travel(_ id: String, _ f: Frame) {
        guard let p = f.byId[id] else {
            // On a folded shelf: open it, and travel once the next frame has it in its seat.
            if let chip = f.scene.shelfChips.first(where: { !$0.expanded && $0.sessions.contains { $0.id == id } }) {
                expandedShelves.formUnion(chip.hosts)
                model.agentMapFocusRequest = id
                return
            }
            noteHidden(id, title: f.nav.titles[id])
            return
        }
        if model.designs.shown != nil {
            model.designs.shown = nil
            if panel == .designs { panel = nil }
        }
        if panel == .assistant { panel = nil } // the session replaces the Assistant (juancode-m3mt.8)
        if panelWidth == .focus { panelWidth = .work }
        if travelledFrom == nil { travelledFrom = f.cam }
        if f.size.width > 0 {
            var next = f.cam
            next.zoom = max(next.zoom, 1)
            // From 100% the map is its world geometry, not this zoom's compacted one.
            let at = next.zoom == f.cam.zoom ? p.center : f.world.pebbles.first { $0.session.id == id }?.center ?? p.center
            fly(to: next.centred(on: at, in: f.size), from: f.cam, in: f.size)
        }
        selected = id
        focused = true
    }

    /// Keyboard walks keep the selection in view; a click is already in view.
    /// The session panel at work width on `id`'s terminal, in place of the PRs panel.
    private func openTerminal(_ id: String) {
        panel = nil
        model.designs.shown = nil
        selected = id
        panelWidth = .work
    }

    /// Slides the open session panel to the map's edge, remembering its tab and width.
    /// Only the panel goes: the session, its pty and its terminal surface keep running.
    private func tuckSelected() {
        guard let s = selected else { return }
        tucks.tuck(s, panel: AgentMapTuckedPanel(tab: sessionTabOf == s ? sessionTab : .terminal, width: panelWidth))
        selected = nil
        focused = true
    }

    /// Reopens a tucked session as it was left; an open session panel takes its place on the edge.
    private func resume(_ id: String) {
        guard let remembered = tucks.resume(id) else { return }
        if selected != nil, selected != id { tuckSelected() }
        // The Assistant and Designs take the session panel's place; make room for it.
        if panel == .assistant || panel == .designs || (panel == nil && model.designs.shown != nil) { closePanel() }
        selected = id
        panelWidth = remembered.width
        sessionTab = remembered.tab
        sessionTabOf = id
        hovered = nil
    }

    private func select(_ id: String?, _ f: Frame) {
        selected = id
        if let id, !f.onScreen(id), let p = f.byId[id] {
            fly(to: f.cam.centred(on: p.center, in: f.size), from: f.cam, in: f.size)
        }
    }

    /// The camera currently drawn on screen (including any active flight).
    private func activeCamera(at now: Date, target: AgentMapCamera, in size: CGSize) -> AgentMapCamera {
        guard !reduceMotion, let flight, flight.end > now else { return target }
        return flight.camera(at: now, to: target, in: size)
    }

    /// Moves the camera with a smooth cubic ease-out flight starting from the current on-screen
    /// camera (even mid-flight), or at once under Reduce Motion. Pan and pinch stay direct.
    private func fly(to next: AgentMapCamera, from currentTarget: AgentMapCamera, in size: CGSize,
                     duration: TimeInterval = CameraFlight.duration, curve: CameraFlight.Curve = .cubicOut) {
        flight = CameraFlight.chain(from: flight, currentTarget: currentTarget, to: next,
                                    in: size, at: Date(), animate: !reduceMotion, duration: duration, curve: curve)
        camera = next
    }

    /// Flies smoothly to Fit while keeping `camera == nil` so window resizes keep auto-fitting.
    private func flyToFit(_ f: Frame) {
        let target = cache.fit(in: f.size, insets: Self.insets)
        flight = CameraFlight.chain(from: flight, currentTarget: f.cam, to: target,
                                    in: f.size, at: Date(), animate: !reduceMotion)
        camera = nil
    }

    /// ⇧Tab arrives as backtab rather than tab with ⇧.
    private static let backTab = KeyEquivalent("\u{19}")

    /// Tab walks requests first, then the other pebbles, and leaves the map past either end;
    /// ← → siblings, ↑ the dispatcher, ↓ its first child, Return opens the session.
    private func key(_ press: KeyPress, _ f: Frame) -> KeyPress.Result {
        let key = press.key
        if key == .tab || key == Self.backTab {
            let order = MapAttention.tabOrder(f.map).filter { f.byId[$0] != nil }
            guard let next = MapAttention.tab(from: selected, in: order,
                                              back: key == Self.backTab || press.modifiers.contains(.shift))
            else { return .ignored }  // keeps the selection and its panel
            select(next, f)
            return .handled
        }
        // The zoom pill from the keyboard: = or + in, - out, 0 fits.
        switch key {
        case "=", "+", "-":
            f.cam.stepped(key != "-", in: f.size, carry: cache.carry).map {
                fly(to: $0, from: f.cam, in: f.size, duration: CameraFlight.stepDuration)
            }
            return .handled
        case "0":
            flyToFit(f)
            return .handled
        case "l":
            linkKey.toggle()
            return .handled
        default: break
        }
        if key == .return, selected == nil, let top = tucks.ids.first(where: { f.byId[$0] != nil }) {
            resume(top)
            return .handled
        }
        guard let s = selected, f.byId[s] != nil else {
            // Nothing selected: the first request, else the first pebble.
            select((MapAttention.requests(f.map).first ?? f.scene.pebbles.first?.session)?.id, f)
            return .handled
        }
        switch key {
        case .return: open(s)
        case .leftArrow: f.nav.sibling(of: s, step: -1).map { select($0, f) }
        case .rightArrow: f.nav.sibling(of: s, step: 1).map { select($0, f) }
        case .upArrow: f.nav.dispatcher(of: s).map { select($0, f) }
        case .downArrow: f.nav.firstChild(of: s).map { select($0, f) }
        // ⌫ archives a settled session; the model refuses anything still needing you.
        case .delete:
            guard let p = f.byId[s], MapExit.settled(p.session.status) else { return .ignored }
            model.archiveFromMap(s)
            selected = nil
        default: return .ignored
        }
        return .handled
    }

    private func canvas(_ f: Frame, watch: (session: String, prKey: String)?, covered: Bool) -> some View {
        let cam = f.cam, scene = f.scene
        let context = Dictionary(model.sessions.compactMap { m in m.usage?.contextFraction.map { (m.id, $0) } },
                                 uniquingKeysWith: { a, _ in a })
        _ = motionTick
        let now = Date()
        let motionEnds = motion.update(f.world.pebbles, now: now, animate: !reduceMotion)
        let changes = motion.changes
        // Seat shifts, new pebbles and hollows ease by tweening the whole layout (juancode-8f6n.3).
        let tweenEnd = reduceMotion ? nil : cache.tweenEnd(after: now)
        let recentlyFinished = reduceMotion ? Set<String>() : motion.recentlyFinished(at: now)
        let flying = reduceMotion ? nil : flight.flatMap { $0.end > now ? $0 : nil }
        let activeCam = flying?.camera(at: now, to: cam, in: f.size) ?? cam
        // Only what visibly moves ticks (juancode-3rvh.4): looping pebbles (working, needs you,
        // starting, stalled) on screen, a failed pebble's entry shake,
        // pebbles mid-transition, and animated link pulses redraw on the moving layer; the static
        // field and labels repaint only on a scene, camera or selection change, a flight, a focus
        // ease, or a pebble position shift. An idle map is completely paused.
        let visible = CGRect(origin: .zero, size: f.size).insetBy(dx: -80, dy: -80)
        let shakes = motion.shakes
        // Focused work is the only motion on screen; Needs you outside it keeps its ripple.
        let lit = f.lens?.sessions
        let moving = PebbleMotion.movingLayer(scene.pebbles, reduceMotion: reduceMotion) { p in
            (lit?.contains(p.session.id) ?? true || p.session.status.state == .needsYou)
                && visible.contains(activeCam.toScreen(p.center))
        }.union(changes.keys).union(shakes.keys)
        let landing = reduceMotion ? nil : scene.handoffLanding(after: now)
        let focus = ticketFocus ?? lit
        let flowPlan = LinkFlowPlan.build(scene: scene, focusId: hovered ?? selected, chainFocus: focus,
                                          recentlyFinished: recentlyFinished, animate: !reduceMotion)
        let hasVisibleFlow = !reduceMotion && (
            flowPlan.hasVisibleLoopingFlow(scene: scene, camera: activeCam, visible: visible)
                || (flying != nil && flowPlan.hasLoopingFlow)
        )
        // Eases (juancode-l4im.59): a stamp not yet caught up with its change starts at 0, not snapped.
        let ease = { (stale: Bool, at: Date) -> Date? in reduceMotion ? nil : stale ? .distantFuture : at }
        let selectedAt = ease(selectionStamp.id != selected, selectionStamp.at)
        let focusAt = ticketFocus != nil ? nil : ease(focusStamp.scope != focusScope, focusStamp.at)
        let focusFrom = (focusStamp.scope != focusScope ? focusStamp.scope : focusStamp.from)
            .map { $0.resolve(in: f.shown, groups: f.groups) }
        let highlight = HighlightEase(selectedAt: selectedAt, focusAt: focusAt,
                                      focusChains: ticketFocus == nil ? f.lens?.chains ?? [] : [],
                                      fromChains: focusFrom?.chains ?? [], from: focusFrom?.sessions,
                                      strength: focusScope == nil && ticketFocus == nil ? 0.5 : 1)
        let selectionEasing = selectedAt.map { $0 > now - HighlightEase.selectDuration } ?? false
        let focusEasing = focusAt.map { $0 > now - HighlightEase.focusDuration } ?? false
        let hasMoves = tweenEnd != nil
        let wake = [motion.nextWake(after: now) ?? motionEnds, landing, flying?.end, tweenEnd,
                    selectionEasing ? selectionStamp.at + HighlightEase.selectDuration : nil,
                    focusEasing ? focusStamp.at + HighlightEase.focusDuration : nil].compactMap { $0 }.min()
        // Slow ambient loops (2.4-3.2 s) read fine at 30 fps; anything travelling snaps back to 60 (juancode-m3mt.28).
        let brisk = flying != nil || hasMoves || !changes.isEmpty || !shakes.isEmpty || landing != nil
        func layer(_ layer: Layer, ticking: Bool, fps: Double = 60) -> some View {
            TimelineView(.animation(minimumInterval: 1.0 / fps, paused: !ticking)) { timeline in
                Canvas { ctx, size in
                    let perf = PerfMonitor.begin(.mapLayerDraw)
                    defer { PerfMonitor.end(.mapLayerDraw, perf) }
                    if layer == .ground { PerfMonitor.record(.mapGroundDraw) }
                    let drawn = flying?.camera(at: timeline.date, to: cam, in: size) ?? cam
                    // Mid-flight the scene follows the drawn zoom, so a flight starts and lands without a jump.
                    let target = drawn.zoom == cam.zoom ? scene : cache.compacted(drawn.zoom)
                    let drawnScene = hasMoves ? cache.frame(drawn.zoom, at: timeline.date) : target
                    Self.draw(&ctx, size: size, scene: drawnScene,
                              camera: drawn, context: context,
                              time: ticking ? timeline.date.timeIntervalSinceReferenceDate : nil, selected: selected,
                              hovered: hovered, spotlight: spotlight, watch: watch, focus: focus, motion: changes, shakes: shakes,
                              flowPlan: flowPlan, now: timeline.date, truncated: truncatedLabels,
                              layer: layer, moving: moving, highlight: highlight, reduceMotion: reduceMotion,
                              showOriginTethers: showOriginTethers, originFocus: f.lens?.origins,
                              shelfRects: layer == .moving ? nil : shelfRects,
                              labelPlan: hasMoves ? cache.labelPlan(after: timeline.date) : nil, labelTarget: target)
                }
            }
        }
        let fieldTicking = !covered && (flying != nil || focusEasing || hasMoves)
        // Every input the ground layer draws from; a hover, the spotlight or a flow plan change is not one.
        let groundKey = GroundKey(cache: ObjectIdentifier(cache), builds: cache.builds, cam: cam, size: f.size,
                                  flying: flying, ticking: fieldTicking, focusChains: highlight.focusChains,
                                  fromChains: highlight.fromChains, focusAt: highlight.focusAt,
                                  strength: highlight.strength, originFocus: f.lens?.origins,
                                  showOriginTethers: showOriginTethers)
        return ZStack {
            MapPartHost(key: groundKey) { layer(.ground, ticking: fieldTicking) }.equatable()
            layer(.field, ticking: fieldTicking)
            layer(.moving, ticking: !covered && (!moving.isEmpty || hasVisibleFlow || landing != nil), fps: brisk ? 60 : 30)
            layer(.top, ticking: !covered && (flying != nil || selectionEasing || focusEasing || hasMoves))
        }
        // Re-render once the last one-shot motion ends, so the timeline pauses again.
        .task(id: wake) {
            guard let wake else { return }
            await Nap.ms(max(20, Int(wake.timeIntervalSinceNow * 1000) + 20))
            if !Task.isCancelled { motionTick &+= 1 }
        }
        .accessibilityChildren { pebbleElements(f) }
        .background(AgentMapStyle.canvas)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 2)
            .onChanged { v in
                let start: CGPoint
                if let dragStart {
                    start = dragStart
                } else {
                    let current = activeCamera(at: Date(), target: cam, in: f.size)
                    flight = nil
                    dragStart = current.offset
                    start = current.offset
                    if camera == nil { camera = current }
                }
                var next = camera ?? cam
                next.offset = CGPoint(x: start.x + v.translation.width, y: start.y + v.translation.height)
                camera = next
            }
            .onEnded { _ in dragStart = nil })
        .simultaneousGesture(MagnifyGesture()
            .onChanged { v in
                let start: AgentMapCamera
                if let pinchStart {
                    start = pinchStart
                } else {
                    let current = activeCamera(at: Date(), target: cam, in: f.size)
                    flight = nil
                    pinchStart = current
                    start = current
                }
                var next = start
                next.setZoom(start.zoom * v.magnification, around: v.startLocation, carry: cache.carry)
                camera = next
            }
            .onEnded { _ in pinchStart = nil })
        .simultaneousGesture(SpatialTapGesture().onEnded { v in
            focused = true
            // A shelf chip opens or folds its hollow's finished work.
            if let chip = shelfRects.hit(v.location) {
                if chip.expanded { expandedShelves.subtract(chip.hosts) } else { expandedShelves.formUnion(chip.hosts) }
                return
            }
            if let slug = shelfRects.addTask(v.location) {
                let mine = selected.flatMap { model.chain(of: .session, ref: $0)?.slug == slug ? $0 : nil }
                model.openMapComposer(.addTask(chain: slug, selected: mine))
                return
            }
            // A chain's rim tab or a project's territory pill toggles its focus; Shift adds a chain.
            let shift = NSEvent.modifierFlags.contains(.shift)
            if let pill = shelfRects.scope(v.location) {
                focusScope = MapFocusScope.next(focusScope, click: pill, shift: shift)
                return
            }
            let hitCam = activeCamera(at: Date(), target: cam, in: f.size)
            let hitScene = hitCam.zoom == cam.zoom ? scene : cache.compacted(hitCam.zoom)
            let id = Self.hit(v.location, scene: hitScene, camera: hitCam)?.session.id
            // Empty canvas tucks an open session rather than closing it.
            if id == nil { tuckSelected() } else {
                // A clicked session opens in the side panel, replacing the Assistant (juancode-m3mt.8).
                if panel == .assistant { panel = nil }
                selected = id
            }
            // A ground or hollow focuses its chain, as a sidebar chain card does; empty canvas
            // clears it, a pebble outside the focused chain too (juancode-l4im.59).
            if let id {
                if focusScope != nil, f.lens?.sessions.contains(id) != true { focusScope = nil }
            } else if let c = Self.chainHit(v.location, scene: hitScene, camera: hitCam) {
                focusScope = shift ? MapFocusScope.next(focusScope, click: .chains([c]), shift: true) : .chains([c])
            } else {
                focusScope = nil
            }
        })
        .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { v in
            let hitCam = activeCamera(at: Date(), target: cam, in: f.size)
            let hitScene = hitCam.zoom == cam.zoom ? scene : cache.compacted(hitCam.zoom)
            if Self.hit(v.location, scene: hitScene, camera: hitCam) != nil {
                if let selected { open(selected) }
            } else if Self.chainHit(v.location, scene: hitScene, camera: hitCam) == nil {
                // Empty canvas: a new chain or session, in the territory clicked (juancode-tsoj.6).
                let world = hitCam.toWorld(v.location)
                compose(addTask: false, territory: AgentMapComposerModel.territory(
                    at: world, in: hitScene.territories.map { ($0.project, $0.rect) }) ?? model.agentMapProject)
            }
        })
        .contextMenu {
            if let id = hovered, let s = f.byId[id]?.session, let meta = model.sessions.first(where: { $0.id == id }) {
                sessionMenu(s, meta)
            }
            if let slug = hoveredChain, model.chains.active.contains(where: { $0.slug == slug }) {
                if let id = hovered {
                    Button("New Child Session…") { model.openMapComposer(.startInChain(session: id, sibling: false)) }
                    Button("New Sibling Session…") { model.openMapComposer(.startInChain(session: id, sibling: true)) }
                } else {
                    Button("New Session in This Chain") { model.openNewSessionInChain(slug: slug) }
                }
                Button("Add Task for the Lead…") {
                    model.openMapComposer(.addTask(chain: slug, selected: hovered))
                }
            }
        }
        .confirmationDialog("Hand off “\(handingOff?.title ?? "")” to a fresh session?",
                            isPresented: Binding(get: { handingOff != nil }, set: { if !$0 { handingOff = nil } }),
                            titleVisibility: .visible) {
            Button("Hand Off") { handingOff.map { model.handOffSession($0.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes a short note first, which can take up to 15 minutes. The new session "
                 + "starts in the same checkout with the note, then this one goes to sleep.")
        }
        .alert("Delete \"\(deleting?.title ?? "session")\"?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { meta in
            Button("Cancel", role: .cancel) {}
            if model.deleteBlockReason(forSession: meta) == nil {
                Button("Delete Session", role: .destructive) { model.delete(meta.id) }
            }
        } message: { meta in
            Text(model.deleteBlockReason(forSession: meta) ?? model.closeWarning(meta))
        }
        .onContinuousHover { phase in
            switch phase {
            case let .active(p):
                panZoom.pointer = p
                let hitCam = activeCamera(at: Date(), target: cam, in: f.size)
                let hitScene = hitCam.zoom == cam.zoom ? scene : cache.compacted(hitCam.zoom)
                let h = Self.hit(p, scene: hitScene, camera: hitCam)?.session.id
                if h != hovered { hovered = h }
                let l = h == nil ? truncatedLabels.labels.last { $0.rect.contains(p) } : nil
                if l != hoveredLabel { hoveredLabel = l }
                let c = h.flatMap { model.chain(of: .session, ref: $0)?.slug } ?? Self.chainHit(p, scene: hitScene, camera: hitCam)
                if c != hoveredChain { hoveredChain = c }
                let pill = shelfRects.scope(p)
                if pill != hoverScope { hoverScope = pill }
            case .ended:
                panZoom.pointer = nil
                hoverScope = nil
                hovered = nil
                hoveredLabel = nil
                hoveredChain = nil
            }
        }
        .onAppear {
            focused = true
            panZoom.install(pan: { dx, dy in
                let size = latest.size
                let target = camera ?? cache.fit(in: size, insets: Self.insets)
                var next = activeCamera(at: Date(), target: target, in: size)
                flight = nil
                next.offset.x += dx
                next.offset.y += dy
                camera = next
            }, zoomBy: { factor, at in
                let size = latest.size
                let target = camera ?? cache.fit(in: size, insets: Self.insets)
                var next = activeCamera(at: Date(), target: target, in: size)
                flight = nil
                next.setZoom(next.zoom * factor, around: at ?? CGPoint(x: size.width / 2, y: size.height / 2),
                             carry: cache.carry)
                camera = next
            })
        }
        .onDisappear { panZoom.remove() }
        // The sidebar's Needs you list focuses the map (AppModel.focusAgentMap).
        .onChange(of: model.agentMapFocusRequest, initial: true) { _, id in
            guard let id else { return }
            model.agentMapFocusRequest = nil
            travel(id, f)
        }
        .onChange(of: panel, initial: true) { _, p in model.agentMapAssistantOpen = p == .assistant }
        .onChange(of: model.agentMapCommand, initial: true) { _, c in
            guard let c else { return }
            model.agentMapCommand = nil
            run(c, f)
        }
        .onChange(of: model.agentMapSidebarRequest, initial: true) { _, pick in
            guard let pick else { return }
            model.agentMapSidebarRequest = nil
            follow(pick, f)
        }
        // A new project or origin filter: hidden groups just leave. Only when nothing it shows is in
        // view does the camera fit what is left (juancode-l4im.27).
        .onChange(of: model.agentMapProject) { _, _ in
            hiddenAsk = nil
            if let s = selected, f.byId[s] == nil { selected = nil }
            if !f.byId.keys.contains(where: f.onScreen) { flyToFit(f); travelledFrom = nil; focusScope = nil }
        }
        .onChange(of: model.agentMapOrigin) { _, _ in
            hiddenAsk = nil
            if let s = selected, f.byId[s] == nil { selected = nil }
            if !f.byId.keys.contains(where: f.onScreen) { flyToFit(f); travelledFrom = nil; focusScope = nil }
        }
    }

    /// A sidebar click: the same selection and camera as the map's own, at the zoom it already has.
    private func follow(_ pick: AgentMapSidebarPick, _ f: Frame) {
        switch pick {
        case let .session(id):
            // The lens stays while the session is inside it, so opening its panel keeps it.
            if f.lens?.sessions.contains(id) != true { focusScope = nil }
            // Esc comes back only if the camera moves.
            guard f.byId[id] != nil else { noteHidden(id, title: f.nav.titles[id]); return }
            if travelledFrom == nil, !f.onScreen(id) { travelledFrom = f.cam }
            // The session panel with its terminal, over any open tab or design (owner, 2026-12-13).
            panel = nil
            model.designs.shown = nil
            select(id, f)
        case let .chain(slug):
            let ids = MapNavigation.members(ofChain: slug, in: f.map)
            let box = f.scene.pebbles.filter { ids.contains($0.session.id) }
                .reduce(CGRect.null) { $0.union(CGRect(x: $1.center.x, y: $1.center.y, width: 0, height: 0)) }
            guard !box.isNull else {
                if let first = ids.first { noteHidden(first, title: f.map.chains.first { $0.slug == slug }?.name) }
                return
            }
            focusScope = MapFocusScope.next(focusScope, click: .chains([slug]), shift: NSEvent.modifierFlags.contains(.shift))
            guard focusScope != nil else { break }
            if travelledFrom == nil { travelledFrom = f.cam }
            fly(to: f.cam.centred(on: CGPoint(x: box.midX, y: box.midY), in: f.size), from: f.cam, in: f.size)
        case let .project(root):
            focusScope = MapFocusScope.next(focusScope, click: .project(root))
            if let scope = focusScope { show(scope.resolve(in: f.shown, groups: f.groups).sessions, f) }
        }
        focused = true
    }

    /// Brings lit work into view when none of it is on screen, without changing the zoom.
    private func show(_ ids: Set<String>, _ f: Frame) {
        guard !ids.contains(where: f.onScreen) else { return }
        let box = f.scene.pebbles.filter { ids.contains($0.session.id) }
            .reduce(CGRect.null) { $0.union(CGRect(x: $1.center.x, y: $1.center.y, width: 0, height: 0)) }
        guard !box.isNull else { return }
        if travelledFrom == nil { travelledFrom = f.cam }
        fly(to: f.cam.centred(on: CGPoint(x: box.midX, y: box.midY), in: f.size), from: f.cam, in: f.size)
    }

    /// Remembers a hidden destination so the map can offer Reveal; a pebble missing for any other
    /// reason (it left the map) is not the filter's doing and says nothing.
    private func noteHidden(_ id: String, title: String?) {
        guard let project = model.agentMapHiddenProject(id) else { return }
        hiddenAsk = HiddenAsk(id: id, title: title ?? "That session",
                              project: project.isEmpty ? "no project" : MapProjects.name(project))
    }

    /// "Retry limit is in relay-kit, which the project filter hides. Reveal"
    private func hiddenBanner(_ ask: HiddenAsk) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(AgentMapStyle.labelDim)
            Text("\(ask.title) is in \(ask.project), which the project filter hides")
                .font(.system(size: 12)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
            Button("Reveal") {
                hiddenAsk = nil
                followSidebarProject = false
                model.revealOnAgentMap(ask.id)
            }
            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(AgentMapStyle.color(.needsYou)).clickCursor()
            .help("Show all projects and travel there")
            MapCloseButton(glyph: 10, side: 22) { hiddenAsk = nil }
                .foregroundStyle(AgentMapStyle.labelDim).clickCursor().help("Dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Self.panelFill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1)))
        .accessibilityElement(children: .contain)
    }

    /// The drawn pebbles as VoiceOver elements (juancode-l4im.15), requests first like Tab:
    /// role, title and state; activating selects, the Open action reveals the session.
    private func pebbleElements(_ f: Frame) -> some View {
        let order = MapAttention.tabOrder(f.map)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(order.enumerated()), id: \.element) { i, id in
                if let p = f.byId[id], let at = f.screen(id) {
                    let s = p.session
                    let d = max(2 * at.radius, 12)
                    Color.clear.frame(width: d, height: d).position(at.center)
                        .accessibilityElement()
                        .accessibilityLabel([Providers.spec(for: s.provider).label, s.role, s.title].compactMap { $0 }.joined(separator: ", "))
                        .accessibilityValue([AgentMapStyle.name(s.status.state) + (s.status.terminal ? " in the terminal" : ""),
                                             f.nav.chains[id]?.last, actionLabel(id)].compactMap { $0 }.joined(separator: ", "))
                        .accessibilityAddTraits(id == selected ? [.isButton, .isSelected] : .isButton)
                        .accessibilitySortPriority(Double(order.count - i))
                        .accessibilityAction { select(id, f); focused = true }
                        .accessibilityAction(named: "Open") { open(id) }
                }
            }
        }
        .frame(width: f.size.width, height: f.size.height, alignment: .topLeading)
    }

    private func overlays(_ f: Frame, selectedPrRow pr: MapPrRow?, covered: Bool, _ base: some View) -> some View {
        let livePlan = covered
            ? AgentMapLiveActions.Plan(ids: [])
            : AgentMapLiveActions.plan(f.map, onScreen: f.onScreen)
        let flying = reduceMotion ? nil : flight.flatMap { $0.end > Date() ? $0 : nil }
        let tweening = !reduceMotion && cache.tweenEnd() != nil
        return base
            .overlay(alignment: .topLeading) {
                // World-anchored overlays follow an active CameraFlight frame-for-frame so pills,
                // cues, and cards glide with their pebbles instead of teleporting ahead.
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: (flying == nil && !tweening) || covered)) { timeline in
                    let (drawnCam, drawnScene) = drawnView(f, flying: flying, tweening: tweening, at: timeline.date)
                    let drawnById: [String: AgentMapScene.Pebble] = drawnCam.zoom == f.cam.zoom && !tweening
                        ? f.byId
                        : Dictionary(drawnScene.pebbles.map { ($0.session.id, $0) }, uniquingKeysWith: { a, _ in a })
                    let screenOf: (String) -> (center: CGPoint, radius: Double)? = { id in
                        drawnById[id].map { (drawnCam.toScreen($0.center), $0.screenDiameter(drawnCam) / 2) }
                    }
                    let origins = drawnScene.originAnchors.filter { showOriginTethers || f.lens?.origins.contains($0.id) == true }
                    ZStack(alignment: .topLeading) {
                        if !origins.isEmpty {
                            AgentMapOriginPillOverlay(
                                anchors: origins,
                                camera: drawnCam,
                                viewSize: f.size,
                                highlightedOrigins: f.lens?.origins,
                                toggleHighlight: { anchor in
                                    focusScope = MapFocusScope.next(focusScope, click: .origin(anchor.id))
                                    if focusScope != nil { show(anchor.sessions, f) }
                                    focused = true
                                },
                                hover: { anchor in hoverPill = anchor.map { .origin($0.id) } },
                                openChat: { chatId in
                                    model.openAssistantChat?(chatId)
                                }
                            )
                        }
                        AgentMapLiveCues(pebbles: drawnScene.pebbles, camera: drawnCam, viewport: Self.viewport(f.size), size: f.size,
                                         selected: selected, live: live) { select($0, f); focused = true }
                        if let pr, pr.tracked != nil, let w = pr.watcher, let at = screenOf(w) {
                            selectedPrChip(pr)
                                .offset(x: at.center.x + at.radius + 8 + AgentMapView.prChipGap, y: at.center.y - 11)
                        }
                        if let s = selected, let p = drawnById[s], p.session.status.state == .needsYou, let at = screenOf(s) {
                            let pos = AgentMapQuestionCard.offset(
                                pebbleCenter: at.center,
                                pebbleRadius: at.radius,
                                cardSize: questionCardSize,
                                in: f.size
                            )
                            AgentMapQuestionCard(
                                session: p.session,
                                chain: f.nav.chains[s]?.last,
                                maxWidth: max(260, f.size.width - 24),
                                maxHeight: max(220, f.size.height - 110 - Self.bottomChromeHeight),
                                store: $questionStore,
                                openTerminal: { openTerminal(p.session.id) }
                            )
                            .id(p.session.id)
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { questionCardSize = $0 }
                            .offset(x: pos.x, y: pos.y)
                        }
                    }
                    .frame(width: f.size.width, height: f.size.height, alignment: .topLeading)
                }
            }
            .overlay(alignment: .top) {
                AgentMapLiveStrip(map: f.map, live: live, travel: { travel($0, f) },
                                  outsideFocus: focusScope != nil ? f.lens?.needsYouOutside ?? [] : [])
                    .padding(.top, 52)
                    .task(id: livePlan) {
                        await live.poll(livePlan, pushed: pushesToolRecords) {
                            try await model.core.recentToolRecords(sessionId: $0)
                        }
                    }
            }
            .overlay(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    if focusScope != nil, let lens = f.lens {
                        AgentMapFocusBar(lens: lens, pick: { focusScope = $0 }, clear: { focusScope = nil; focused = true })
                            .padding(.leading, 16)
                    }
                    if let s = selected ?? pr?.watcher,
                       case let crumb = f.nav.crumb(s) + (pr.map { ["#\($0.pr.number) \($0.pr.title)"] } ?? []), !crumb.isEmpty {
                        HStack(spacing: 8) {
                            crumbView(crumb)
                            Button("History") { historyHollow = hollow(of: s, f) }
                                .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(AgentMapStyle.label)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
                                .clickCursor().help("Everything that ever sat in this hollow")
                        }
                        .padding(.leading, 16)
                    }
                }
                .padding(.top, Self.barsHeight)
            }
            .overlay(alignment: .bottom) {
                if let ask = hiddenAsk { hiddenBanner(ask).padding(.bottom, 64) }
            }
            .overlay(alignment: .topLeading) {
                if let h = hovered, h != selected, let p = f.byId[h], let at = f.screen(h) {
                    hoverChip(p.session, project: f.attribution[p.session.id]).offset(x: at.center.x + at.radius + 8, y: at.center.y - 18).allowsHitTesting(false)
                } else if let l = hoveredLabel {
                    Text(l.text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                        .fixedSize().padding(.horizontal, 9).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.1)))
                        .offset(x: l.rect.minX - 9, y: l.rect.maxY + 4).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(MapAttention.offscreen(f.map, onScreen: f.onScreen)) { s in
                        if let at = f.screen(s.id) {
                            edgeChip(s, toward: at.center, in: f.size, chain: f.nav.chains[s.id]?.last) { travel(s.id, f) }
                        }
                    }
                    // A project panned out of view keeps a chip to travel back to it.
                    ForEach(f.scene.territories.filter { t in
                        let a = f.cam.toScreen(t.rect.origin)
                        return !Self.viewport(f.size).intersects(CGRect(x: a.x, y: a.y, width: t.rect.width * f.cam.zoom,
                                                                         height: t.rect.height * f.cam.zoom))
                    }) { t in
                        let mid = CGPoint(x: t.rect.midX, y: t.rect.midY)
                        AgentMapProjectEdgeChip(territory: t, toward: f.cam.toScreen(mid), size: f.size) {
                            if travelledFrom == nil { travelledFrom = f.cam }
                            fly(to: f.cam.centred(on: mid, in: f.size), from: f.cam, in: f.size)
                        }
                    }
                    if focusScope != nil, let lens = f.lens {
                        let asks = lens.needsYouOutside.count
                        HStack(spacing: 8) {
                            Text("In focus").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                            Text("\(lens.dimmed) other session\(lens.dimmed == 1 ? "" : "s") dimmed"
                                 + (asks > 0 ? " · \(asks) of them need\(asks == 1 ? "s" : "") you" : ""))
                                .font(.system(size: 11.5)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
                    }
                    if !f.map.hidden.isEmpty {
                        // Finished work kept off the field (juancode-l4im.28), one click away.
                        Button { historyHollow = "" } label: {
                            Text("\(f.map.hidden.count) finished off the map · History")
                                .font(.system(size: 11.5)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                        .buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
                        .clickCursor().help("Exited and failed sessions with nothing live; Show on map brings one back")
                    }
                    // Same narrowing as the tally below: names drop before anything squeezes.
                    if linkKey {
                        ViewThatFits(in: .horizontal) {
                            AgentMapLinkKey()
                            AgentMapLinkKey(names: false)
                        }
                    }
                    // Names drop before the row squeezes (the owner saw letters stacked one per line).
                    let tally = focusScope != nil ? f.lens?.tally ?? f.shown.tally : f.shown.tally
                    ViewThatFits(in: .horizontal) {
                        AgentMapTally(tally: tally, spotlight: $spotlight)
                        AgentMapTally(tally: tally, spotlight: $spotlight, names: false)
                        AgentMapTally(tally: tally, spotlight: $spotlight, names: false, hideZero: true)
                    }
                }
                .padding(16)
                .frame(maxWidth: Self.legendSpace(f.size.width).width, alignment: .leading)
                // The key chips pick a variant by width, and the panel/zoom animations ran that switch:
                // glyphs, names and "Key" flew across the map (juancode-m3mt.7). They never animate.
                .transaction { $0.animation = nil }
                .padding(.bottom, Self.legendSpace(f.size.width).lift)
            }
            .overlay(alignment: .bottomTrailing) {
                VStack(alignment: .trailing, spacing: 8) {
                    if !f.scene.pebbles.isEmpty {
                        // Follows the tween frame and the flying camera, ticking only while one runs (juancode-m3mt.15).
                        // Scene and camera only: a hover re-running this body leaves it alone (juancode-m3mt.40).
                        MapPartHost(key: GroundKey(cache: ObjectIdentifier(cache), builds: cache.builds, cam: f.cam, size: f.size,
                                                 flying: flying, ticking: (flying != nil || tweening) && !covered)) {
                            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: (flying == nil && !tweening) || covered)) { timeline in
                                let drawn = drawnView(f, flying: flying, tweening: tweening, at: timeline.date)
                                minimap(drawn.scene, cam: drawn.cam, target: f.cam, size: f.size)
                            }
                        }
                        .equatable()
                    }
                    AgentMapZoomPill(
                        camera: f.cam, size: f.size,
                        set: { fly(to: $0, from: f.cam, in: f.size, duration: CameraFlight.stepDuration) },
                        carry: cache.carry,
                        fit: { flyToFit(f) }
                    )
                }
                .padding(16)
            }
            .overlay(alignment: .topTrailing) {
                if let h = historyHollow {
                    AgentMapHistoryPanel(
                        title: h.isEmpty ? "Map" : f.nav.titles[h] ?? h,
                        history: MapHistory(hollow: h, map: f.map, nav: f.nav, sessions: model.sessions, chains: model.chains),
                        selected: selected,
                        select: { id in select(id, f); focused = true },
                        close: { historyHollow = nil },
                        tidy: {
                            AgentMapLayoutCache.tidy(f.map, store: model.mapSeats)
                            cache = AgentMapLayoutCache()
                        })
                    .padding(.top, Self.barsHeight + 4).padding(.trailing, 16)
                }
            }
            .overlay(alignment: .bottom) { AgentMapUndoToast().padding(.bottom, 16) }
            .overlay {
                if f.scene.pebbles.isEmpty {
                    Text("No agent sessions yet").font(.system(size: 13)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Agents at work map")
    }

    /// The camera and scene the map draws at `now`: the flying camera and, mid-tween, the eased layout.
    private func drawnView(_ f: Frame, flying: CameraFlight?, tweening: Bool, at now: Date)
        -> (cam: AgentMapCamera, scene: AgentMapScene) {
        let cam = flying?.camera(at: now, to: f.cam, in: f.size) ?? f.cam
        let scene = tweening ? cache.frame(cam.zoom, at: now) : cam.zoom == f.cam.zoom ? f.scene : cache.compacted(cam.zoom)
        return (cam, scene)
    }

    /// The minimap draws the scene the map draws, so its viewport and clicks line up exactly.
    /// `cam` is what is drawn now; a click flies from, and centres at the zoom of, `target`.
    private func minimap(_ scene: AgentMapScene, cam: AgentMapCamera, target: AgentMapCamera? = nil, size: CGSize) -> AgentMapMinimap {
        let target = target ?? cam
        return AgentMapMinimap(scene: scene, camera: cam, viewSize: size) { w in
            fly(to: target.centred(on: w, in: size), from: target, in: size)
        }
    }

    /// The pebble under a screen point, if any; at least 12 pt to hit at small zooms.
    static func hit(_ point: CGPoint, scene: AgentMapScene, camera cam: AgentMapCamera) -> AgentMapScene.Pebble? {
        let w = cam.toWorld(point)
        // Nearest rim, not nearest centre: a lead grows with its cluster (D_o), so it outsizes its workers.
        func gap(_ p: AgentMapScene.Pebble) -> Double {
            hypot(p.center.x - w.x, p.center.y - w.y) - max(p.screenDiameter(cam) / 2, 12) / cam.zoom
        }
        return scene.pebbles.min { gap($0) < gap($1) }.flatMap { gap($0) <= 0 ? $0 : nil }
    }

    /// The innermost chain ground under a screen point.
    static func chainHit(_ point: CGPoint, scene: AgentMapScene, camera cam: AgentMapCamera) -> String? {
        let w = cam.toWorld(point)
        return scene.grounds.last { $0.chain != nil && $0.bounds.contains(w) && $0.path.contains(w) }?.chain
    }

    private func open(_ id: String) { model.revealSession(id) }

    /// A pebble's right-click actions, each the app's existing one (sidebar row menu, tucked handle).
    @ViewBuilder private func sessionMenu(_ s: MapSession, _ meta: SessionMeta) -> some View {
        Button("Open") { open(s.id) }
        if TerminalBackend.shared.useGhostty, model.liveSession(s.id) != nil,
           !model.sessionPopOuts.poppedOut.contains(s.id) {
            Button("Pop Out") {
                let id = s.id, title = s.title
                model.sessionPopOuts.popOut(id) { SessionPopOuts.window(for: id, title: title, model: model) }
            }
        }
        if model.isLive(s.id) {
            if model.activities[s.id] == .busy {
                Button("Stop Turn") { model.liveSession(s.id)?.write(AssistantChatView.stopKeystroke) }
            }
            if meta.kind == .agent {
                Button("Hand Off…") { handingOff = s }.disabled(model.handoffsInFlight.contains(s.id))
            }
            Button("Kill Agent", role: .destructive) { model.killSession(s.id) }
        }
        Button("Delete Session…", role: .destructive) { deleting = meta }
        Divider()
    }

    /// The hollow a pebble sits in, or its own when it dispatched others.
    private func hollow(of id: String, _ f: Frame) -> String {
        f.byId[id]?.session.isDispatcher == true ? id : f.nav.dispatcher(of: id) ?? ""
    }

    /// The top bar (frame 'Overview', juancode-l4im.26): title and counts, Find, then
    /// Needs you, PRs, Designs and Assistant.
    /// What the header shows from the map, counted in the map's body; the rest it reads itself.
    private struct HeaderKey: Equatable, Sendable {
        var scope: String
        var chains: Int
        var unchained: Int
        var asks: Int
        var groups: [MapProjects.Group]
        var tab: MapPanelTab?
    }

    private func headerKey(_ f: Frame, tab: MapPanelTab?) -> HeaderKey {
        let map = f.shown
        func chainCount(_ c: [MapChain]) -> Int { c.count + c.reduce(0) { $0 + chainCount($1.subchains) + $1.roots.reduce(0) { $0 + sub($1) } } }
        func sub(_ s: MapSession) -> Int { chainCount(s.subchains) + s.children.reduce(0) { $0 + sub($1) } }
        let filtering = model.agentMapProject != nil || model.agentMapOrigin != nil
        let n = filtering
            ? MapProjects.sessionCount(in: f.groups, project: model.agentMapProject, origin: model.agentMapOrigin)
            : map.sessions.count
        // A filter says so: "3 of 200 sessions" beside the project pill (juancode-l4im.52).
        let all = f.map.sessions.count
        let scope = filtering
            ? "\(n) of \(all) session\(all == 1 ? "" : "s")"
            : "\(n) session\(n == 1 ? "" : "s")"
        // Needs you counts every request: the rail lists them all whatever the filter.
        return HeaderKey(scope: scope, chains: chainCount(map.chains),
                         unchained: map.unchained.reduce(0) { $0 + AgentMapScene.count($1) },
                         asks: f.map.tally[.needsYou] ?? 0, groups: f.groups, tab: tab)
    }

    private func header(_ k: HeaderKey) -> some View {
        PerfMonitor.record(.mapHeader)
        let asks = k.asks, tab = k.tab
        return HStack(alignment: .center, spacing: 8) {
            Text("Agents at work").font(.system(size: 14, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                .fixedSize()
            projectFilterMenu(k.groups)
            Text("\(k.scope) · \(k.chains) chains · \(k.unchained) unchained")
                .font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                .padding(.leading, 2)
            Spacer(minLength: 12)
            AgentMapLiveOnlyToggle(liveOnly: $liveOnly)
            topButton("+ New", key: "⌘N", on: false, help: "Start a chain or session; ⌘⇧N adds a task to the focused chain") {
                compose(addTask: false)
            }
            searchButton
            Button { run(.needsYou, current) } label: {
                HStack(spacing: 6) {
                    Canvas { ctx, size in
                        PebbleArt.draw(&ctx, status: MapStatus(state: .needsYou, processGone: false),
                                       at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: 13)
                    }
                    .frame(width: 16, height: 16)
                    Text("Needs you").font(.system(size: 12))
                    Text("\(asks)").font(.system(size: 12, weight: .bold).monospacedDigit())
                }
                .foregroundStyle(asks > 0 ? AgentMapStyle.color(.needsYou) : AgentMapStyle.labelDim)
                .modifier(TopBarChip(on: asks > 0, tint: AgentMapStyle.color(.needsYou)))
                .fixedSize()
            }
            .buttonStyle(.plain).clickCursor()
            .help(asks == 0 ? "Nothing needs you" : "Travel to the next request")
            .accessibilityLabel("Needs you, \(asks)")
            topButton("PRs \(model.viewerPrs.rows.count)", key: "⌘P", on: tab == .prs, help: "Pull requests and the sessions watching them") {
                run(.prs, current)
            }
            designsTopButton(on: tab == .designs, unseen: model.designs.unseenCount) { run(.designs, current) }
            topButton("Tickets", key: "⌘⇧T", on: tab == .tickets, help: "Beads and Linear tickets, and the sessions on them") {
                run(.tickets, current)
            }
            topButton("Assistant", key: "⌘J", on: tab == .assistant, help: "Ask the assistant about the selection") {
                run(.assistant, current)
            }
        }
        .padding(.horizontal, 20).frame(height: 52)
        .background(AgentMapStyle.canvas.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
    }

    private func projectFilterMenu(_ groups: [MapProjects.Group]) -> some View {
        AgentMapProjectPicker(
            groups: groups,
            project: Binding(get: { model.agentMapProject }, set: { model.agentMapProject = $0 }),
            origin: Binding(get: { model.agentMapOrigin }, set: { model.agentMapOrigin = $0 }),
            showOriginTethers: $showOriginTethers,
            followSidebar: $followSidebarProject,
            sidebarProject: model.agentMapSidebarProject,
            fallbackOriginTitle: { id in
                model.sessions.first { $0.id == id }?.title
            }
        )
    }

    private func topButton(_ title: String, key: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12, weight: on ? .semibold : .regular)).foregroundStyle(AgentMapStyle.label)
                Text(key).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
            }
            .modifier(TopBarChip(on: on, tint: .white))
            .fixedSize()
        }
        .buttonStyle(.plain).clickCursor().help("\(help) (\(key))")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func designsTopButton(on: Bool, unseen: Int, action: @escaping () -> Void) -> some View {
        let hasUnseen = unseen > 0
        let help = hasUnseen
            ? "\(unseen) new or updated design\(unseen == 1 ? "" : "s") to review (⌘D)"
            : "Design docs over the map (⌘D)"
        return Button(action: action) {
            HStack(spacing: 6) {
                if hasUnseen {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                }
                Text("Designs")
                    .font(.system(size: 12, weight: on || hasUnseen ? .semibold : .regular))
                    .foregroundStyle(hasUnseen ? Color.accentColor : AgentMapStyle.label)
                if hasUnseen {
                    Text("\(unseen)")
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
                Text("⌘D").font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
            }
            .modifier(TopBarChip(on: on || hasUnseen, tint: hasUnseen ? Color.accentColor : .white))
            .fixedSize()
        }
        .buttonStyle(.plain).clickCursor().help(help)
        .accessibilityLabel(hasUnseen ? "Designs, \(unseen) to review" : "Designs")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Search: the ⌘K palette finds sessions, chains, PRs and History (juancode-l4im.63), and a
    /// pick comes back as `.go`; ⌘F stays the terminal's find.
    private var searchButton: some View {
        Button { model.showingJumpPalette = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11))
                Text("Search…").font(.system(size: 12))
                Spacer(minLength: 0)
                Text("⌘K").font(.system(size: 10.5))
            }
            .foregroundStyle(AgentMapStyle.labelDim)
            .padding(.horizontal, 10).frame(minWidth: 110, idealWidth: 160, maxWidth: 160).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help("Find a session, chain or PR (⌘K)")
    }

    /// A Find hit: a session is travelled to and selected, a chain flown to like a sidebar
    /// chain card, a PR selected in the PRs panel (its watcher gets the chip), a session kept
    /// off the field opened in the map's History, selected there (Show on map brings it back).
    private func find(_ hit: MapFind.Hit, _ f: Frame) {
        switch hit {
        case let .session(id, _): travel(id, f)
        case let .chain(slug, _): follow(.chain(slug), f)
        case let .pr(id, _, _):
            panel = .prs
            selectedPr = id
            focused = true
        case let .offMap(id, _):
            panel = nil
            model.designs.shown = nil
            historyHollow = ""
            selected = id
            focused = true
        }
    }

    /// A top-bar action, from its button, the View menu or a routed shortcut.
    private func run(_ command: AgentMapCommand, _ f: Frame) {
        switch command {
        case .find: model.showingJumpPalette = true
        case let .go(hit): find(hit, f)
        case .needsYou:
            // Each press travels to the next request, in the rail's order.
            let asks = MapAttention.requests(f.map).map(\.id).filter { f.byId[$0] != nil }
            guard !asks.isEmpty else { return }
            travel(selected.flatMap(asks.firstIndex(of:)).map { asks[($0 + 1) % asks.count] } ?? asks[0], f)
        case .prs: toggle(.prs)
        case .assistant: toggle(.assistant)
        case .showAssistant: panel = .assistant
        case let .compose(addTask): compose(addTask: addTask)
        case .tickets: toggle(.tickets)
        case let .terminal(sessionId):
            // A successor stands for its lineage, as everywhere on the map.
            guard let id = f.map.sessions.first(where: { $0.id == sessionId || $0.predecessors.contains(sessionId) })?.id,
                  let p = f.byId[id] else { return }
            openTerminal(id)
            if !f.onScreen(id) { fly(to: f.cam.centred(on: p.center, in: f.size), from: f.cam, in: f.size) }
        case .designs:
            // Open: back to the map. Else the Designs tab, with the last design reopened over the
            // map (juancode-l4im.24 draws it as one canvas); with none yet, the tab lists docs to pick.
            if (panel ?? (model.designs.shown != nil ? .designs : nil)) == .designs {
                closePanel()
            } else {
                panel = .designs
                if model.designs.shown == nil, let lastDesign { model.designs.shown = lastDesign }
            }
        }
    }

    /// The work composer aimed at what the map shows: Flow A for the focused chain on ⌘⇧N,
    /// Flow B beside a selected chained pebble, else Flow C in the focused or filtered project.
    private func compose(addTask: Bool, territory: String? = nil) {
        let chainOfSelected = selected.flatMap { model.chain(of: .session, ref: $0)?.slug }
        var focusedChain: String?, focusedProject: String?
        switch focusScope {
        case let .chains(c) where c.count == 1: focusedChain = c.first
        case let .project(p): focusedProject = p
        default: break
        }
        if addTask, let slug = focusedChain ?? chainOfSelected {
            model.openMapComposer(.addTask(chain: slug, selected: chainOfSelected == slug ? selected : nil))
        } else if territory == nil, let s = selected, chainOfSelected != nil {
            model.openMapComposer(.startInChain(session: s, sibling: NSEvent.modifierFlags.contains(.option)))
        } else {
            model.openMapComposer(.new(project: model.composerProject(
                preferring: [territory ?? focusedProject, model.agentMapProject])))
        }
    }

    /// A top-bar tab: opens it in the right panel, or closes the panel when it is the open one.
    private func toggle(_ t: MapPanelTab) {
        if (panel ?? (model.designs.shown != nil ? .designs : nil)) == t { closePanel() } else { panel = t }
    }

    private static let panelFill = Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.96)

    /// Where the selection sits: chains, its dispatcher, itself.
    private func crumbView(_ crumb: [String]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(crumb.enumerated()), id: \.offset) { i, part in
                if i > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(AgentMapStyle.labelDim) }
                Text(part).font(.system(size: 11.5, weight: i == crumb.count - 1 ? .semibold : .regular))
                    .foregroundStyle(i == crumb.count - 1 ? AgentMapStyle.label : AgentMapStyle.labelDim).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }

    /// The session the current action is read for, and whether it is live: a state change rereads.
    private var actionKey: String? {
        guard let id = hovered ?? selected else { return nil }
        let live = model.activities[id] == .busy
        return "\(id)\n\(live)"
    }

    private func readAction(_ key: String?) async {
        guard let id = key?.split(separator: "\n").first.map(String.init),
              !pushesToolRecords || live.records[id] == nil,
              let rows = try? await model.core.recentToolRecords(sessionId: id), !Task.isCancelled else { return }
        live.apply(id, rows)
    }

    /// Whether the daemon pushes tool rows; an older one, which outlives the app, is polled.
    private var pushesToolRecords: Bool { model.core.info.has("toolRecords") }

    /// The latest tool for `id`, once a push or a read has given its rows.
    private func actionLabel(_ id: String) -> String? {
        live.action(id, live: model.activities[id] == .busy)?.label()
    }

    /// The picked PR beside its watcher: #N, title and an x that drops the pick.
    private func selectedPrChip(_ r: MapPrRow) -> some View {
        HStack(spacing: 6) {
            Text("#\(r.pr.number) \(r.pr.title)").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                .foregroundStyle(AgentMapStyle.label).frame(maxWidth: 220)
            MapCloseButton(glyph: 9, side: 20) { selectedPr = nil }
                .foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                .help("Drop the PR pick").accessibilityLabel("Drop the PR pick")
        }
        .padding(.horizontal, 8).frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(AgentMapStyle.canvas))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.45)))
    }

    /// Names the hovered session, its state and its latest tool. No delay, no motion.
    private func hoverChip(_ s: MapSession, project: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(s.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
            if let project {
                ProjectAccentLabel(project: project).font(.system(size: 10.5))
            }
            Text([AgentMapStyle.name(s.status.state), s.role].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            if let tool = actionLabel(s.id) {
                Text(tool).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
            }
        }
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Self.panelFill))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.1)))
    }

    /// Height of the bottom-trailing minimap + zoom pill stack, padding included.
    nonisolated static let bottomChromeHeight: CGFloat = 146

    /// The bottom-left stack's room: beside the minimap and zoom pill (200 pt wide), or on a
    /// map too narrow for that, the full width lifted over them (juancode-l4im.38).
    static func legendSpace(_ mapWidth: Double) -> (width: Double, lift: Double) {
        mapWidth - 200 >= 300 ? (mapWidth - 200, 0) : (mapWidth, bottomChromeHeight)
    }

    /// A request outside the viewport: one click travels there, Esc comes back.
    private func edgeChip(_ s: MapSession, toward p: CGPoint, in size: CGSize, chain: String?,
                          travel: @escaping () -> Void) -> some View {
        let amber = AgentMapStyle.color(.needsYou)
        return Button(action: travel) {
            HStack(spacing: 7) {
                Canvas { ctx, sz in
                    PebbleArt.draw(&ctx, status: s.status, provider: s.provider,
                                   at: CGPoint(x: sz.width / 2, y: sz.height / 2), diameter: 16)
                }
                .frame(width: 20, height: 20)
                Text(s.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(amber).lineLimit(1)
                if let chain { Text(chain).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1) }
                Image(systemName: AgentMapChrome.directionArrow(toward: p, in: size))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(amber)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(amber.opacity(0.14)))
            .overlay(Capsule().strokeBorder(amber.opacity(0.7)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).clickCursor()
        .help("Go to \(s.title) (Esc comes back)")
        .accessibilityLabel("\(s.title) needs you\(chain.map { ", \($0)" } ?? ""). Go to it")
    }

    /// Which part of the map a canvas draws (juancode-3rvh.4). The field redraws only when the
    /// scene, camera or selection changes; only `moving` ticks with the timeline, so a few
    /// breathing pebbles no longer repaint hundreds of still ones 30 times a second.
    enum Layer {
        /// Everything, back to front (one canvas: tests, renders).
        case all
        /// Territories, grounds, origin tethers and hollows. Nothing pointer-driven reaches it, so
        /// a hover never re-runs its ground paths (juancode-m3mt.40); cell walls replace it later.
        case ground
        /// Links, kept seats and every pebble not in `moving`.
        case field
        /// Only the pebbles in `moving`.
        case moving
        /// Labels, selection brackets and the PR watch, over everything.
        case top
    }

    /// The whole map, back to front: grounds, hollows, labels, pebbles, selection.
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, scene: AgentMapScene, camera cam: AgentMapCamera,
                     context: [String: Double], time: Double?, selected: String? = nil, hovered: String? = nil,
                     spotlight: MapState? = nil, watch: (session: String, prKey: String)? = nil,
                     focus: Set<String>? = nil, motion: [String: PebbleMotion.Change] = [:],
                     shakes: [String: Date] = [:],
                     flowPlan: LinkFlowPlan? = nil,
                     now: Date = Date(), truncated: MapTruncatedLabels? = nil, layer: Layer = .all,
                     moving: Set<String> = [], highlight: HighlightEase = HighlightEase(),
                     reduceMotion: Bool = false, showOriginTethers: Bool = true,
                     originFocus: Set<String>? = nil, shelfRects: MapShelfRects? = nil,
                     labelPlan: MapLabelPlan? = nil, labelTarget: AgentMapScene? = nil, labelRecording: Bool = false) {
        let world = CGAffineTransform(a: cam.zoom, b: 0, c: 0, d: cam.zoom, tx: cam.offset.x, ty: cam.offset.y)
        let view = CGRect(origin: .zero, size: size).insetBy(dx: -80, dy: -80)
        let ground = layer == .all || layer == .ground
        let back = layer == .all || layer == .field, front = layer == .all || layer == .top
        // Provider marks resolve at most once per provider per frame, not per pebble (juancode-m3mt.28).
        var marks: [ProviderId: GraphicsContext.ResolvedImage] = [:]
        let plan = flowPlan ?? LinkFlowPlan.build(scene: scene, focusId: hovered ?? selected, chainFocus: focus,
                                                  recentlyFinished: [], animate: !reduceMotion)
        if ground {
            AgentMapChrome.drawTerritories(&ctx, scene: scene, camera: cam, view: view, rects: shelfRects)
            let worldView = CGRect(x: (view.minX - cam.offset.x) / cam.zoom, y: (view.minY - cam.offset.y) / cam.zoom,
                                   width: view.width / cam.zoom, height: view.height / cam.zoom)
            for g in scene.grounds where g.bounds.intersects(worldView) {
                let p = g.path.applying(world)
                ctx.fill(p, with: .color(g.isChain ? AgentMapStyle.chainGround : AgentMapStyle.groupGround))
                ctx.stroke(p, with: .color(g.project.map { AgentMapStyle.project($0).opacity(0.3) } ?? AgentMapStyle.groundEdge), lineWidth: 1)
                // A focused chain's edge lights up crisp warm neutral (#ECE9E3) with a short ping; one it leaves fades out.
                guard let slug = g.chain, highlight.focusChains.contains(slug) || highlight.fromChains.contains(slug) else { continue }
                let t = highlight.focus(at: now), on = highlight.focusChains.contains(slug), k = on ? t : 1 - t
                ctx.stroke(p, with: .color(AgentMapStyle.leadRing.opacity(0.55 * k * highlight.strength)), lineWidth: 1.5)
                if t < 1, on {
                    ctx.stroke(p, with: .color(AgentMapStyle.leadRing.opacity(0.2 * (1 - t))), lineWidth: 1.5 + 8 * t)
                }
            }
            let origins = scene.originAnchors.filter { showOriginTethers || originFocus?.contains($0.id) == true }
            if !origins.isEmpty {
                AgentMapOriginTethers.draw(&ctx, anchors: origins, camera: cam,
                                           highlightedOrigins: originFocus, view: view)
            }
            for h in scene.hollows {
                let c = cam.toScreen(h.center), r = h.radius * cam.zoom
                guard view.intersects(CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) else { continue }
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(AgentMapStyle.hollow))
            }
        }
        if back {
            drawLinks(&ctx, scene: scene, camera: cam, selected: selected, hovered: hovered,
                      flowPlan: plan, animated: !reduceMotion, view: view)
            // Leavers shrink with the tween and are faded out by 0.6 of it (juancode-m3mt.10).
            if !scene.leavers.isEmpty, marks.isEmpty { marks = PebbleArt.resolveMarks(ctx) }
            for p in scene.leavers {
                let c = cam.toScreen(p.center), d = p.screenDiameter(cam)
                guard d > 0.5, view.contains(c) else { continue }
                var g = ctx
                g.opacity *= max(0, 1 - (p.leaving ?? 0) / 0.6)
                PebbleArt.draw(&g, status: p.session.status, provider: p.session.provider,
                               lead: p.session.isDispatcher || p.session.role == "orchestrator", at: c, diameter: d,
                               marks: marks)
            }
        }
        if (layer == .moving || layer == .all), let time, !reduceMotion {
            drawLinkFlows(&ctx, scene: scene, camera: cam, time: time, flowPlan: plan,
                          view: view)
        }
        // A layout tween places its labels once, on the scene it lands in, then only translates them:
        // a dry pass of the top layer into a context that draws nothing records the placement.
        if front, let labelPlan, !labelRecording, labelPlan.decisions == nil, let labelTarget {
            labelPlan.decisions = [:]
            var dry = ctx
            dry.clip(to: Path())
            draw(&dry, size: size, scene: labelTarget, camera: cam, context: context, time: nil, selected: selected,
                 hovered: hovered, spotlight: spotlight, watch: watch, focus: focus, flowPlan: flowPlan, now: now,
                 layer: .top, highlight: highlight, reduceMotion: reduceMotion, showOriginTethers: showOriginTethers,
                 originFocus: originFocus, labelPlan: labelPlan, labelRecording: true)
        }
        let s = cam.pebbleScale
        let labels = cam.zoom >= AgentMapCamera.labelZoom
        // Session labels wait until every pebble is drawn, so the placer knows them all.
        var pebbleLabels: [(id: String, text: String, detail: String?, at: CGPoint, bold: Bool, opacity: Double, first: Bool)] = []
        var pebbleRects: [CGRect] = []
        // An archived session's seat stays reserved; a small ring says so until Tidy.
        if back {
            for k in scene.kept {
                let c = cam.toScreen(k), r = max(2.5, 4 * s)
                guard view.contains(c) else { continue }
                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                           with: .color(AgentMapStyle.labelDim), lineWidth: 1)
                if labels {
                    ctx.draw(Text("seat kept").font(.system(size: 9)).foregroundColor(AgentMapStyle.labelDim),
                             at: CGPoint(x: c.x, y: c.y + r + 3), anchor: .top)
                }
            }
        }
        if layer != .ground, layer != .moving || !moving.isEmpty {
            if marks.isEmpty, layer != .top { marks = PebbleArt.resolveMarks(ctx) }
            for p in scene.pebbles {
                let isMoving = moving.contains(p.session.id)
                if layer == .moving, !isMoving { continue }
                let c = cam.toScreen(p.center)
                guard view.contains(c) else { continue }
                // The top layer only needs where the pebble sits, for its label and brackets.
                let paint = layer == .all || layer == .moving || layer == .field && !isMoving
                var pctx = ctx
                let status = p.session.status
                let full = p.screenDiameter(cam)
                // On a compacted scene a shell keeps to its packed seat's size, so it shrinks with its hollow.
                let shellD = p.compacted == nil ? PebbleLayout.pebble / PebbleLayout.phi * s
                    : max(PebbleLayout.pebble / PebbleLayout.phi * s, full / PebbleLayout.phi * (1 - MapCompaction.weight(cam.zoom)))
                var d = PebbleMotion.isShell(status) ? shellD : full
                let change = motion[p.session.id]
                let k = change?.progress(at: now)
                let phase = Double(abs(p.session.seatKey.hashValue % 1000)) / 1000
                let lead = p.session.isDispatcher || p.session.role == "orchestrator"
                let shake = shakes[p.session.id].flatMap { PebbleMotion.shakeProgress(since: $0, at: now) }
                // Outside the lens: unrelated work to 25%, Needs you held at 70% (juancode-tsoj.5).
                let level = { (f: Set<String>?) -> Double in
                    guard let f, !f.contains(p.session.id) else { return 1 }
                    return status.state == .needsYou ? MapFocusScope.needsYouOutside : MapFocusScope.dimmed
                }
                let ft = highlight.focus(at: now)
                let lens = level(highlight.from) * (1 - ft) + level(focus) * ft
                let opacity = MapAttention.faded(status.state, spotlight: spotlight) ? 0.32
                    : 1 - (1 - lens) * highlight.strength
                pctx.opacity *= opacity
                var art = pctx
                if let change, let k {
                    switch change.kind {
                    case .settle:
                        d *= 1.18 - 0.18 * k
                        art.opacity *= k
                    case .shrink, .fade:
                        if change.kind == .shrink { d = full + (shellD - full) * k }
                        var old = pctx
                        old.opacity *= 1 - k
                        if paint {
                            PebbleArt.draw(&old, status: change.from, provider: p.session.provider, lead: lead, at: c, diameter: d,
                                           marks: marks)
                        }
                        art.opacity *= k
                    }
                }
                if paint {
                    PebbleArt.draw(&art, status: status, provider: p.session.provider, lead: lead, at: c, diameter: d,
                                   time: PebbleMotion.loops(status.state) && !reduceMotion
                                       && (level(focus) == 1 || status.state == .needsYou) ? time : nil, phase: phase,
                                   shake: reduceMotion ? nil : shake, marks: marks)
                }
                if paint, p.session.isDispatcher { PebbleArt.forkBadge(&pctx, on: c, diameter: d) }
                // The context hairline under every live session; it turns warm at 85%.
                var below = c.y + d / 2 + 4 * s
                if !status.processGone, let f = context[p.session.id] {
                    let w = d * 0.55, x = c.x - w / 2, h = max(1, 2 * s)
                    if paint {
                        pctx.fill(Path(CGRect(x: x, y: below, width: w, height: h)), with: .color(.white.opacity(0.14)))
                        pctx.fill(Path(CGRect(x: x, y: below, width: w * min(max(f, 0), 1), height: h)),
                                  with: .color(f >= AgentMapStyle.contextWarning ? AgentMapStyle.color(.needsYou) : .white.opacity(0.75)))
                    }
                    // Up close the figure sits beside the hairline ('States and motion', Context usage).
                    if labels, front {
                        pctx.draw(Text("\(Int((min(max(f, 0), 1) * 100).rounded()))%").font(.system(size: 9).monospacedDigit())
                                    .foregroundColor(f >= AgentMapStyle.contextWarning ? AgentMapStyle.color(.needsYou) : AgentMapStyle.labelDim),
                                  at: CGPoint(x: x + w + 3, y: below + h / 2), anchor: .leading)
                    }
                    below += h
                }
                // Up close each pebble carries its number above-left ('Dispatch and handoff').
                if labels, front, p.number > 0 {
                    pctx.draw(Text(Self.seatNumber(p.number)).font(.system(size: 9).monospacedDigit()).foregroundColor(AgentMapStyle.labelDim),
                              at: CGPoint(x: c.x - d / 2 - 1, y: c.y - d / 2 + 1), anchor: .bottomTrailing)
                }
                if paint, !p.session.predecessors.isEmpty { dockedShell(&pctx, on: c, diameter: d, scale: s) }
                if front {
                    let isSelected = p.session.id == selected
                    // The whole pebble, its fork badge and a docked shell with its chevrons keep labels off.
                    pebbleRects.append(CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
                    if !p.session.predecessors.isEmpty {
                        let shell = PebbleLayout.rim * s
                        pebbleRects.append(CGRect(x: c.x - d / 2 - shell * 0.7, y: c.y - d * 0.3, width: shell, height: d * 0.3 + shell))
                    }
                    // A dispatcher with a hollow is named on it at every zoom; one whose children are all
                    // groups is named under its pebble, with its number and role ("14 · Orchestrator").
                    if isSelected || labels && !(p.session.isDispatcher && p.hasHollow) {
                        let detail = p.session.isDispatcher
                            ? "\(Self.seatNumber(p.number)) · \((p.session.role ?? "dispatcher").capitalized)" : nil
                        pebbleLabels.append((p.session.id, p.session.title.count > 24 ? String(p.session.title.prefix(23)) + "…" : p.session.title, detail,
                                             CGPoint(x: c.x, y: below + 3), p.session.isDispatcher || isSelected, opacity, isSelected))
                    }
                    if isSelected || p.session.id == watch?.session {
                        brackets(&ctx, around: c, diameter: d, progress: isSelected ? highlight.select(at: now) : 1)
                    }
                }
            }
        }
        guard front else { return }
        let docked = AgentMapChrome.drawDocked(&ctx, scene: scene, camera: cam, view: view, shelfRects: shelfRects)
        drawLabels(&ctx, scene: scene, camera: cam, view: view, pebbleRects: pebbleRects + docked, truncated: truncated,
                   plan: labelPlan, recording: labelRecording, now: now,
                   pebbleLabels: pebbleLabels.sorted { ($0.first ? 0 : $0.bold ? 1 : 2) < ($1.first ? 0 : $1.bold ? 1 : 2) })
        // A PR picked in the PRs panel shows its own watch link only.
        drawPrWatch(&ctx, scene: scene, camera: cam, selected: watch?.session ?? selected, only: watch?.prKey)
    }

    /// Every floating label, placed so none crosses another, a pebble or a docked tab
    /// (juancode-l4im.29): "N solo sessions", then session labels; one that fits nowhere is
    /// truncated, and one that still fits nowhere is left out (its pebble's hover shows it).
    static func drawLabels(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera, view: CGRect,
                           pebbleRects: [CGRect], truncated: MapTruncatedLabels? = nil,
                           plan: MapLabelPlan? = nil, recording: Bool = false, now: Date = Date(),
                           pebbleLabels: [(id: String, text: String, detail: String?, at: CGPoint, bold: Bool, opacity: Double, first: Bool)]) {
        var placer = MapLabelPlacer(obstacles: pebbleRects)
        if !recording { truncated?.labels = [] }
        // Mid-tween the target's placement is replayed at the drawn anchors instead of re-placed (juancode-m3mt.13).
        let replay = recording ? nil : plan?.decisions
        func put(_ key: String, _ text: String, detail: String?, at: CGPoint, anchor: UnitPoint, font: Font, color: Color,
                 opacity: Double = 1, detailColor: Color = AgentMapStyle.labelDim) {
            let held = replay?[key]
            if replay != nil, held == nil { return }
            let sub = detail.map { ctx.resolve(Text($0).font(.system(size: 10)).foregroundColor(detailColor)) }
            let subSize = sub?.measure(in: CGSize(width: 1000, height: 100)) ?? .zero
            let variants = [text] + MapLabelPlacer.shorter(text)
            for i in held.map({ [$0.variant] }) ?? Array(variants.indices) {
                let t = variants[min(i, variants.count - 1)]
                let main = ctx.resolve(Text(t).font(font).foregroundColor(color))
                let m = main.measure(in: CGSize(width: 1000, height: 100))
                let size = CGSize(width: max(m.width, subSize.width), height: m.height + subSize.height)
                let r: CGRect
                if let held {
                    r = CGRect(x: at.x - anchor.x * size.width + held.dx, y: at.y - anchor.y * size.height + held.dy,
                               width: size.width, height: size.height)
                } else if let placed = placer.place(size, at: at, ax: anchor.x, ay: anchor.y) {
                    r = placed
                    if recording {
                        plan?.decisions?[key] = .init(variant: i, dx: r.minX - (at.x - anchor.x * size.width),
                                                      dy: r.minY - (at.y - anchor.y * size.height))
                    }
                } else { continue }
                if recording { return }
                var c = ctx
                c.opacity = opacity
                // A dark halo keeps link lines and ground edges from cutting through the letters (owner, 2026-12-13).
                c.addFilter(.shadow(color: AgentMapStyle.canvas, radius: 2.5))
                c.addFilter(.shadow(color: AgentMapStyle.canvas, radius: 1))
                c.draw(main, at: CGPoint(x: r.minX + anchor.x * r.width, y: r.minY), anchor: UnitPoint(x: anchor.x, y: 0))
                if let sub { c.draw(sub, at: CGPoint(x: r.minX + anchor.x * r.width, y: r.minY + m.height), anchor: UnitPoint(x: anchor.x, y: 0)) }
                if i > 0 { truncated?.labels.append(.init(text: text, rect: r)) }
                return
            }
        }
        let soloOpacity = AgentMapCamera.soloLabelOpacity(cam.zoom)
        if soloOpacity > 0 {
            for (i, l) in scene.labels.enumerated() {
                let at = cam.toScreen(l.at)
                guard view.contains(at) else { continue }
                put("solo:\(i)", l.text, detail: nil, at: at, anchor: .bottom,
                    font: .system(size: 12, weight: .medium),
                    color: AgentMapStyle.label.opacity(0.8), opacity: soloOpacity)
            }
        }
        for l in pebbleLabels {
            put(l.id, l.text, detail: l.detail, at: l.at, anchor: .top,
                font: .system(size: 10.5, weight: l.bold ? .semibold : .regular), color: AgentMapStyle.label,
                opacity: l.opacity * (plan?.fade(l.id, at: now) ?? 1))
        }
    }

    /// "01", "14", "137": the frame pads to two digits.
    static func seatNumber(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

    /// Corner brackets that close in onto the selected pebble as `progress` runs to 1.
    static func brackets(_ ctx: inout GraphicsContext, around c: CGPoint, diameter d: Double, progress t: Double = 1) {
        let h = d / 2 + 6 + 10 * (1 - t), arm = max(5, d * 0.22)
        var p = Path()
        for (sx, sy) in [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)] {
            let corner = CGPoint(x: c.x + sx * h, y: c.y + sy * h)
            p.move(to: CGPoint(x: corner.x - sx * arm, y: corner.y))
            p.addLine(to: corner)
            p.addLine(to: CGPoint(x: corner.x, y: corner.y - sy * arm))
        }
        ctx.stroke(p, with: .color(.white.opacity(0.9 * t)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }
}

/// What a key-gated map layer draws from (juancode-m3mt.40): the ground layer, and with the
/// highlight fields left at their defaults, the minimap.
private struct GroundKey: Equatable, Sendable {
    var cache: ObjectIdentifier
    /// Bumps on every scene, compacted or tween-frame build, so a new scene always redraws.
    var builds: Int
    var cam: AgentMapCamera
    var size: CGSize
    var flying: CameraFlight?
    var ticking: Bool
    var focusChains: Set<String> = []
    var fromChains: Set<String> = []
    var focusAt: Date?
    var strength = 1.0
    var originFocus: Set<String>?
    var showOriginTethers = true
}

/// Where the selection brackets and the chain focus are in their eases (juancode-l4im.59).
/// A nil start (Reduce Motion, or nothing to ease) is already done.
struct HighlightEase {
    static let selectDuration: TimeInterval = 0.22
    static let focusDuration: TimeInterval = 0.32
    var selectedAt: Date?
    var focusAt: Date?
    /// The chains the lens lights now, and those lit before it with its sessions, faded from.
    var focusChains: Set<String> = []
    var fromChains: Set<String> = []
    var from: Set<String>?
    /// 1 for a focus, 0.5 for a hovered preview.
    var strength = 1.0

    func select(at now: Date) -> Double { Self.progress(selectedAt, now, Self.selectDuration) }
    func focus(at now: Date) -> Double { Self.progress(focusAt, now, Self.focusDuration) }

    /// Ease-out cubic over `duration` from `start`.
    static func progress(_ start: Date?, _ now: Date, _ duration: TimeInterval) -> Double {
        guard let start else { return 1 }
        let x = min(max(now.timeIntervalSince(start) / duration, 0), 1)
        return 1 - pow(1 - x, 3)
    }
}

/// Where every floating label sat on a layout tween's target, so the tween translates them with
/// their pebbles instead of re-placing them each frame (juancode-m3mt.13). Filled by one dry
/// pass on the first frame; a plain box like `MapTruncatedLabels`.
final class MapLabelPlan {
    struct Decision { let variant: Int; let dx: Double; let dy: Double }
    let start: Date
    let duration: TimeInterval
    /// Sessions new in this tween: their labels fade in over its last third.
    let arriving: Set<String>
    /// By label key; nil until the dry pass runs.
    var decisions: [String: Decision]?

    init(start: Date, duration: TimeInterval, arriving: Set<String>) {
        self.start = start
        self.duration = duration
        self.arriving = arriving
    }

    func fade(_ id: String, at now: Date) -> Double {
        arriving.contains(id) ? MapLabelPlacer.arrivalFade(now.timeIntervalSince(start) / duration) : 1
    }
}

/// Labels the last draw truncated, with their full text, for the hover (juancode-l4im.48).
/// A plain box, not observed: the draw fills it without asking for another draw.
final class MapTruncatedLabels {
    struct Label: Equatable { let text: String; let rect: CGRect }
    var labels: [Label] = []
}

/// Zoom out, the level, zoom in, Fit: steps by √φ. The designs canvas over the map
/// (juancode-l4im.24) uses it too.
struct AgentMapZoomPill: View {
    let camera: AgentMapCamera
    let size: CGSize
    let set: (AgentMapCamera) -> Void
    var fitHelp = "Show every session"
    /// Carries a point between zooms (`AgentMapLayoutCache.carry`); unchanged on an uncompacted canvas.
    var carry: MapCarry = { p, _, _ in p }
    let fit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { step(false) } label: { Image(systemName: "minus") }.help("Zoom out").accessibilityLabel("Zoom out")
            Text("\(Int((camera.zoom * 100).rounded()))%").font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(AgentMapStyle.label).frame(minWidth: 40)
            Button { step(true) } label: { Image(systemName: "plus") }.help("Zoom in").accessibilityLabel("Zoom in")
            Divider().frame(height: 14)
            Button("Fit", action: fit).help(fitHelp)
        }
        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(AgentMapStyle.labelDim)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    private func step(_ up: Bool) {
        camera.stepped(up, in: size, carry: carry).map(set)
    }
}

/// The whole map in miniature with the viewport outlined; click or drag to move there.
/// `draw` paints the marks under the world → minimap transform; the designs canvas passes
/// its frames (juancode-l4im.24).
struct AgentMapMinimap: View {
    let bounds: CGRect
    let camera: AgentMapCamera
    let viewSize: CGSize
    let moveTo: (CGPoint) -> Void
    let draw: (inout GraphicsContext, CGAffineTransform) -> Void

    init(bounds: CGRect, camera: AgentMapCamera, viewSize: CGSize, moveTo: @escaping (CGPoint) -> Void,
         draw: @escaping (inout GraphicsContext, CGAffineTransform) -> Void) {
        (self.bounds, self.camera, self.viewSize, self.moveTo, self.draw) = (bounds, camera, viewSize, moveTo, draw)
    }

    init(scene: AgentMapScene, camera: AgentMapCamera, viewSize: CGSize, moveTo: @escaping (CGPoint) -> Void) {
        self.init(bounds: scene.bounds, camera: camera, viewSize: viewSize, moveTo: moveTo) { ctx, t in
            PerfMonitor.record(.mapMinimapDraw)
            for g in scene.grounds { ctx.fill(g.path.applying(t), with: .color(.white.opacity(0.05))) }
            for p in scene.pebbles + scene.leavers {
                let c = p.center.applying(t)
                let r = max(p.session.status.state == .needsYou ? 2.6 : 1.3, p.diameter / 2 * t.a)
                var g = ctx
                // Leavers fade out by 0.6 of the tween, as on the map (juancode-m3mt.10).
                if let k = p.leaving { g.opacity *= max(0, 1 - k / 0.6) }
                g.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                       with: .color(AgentMapStyle.color(p.session.status.state)))
            }
        }
    }

    private static let size = CGSize(width: 168, height: 104)

    /// World → minimap: the bounds fitted with a small margin.
    private var fit: (scale: Double, x: Double, y: Double) {
        let b = bounds, m = 6.0
        let k = min((Self.size.width - 2 * m) / max(b.width, 1), (Self.size.height - 2 * m) / max(b.height, 1))
        return (k, Self.size.width / 2 - b.midX * k, Self.size.height / 2 - b.midY * k)
    }

    var body: some View {
        let f = fit
        Canvas { ctx, _ in
            let t = CGAffineTransform(a: f.scale, b: 0, c: 0, d: f.scale, tx: f.x, ty: f.y)
            draw(&ctx, t)
            let a = camera.toWorld(.zero), b = camera.toWorld(CGPoint(x: viewSize.width, y: viewSize.height))
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).applying(t)
                .intersection(CGRect(origin: .zero, size: Self.size).insetBy(dx: 1, dy: 1))
            if !rect.isNull { ctx.stroke(Path(rect), with: .color(.white.opacity(0.85)), lineWidth: 1) }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.1)))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            moveTo(CGPoint(x: (v.location.x - f.x) / f.scale, y: (v.location.y - f.y) / f.scale))
        })
        .accessibilityLabel("Minimap")
    }
}

/// The state tally: every state with its glyph, name and count. Clicking a state
/// spotlights it; clicking it again clears.
struct AgentMapTally: View {
    let tally: [MapState: Int]
    var spotlight: Binding<MapState?> = .constant(nil)
    /// False on a narrow map: glyph and count only (the name stays in help and VoiceOver).
    var names = true
    /// Narrowest: zero states drop out (the spotlit one stays so it can be cleared) and whole
    /// items wrap onto more rows rather than run under the minimap or off the map.
    var hideZero = false
    @State private var showingKey = false

    var body: some View {
        Group {
            if hideZero {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 4, alignment: .leading)],
                          alignment: .leading, spacing: 4) { items; keyButton }
            } else {
                HStack(spacing: names ? 14 : 8) { items; keyButton }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    /// Opens the Key: each state's ring form and colour side by side.
    private var keyButton: some View {
        Button { showingKey.toggle() } label: {
            Text("Key").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                .padding(.horizontal, 4).padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().fixedSize()
        .help("What each pebble's shape and colour mean")
        .popover(isPresented: $showingKey, arrowEdge: .top) { AgentMapPebbleKey() }
    }

    @ViewBuilder private var items: some View {
            ForEach(MapState.allCases.filter { !hideZero || (tally[$0] ?? 0) > 0 || spotlight.wrappedValue == $0 }, id: \.self) { s in
                Button { spotlight.wrappedValue = spotlight.wrappedValue == s ? nil : s } label: {
                    HStack(spacing: 6) {
                        Canvas { ctx, size in
                            PebbleArt.draw(&ctx, status: MapStatus(state: s, processGone: s == .exited),
                                           at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: 13)
                        }
                        .frame(width: 18, height: 18)
                        if names {
                            Text(AgentMapStyle.name(s)).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                        }
                        Text("\(tally[s] ?? 0)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(AgentMapStyle.label)
                    }
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(spotlight.wrappedValue == s ? Color.white.opacity(0.1) : .clear))
                    .opacity(MapAttention.faded(s, spotlight: spotlight.wrappedValue) ? 0.32 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help(spotlight.wrappedValue == s ? "Clear the spotlight" : "Spotlight \(AgentMapStyle.name(s))")
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(AgentMapStyle.name(s)) \(tally[s] ?? 0)")
                .accessibilityAddTraits(spotlight.wrappedValue == s ? .isSelected : [])
            }
    }
}

/// The link kinds' key ('Dispatch and handoff' frame's Link key, juancode-l4im.38), drawn
/// with the map's own strokes from AgentMapLinks.swift. L toggles it.
struct AgentMapLinkKey: View {
    /// False on a narrow map: swatches only (the name stays in help and VoiceOver).
    var names = true

    private enum Kind: String, CaseIterable { case dispatch = "Dispatch", handoff = "Task handoff",
                                                   successor = "Context successor", prWatch = "PR watch" }

    var body: some View {
        HStack(spacing: names ? 14 : 10) {
            ForEach(Kind.allCases, id: \.self) { k in
                HStack(spacing: 6) {
                    Canvas { ctx, size in Self.swatch(&ctx, k, size) }.frame(width: 28, height: 14)
                    if names { Text(k.rawValue).font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim) }
                }
                .fixedSize().help(k.rawValue)
                .accessibilityElement(children: .ignore).accessibilityLabel("\(k.rawValue) link")
            }
            if names {
                Text("L legend").font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim.opacity(0.7)).fixedSize()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
        .help("Link kinds (L hides)")
    }

    private static func swatch(_ ctx: inout GraphicsContext, _ k: Kind, _ size: CGSize) {
        let y = size.height / 2, ink = AgentMapView.linkInk
        var line = Path()
        line.move(to: CGPoint(x: 1, y: y))
        line.addLine(to: CGPoint(x: size.width - 3, y: y))
        switch k {
        case .dispatch:
            ctx.stroke(line, with: .color(ink), lineWidth: 1)
        case .handoff:
            ctx.stroke(line, with: .color(ink), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
        case .successor:
            PebbleArt.draw(&ctx, status: MapStatus(state: .exited, processGone: true),
                           at: CGPoint(x: 7, y: y), diameter: 11)
            AgentMapView.chevrons(&ctx, at: CGPoint(x: 19, y: y - 1), size: 12)
        case .prWatch:
            ctx.stroke(line, with: .color(ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.1, 4]))
        }
    }
}

/// What the View menu and routed shortcuts ask of the map's top bar (juancode-l4im.26).
struct HiddenAsk: Equatable {
    var id: String
    var title: String
    var project: String
}

enum AgentMapCommand: Equatable {
    case find, needsYou, prs, designs, tickets, assistant
    /// A ⌘K palette pick, travelled to on the map (juancode-l4im.63).
    case go(MapFind.Hit)
    /// Opens the Assistant tab without toggling it shut (⌃Space and the sidebar's Assistant rows).
    case showAssistant
    /// ⌘N / the top bar's + New open the work composer; ⌘⇧N (`addTask`) adds a task to the
    /// focused chain (juancode-tsoj.6).
    case compose(addTask: Bool)
    /// A session's terminal at work width (juancode-l4im.43: the PR review's 'From Agents at work' card).
    case terminal(String)
}

/// A top-bar button's chip: tinted when on.
private struct TopBarChip: ViewModifier {
    let on: Bool
    let tint: Color

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(on ? 0.10 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(on ? 0.50 : 0.1)))
    }
}

/// A project's dot and name in its accent (juancode-l4im.60): the hover chip on the map.
struct ProjectAccentLabel: View {
    let project: String
    var showsName = true

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(AgentMapStyle.project(project)).frame(width: 6, height: 6)
            if showsName { Text(MapProjects.name(project)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Project \(MapProjects.name(project))")
    }
}
