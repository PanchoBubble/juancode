import Foundation
import CoreGraphics

/// Compact geometry for the approved epic-map Map and Child tasks frames. This is independent
/// of selection and camera state. Recompute when membership, running sessions or usable width changes;
/// render and hit-test the same result, including during any caller-owned layout animation.
public enum EpicMapGeometry {
    public static let columnWidth = 264.0
    public static let rowHeight = 168.0
    public static let leadDiameter = 48.0
    public static let agentDiameter = 30.0
    public static let visibleAgents = 5
    private static let contentPadding = 12.0

    /// IDs are stable task/seat keys; sessionID is the current live session, if any. A queued
    /// task can have geometry without manufacturing a session. Children remain model ancestry.
    public struct Node: Equatable, Sendable {
        public var id: String
        public var sessionID: String?
        public var children: [Node]
        public init(id: String, sessionID: String? = nil, children: [Node] = []) {
            self.id = id; self.sessionID = sessionID; self.children = children
        }
    }

    public struct Epic: Equatable, Sendable {
        public var id: String
        public var project: String
        public var lead: Node?
        public var agents: [Node]
        public init(id: String, project: String, lead: Node? = nil, agents: [Node] = []) {
            self.id = id; self.project = project; self.lead = lead; self.agents = agents
        }
    }

    /// In the containing view's coordinates. Pass actual occupied rail widths, including the
    /// sidebar if it shares that view. Rails reserve space even while their contents change.
    public struct Viewport: Equatable, Sendable {
        public var rect: CGRect
        public init(size: CGSize, leading: Double = 0, trailing: Double = 276,
                    top: Double = 46, bottom: Double = 36) {
            let x = max(0, leading), y = max(0, top)
            rect = CGRect(x: x, y: y, width: max(0, size.width - x - max(0, trailing)),
                          height: max(0, size.height - y - max(0, bottom)))
        }
    }

    /// The only world → screen transform. Camera changes never repack the scene. Pan is an
    /// absolute screen-space translation, compatible with existing drag deltas.
    public struct Camera: Equatable, Sendable {
        public let zoom: Double
        public let pan: CGPoint
        public init(zoom: Double = 1, pan: CGPoint = .zero) {
            self.zoom = zoom.isFinite ? max(0.01, zoom) : 1
            self.pan = pan
        }
        public func screen(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * zoom + pan.x, y: point.y * zoom + pan.y)
        }
        public func world(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - pan.x) / zoom, y: (point.y - pan.y) / zoom)
        }
        public func screen(_ rect: CGRect) -> CGRect {
            CGRect(origin: screen(rect.origin), size: CGSize(width: rect.width * zoom, height: rect.height * zoom))
        }
        /// Zoom around a pointer without moving the world point under it.
        public func zoomed(to value: Double, around point: CGPoint) -> Camera {
            let z = Camera(zoom: value).zoom, anchor = world(point)
            return Camera(zoom: z, pan: CGPoint(x: point.x - anchor.x * z, y: point.y - anchor.y * z))
        }
        public func focused(on rect: CGRect, in viewport: Viewport) -> Camera {
            Camera(zoom: zoom, pan: CGPoint(x: viewport.rect.midX - rect.midX * zoom,
                                            y: viewport.rect.midY - rect.midY * zoom))
        }
    }

    public enum Target: Equatable, Sendable {
        case epic(String)
        case agent(epic: String, node: String, sessionID: String?)
        case disclosure(epic: String, node: String)
        case overflow(epic: String)
    }
    public struct Agent: Equatable, Sendable {
        public var node: Node
        public var frame: CGRect
        public var isLead: Bool
        public var disclosure: CGRect?
    }
    public struct Cluster: Equatable, Sendable {
        public var id: String
        public var project: String
        public var frame: CGRect
        public var title: CGRect
        public var metadata: CGRect
        public var agents: [Agent]
        public var overflow: CGRect?
        public var overflowCount: Int
    }
    public struct Project: Equatable, Sendable {
        public var id: String
        public var frame: CGRect
        public var title: CGRect
    }
    public struct Layout: Equatable, Sendable {
        public var clusters: [Cluster]
        public var projects: [Project]
        public var bounds: CGRect
        /// Includes descendants and hidden overflow agents, anchored to their visible disclosure.
        /// Use stable node IDs for drilldown/focus and sessionAnchors for current session IDs.
        public var anchors: [String: CGRect]
        public var sessionAnchors: [String: CGRect]

        public func fit(in viewport: Viewport) -> Camera {
            guard bounds.width > 0, bounds.height > 0 else { return Camera() }
            let z = min(1, viewport.rect.width / bounds.width, viewport.rect.height / bounds.height)
            return Camera(zoom: z).focused(on: bounds, in: viewport)
        }

        public func constrained(_ camera: Camera, in viewport: Viewport) -> Camera {
            let view = viewport.rect
            guard !bounds.isEmpty, !view.isEmpty else { return camera }
            let content = Camera(zoom: camera.zoom).screen(bounds)
            let y = content.height <= view.height ? view.midY - content.midY
                : min(view.minY - content.minY, max(view.maxY - content.maxY, camera.pan.y))
            let left = view.minX - content.minX
            let x: CGFloat
            if content.width <= view.width {
                x = view.midX - content.midX
            } else {
                // A short last row can run out of groups before the overall map's right edge.
                let top = (view.minY - y) / camera.zoom
                let bottom = (view.maxY - y) / camera.zoom
                let right = clusters.lazy.filter { $0.frame.maxY > top && $0.frame.minY < bottom }
                    .map(\.frame.maxX).max().map { ($0 + contentPadding) * camera.zoom } ?? content.maxX
                x = min(left, max(view.maxX - right, camera.pan.x))
            }
            return Camera(zoom: camera.zoom, pan: CGPoint(x: x, y: y))
        }
        /// Exact same frames as drawing; no invisible minimum hit radius that could steal a
        /// neighbor's click at low zoom. Rails clip hits, and disclosure wins over its parent.
        public func hit(at point: CGPoint, camera: Camera, viewport: Viewport) -> Target? {
            guard viewport.rect.contains(point) else { return nil }
            let p = camera.world(point)
            for c in clusters where c.frame.contains(p) {
                if c.overflow?.contains(p) == true { return .overflow(epic: c.id) }
                for a in c.agents {
                    if a.disclosure?.contains(p) == true { return .disclosure(epic: c.id, node: a.node.id) }
                    let dx = (p.x - a.frame.midX) / (a.frame.width / 2)
                    let dy = (p.y - a.frame.midY) / (a.frame.height / 2)
                    if dx * dx + dy * dy <= 1 {
                        return .agent(epic: c.id, node: a.node.id, sessionID: a.node.sessionID)
                    }
                }
                return .epic(c.id)
            }
            return nil
        }
    }

    /// Running groups and siblings come first, retaining the existing order for ties. Fixed pitches
    /// keep small resizes motionless; only crossing a whole-column boundary reflows rows.
    /// Overflow is reachable through an explicit anchor, rather than clipping live sessions.
    /// IDs must be unique within each input kind (node, session, epic).
    public static func layout(_ epics: [Epic], in viewport: Viewport, runningSessionIDs: Set<String> = []) -> Layout {
        // Precompute running nodes, epics, and projects in one bottom-up O(N) pass so
        // every sort comparator is an O(1) Set lookup instead of recursive tree walks.
        var runningNodeIDs = Set<String>()
        var runningEpicIDs = Set<String>()
        var runningProjects = Set<String>()
        if !runningSessionIDs.isEmpty {
            func markRunning(_ node: Node) -> Bool {
                var active = node.sessionID.map { runningSessionIDs.contains($0) } == true
                for child in node.children {
                    if markRunning(child) { active = true }
                }
                if active { runningNodeIDs.insert(node.id) }
                return active
            }
            for epic in epics {
                var epicRunning = false
                if let lead = epic.lead, markRunning(lead) { epicRunning = true }
                for agent in epic.agents {
                    if markRunning(agent) { epicRunning = true }
                }
                if epicRunning {
                    runningEpicIDs.insert(epic.id)
                    runningProjects.insert(epic.project)
                }
            }
        }
        let columns = max(1, Int(max(0, viewport.rect.width - 32) / columnWidth))
        let width = Double(columns) * columnWidth
        let grouped = Dictionary(grouping: epics, by: \.project)
        var out = Layout(clusters: [], projects: [], bounds: .zero, anchors: [:], sessionAnchors: [:])
        out.clusters.reserveCapacity(epics.count)
        out.projects.reserveCapacity(grouped.count)
        var y = 16.0
        func remember(_ node: Node, at rect: CGRect) {
            out.anchors[node.id] = rect
            if let id = node.sessionID { out.sessionAnchors[id] = rect }
            node.children.forEach { remember($0, at: rect) }
        }
        let projects = grouped.keys.sorted { a, b in
            let ra = runningProjects.contains(a), rb = runningProjects.contains(b)
            if ra != rb { return ra }
            return a < b
        }
        for project in projects {
            let list = grouped[project]!.sorted { a, b in
                let ra = runningEpicIDs.contains(a.id), rb = runningEpicIDs.contains(b.id)
                if ra != rb { return ra }
                return a.id < b.id
            }
            let start = y
            let title = CGRect(x: 16, y: y, width: width - 16, height: 20)
            y += 28
            var pitch = 0.0
            for (i, epic) in list.enumerated() {
                if i % columns == 0 {
                    y += pitch
                    pitch = list[i...].prefix(columns).allSatisfy { $0.agents.isEmpty } ? 112 : rowHeight
                }
                let x = 16 + Double(i % columns) * columnWidth
                let top = y
                let frame = CGRect(x: x, y: top, width: columnWidth - 24, height: pitch - 16)
                var agents: [Agent] = []
                func place(_ node: Node, x: Double, y: Double, lead: Bool) {
                    let d = lead ? leadDiameter : agentDiameter
                    let rect = CGRect(x: x, y: y, width: d, height: d)
                    let disclosure = node.children.isEmpty ? nil : CGRect(x: x, y: y + d + 2, width: d, height: 18)
                    // The node itself focuses its avatar; descendants focus the drilldown control.
                    node.children.forEach { remember($0, at: disclosure ?? rect) }
                    out.anchors[node.id] = rect
                    if let id = node.sessionID { out.sessionAnchors[id] = rect }
                    agents.append(Agent(node: node, frame: rect, isLead: lead, disclosure: disclosure))
                }
                if let lead = epic.lead { place(lead, x: x, y: top, lead: true) }
                let siblings = !runningEpicIDs.contains(epic.id) ? epic.agents : epic.agents.sorted {
                    let a = $0.sessionID.map { runningSessionIDs.contains($0) } == true
                    let b = $1.sessionID.map { runningSessionIDs.contains($0) } == true
                    if a != b { return a }
                    return runningNodeIDs.contains($0.id) && !runningNodeIDs.contains($1.id)
                }
                for (j, node) in siblings.prefix(visibleAgents).enumerated() {
                    place(node, x: x + Double(j) * 38, y: top + 76, lead: false)
                }
                let count = max(0, epic.agents.count - visibleAgents)
                let overflow: CGRect? = count > 0 ? CGRect(x: x + 190, y: top + 76, width: 30, height: 30) : nil
                if let overflow { siblings.dropFirst(visibleAgents).forEach { remember($0, at: overflow) } }
                out.clusters.append(Cluster(id: epic.id, project: project, frame: frame,
                    title: CGRect(x: x + 60, y: top, width: frame.width - 60, height: 48),
                    metadata: CGRect(x: x, y: frame.maxY - 22, width: frame.width, height: 22),
                    agents: agents, overflow: overflow, overflowCount: count))
            }
            y += pitch
            out.projects.append(Project(id: project, frame: CGRect(x: 16, y: start, width: width - 24, height: y - start), title: title))
        }
        if !out.clusters.isEmpty {
            out.bounds = out.clusters.reduce(CGRect.null) { $0.union($1.frame) }
                .insetBy(dx: -contentPadding, dy: -contentPadding)
        }
        return out
    }
}

extension EpicMapGeometry {
    /// Bridge for today's real session/chain model. Ticket-backed callers can build Epic/Node
    /// directly so queued tasks need no synthetic session. Never changes dispatch ancestry,
    /// persisted PebbleSeats, or MapNavigation. Successors retain the lineage's seat key.
    public static func epics(from map: AgentMap, projects: [String: String] = [:]) -> [Epic] {
        func node(_ session: MapSession) -> Node {
            Node(id: session.seatKey, sessionID: session.id,
                 children: session.children.map(node) + session.subchains.map(chainNode))
        }
        func chainNode(_ chain: MapChain) -> Node {
            Node(id: "chain:" + chain.slug,
                 children: chain.roots.map(node) + chain.subchains.map(chainNode))
        }
        var epics = map.chains.map { chain in
            let lead = chain.roots.first
            return Epic(id: "chain:" + chain.slug,
                        project: lead.flatMap { projects[$0.id] } ?? chain.project,
                        lead: lead.map(node),
                        agents: (lead?.children.map(node) ?? []) + (lead?.subchains.map(chainNode) ?? [])
                            + chain.roots.dropFirst().map(node) + chain.subchains.map(chainNode))
        }
        epics += map.unchained.map { session in
            Epic(id: "session:" + session.seatKey, project: projects[session.id] ?? "",
                 lead: node(session), agents: session.children.map(node) + session.subchains.map(chainNode))
        }
        return epics
    }
}
