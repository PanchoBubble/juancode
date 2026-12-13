import Foundation

/// Selection and navigation on the Agents at work map (juancode-l4im.6): who sits beside
/// whom for ← →, who dispatched whom for ↑ ↓, the location crumb, and which owner
/// requests the map must keep reachable. Pure, so selection and camera can never reorder
/// anything: they only read this.
///
/// Design: designs/pebbles-v2-fable.fig ('Overview', 'Dispatch and handoff', 'States and
/// motion' → Feedback).
public struct MapNavigation: Sendable {
    /// Session → the pebble it sits around (its recorded dispatcher, or its chain's lead).
    public private(set) var parent: [String: String] = [:]
    /// Pebble ("" for the origin) → the pebbles around it, in the layout's order.
    public private(set) var children: [String: [String]] = [:]
    /// Session → the names of the chains it sits in, outermost first.
    public private(set) var chains: [String: [String]] = [:]
    public private(set) var titles: [String: String] = [:]

    public init(_ map: AgentMap) {
        // Mirrors the layout's tree (AgentMapView `AgentMapScene.tree`): a chain whose lead
        // dispatched anything is centred on the lead, so its other roots sit around the lead.
        func session(_ s: MapSession, under p: String, in names: [String]) {
            titles[s.id] = s.title
            chains[s.id] = names
            if !p.isEmpty { parent[s.id] = p }
            children[p, default: []].append(s.id)
            s.children.forEach { session($0, under: s.id, in: names) }
            s.subchains.forEach { chain($0, under: s.id, in: names) }
        }
        func chain(_ c: MapChain, under p: String, in outer: [String]) {
            let names = outer + [c.name]
            guard let lead = c.roots.first, lead.isDispatcher else {
                c.roots.forEach { session($0, under: p, in: names) }
                c.subchains.forEach { chain($0, under: p, in: names) }
                return
            }
            session(lead, under: p, in: names)
            c.roots.dropFirst().forEach { session($0, under: lead.id, in: names) }
            c.subchains.forEach { chain($0, under: lead.id, in: names) }
        }
        map.chains.forEach { chain($0, under: "", in: []) }
        map.unchained.forEach { session($0, under: "", in: []) }
    }

    /// The next (`step` 1) or previous (-1) pebble around the same dispatcher, wrapping.
    public func sibling(of id: String, step: Int) -> String? {
        guard let row = children[parent[id] ?? ""], let i = row.firstIndex(of: id), row.count > 1 else { return nil }
        return row[((i + step) % row.count + row.count) % row.count]
    }

    /// Every session in the chain `slug`, nested chains included (the sidebar's chain click, juancode-l4im.12).
    public static func members(ofChain slug: String, in map: AgentMap) -> Set<String> {
        func ids(_ s: MapSession) -> [String] { [s.id] + s.children.flatMap(ids) + s.subchains.flatMap(ids) }
        func ids(_ c: MapChain) -> [String] { c.roots.flatMap(ids) + c.subchains.flatMap(ids) }
        func find(_ c: MapChain) -> MapChain? {
            if c.slug == slug { return c }
            func inSession(_ s: MapSession) -> MapChain? {
                s.subchains.lazy.compactMap(find).first ?? s.children.lazy.compactMap(inSession).first
            }
            return c.subchains.lazy.compactMap(find).first ?? c.roots.lazy.compactMap(inSession).first
        }
        return map.chains.lazy.compactMap(find).first.map { Set(ids($0)) } ?? []
    }

    public func dispatcher(of id: String) -> String? { parent[id] }
    public func firstChild(of id: String) -> String? { children[id]?.first }

    /// "Relay recovery › Transport › Retry limit": chains, then the dispatcher, then the session.
    public func crumb(_ id: String) -> [String] {
        guard let title = titles[id] else { return [] }
        return (chains[id] ?? []) + (parent[id].flatMap { titles[$0] }.map { [$0] } ?? []) + [title]
    }
}

/// The owner priority: a session with an open request can never be hidden or unreachable
/// on the map. A spotlight never fades it, and wherever the camera is, it is either on
/// screen or behind an edge chip one click away.
public enum MapAttention {
    /// Every pebble that needs you, in map order.
    public static func requests(_ map: AgentMap) -> [MapSession] {
        map.sessions.filter { $0.status.state == .needsYou }
    }

    /// Whether the spotlight fades `state`: everything outside it, except Needs you.
    public static func faded(_ state: MapState, spotlight: MapState?) -> Bool {
        guard let spotlight else { return false }
        return state != spotlight && state != .needsYou
    }

    /// Tab and VoiceOver order (juancode-l4im.15): every request first, then the other pebbles, in map order.
    public static func tabOrder(_ map: AgentMap) -> [String] {
        (requests(map) + map.sessions.filter { $0.status.state != .needsYou }).map(\.id)
    }

    /// The pebble Tab (or ⇧Tab when `back`) moves to from `id`; nil past either end, so the
    /// keyboard leaves the map instead of being trapped in it.
    public static func tab(from id: String?, in order: [String], back: Bool) -> String? {
        guard let id, let i = order.firstIndex(of: id) else { return back ? order.last : order.first }
        let j = i + (back ? -1 : 1)
        return order.indices.contains(j) ? order[j] : nil
    }

    /// The requests that get an edge chip: every one the viewport does not show.
    public static func offscreen(_ map: AgentMap, onScreen: (String) -> Bool) -> [MapSession] {
        requests(map).filter { !onScreen($0.id) }
    }
}

/// The top bar's Find (juancode-l4im.26): sessions, chains and PRs whose name contains the
/// query, case and diacritics ignored. Requests first, then sessions, chains, PRs, each in
/// map order, so the first hit is what Return travels to; last, sessions kept off the field
/// (juancode-l4im.47), which open in History rather than on the map.
public enum MapFind {
    public enum Hit: Equatable, Sendable {
        case session(id: String, title: String)
        case chain(slug: String, name: String)
        case pr(id: String, number: Int, title: String)
        /// A session in `AgentMap.hidden`: no pebble, so it is reached through History.
        case offMap(id: String, title: String)

        /// Unique across kinds, for a list row.
        public var id: String {
            switch self {
            case let .session(id, _): "session:\(id)"
            case let .chain(slug, _): "chain:\(slug)"
            case let .pr(id, _, _): "pr:\(id)"
            case let .offMap(id, _): "offMap:\(id)"
            }
        }

        /// The session a hit stands for, so the ⌘K palette drops its plain session row.
        public var sessionId: String? {
            switch self {
            case let .session(id, _), let .offMap(id, _): id
            case .chain, .pr: nil
            }
        }

        /// The kind label a result row shows (juancode-l4im.63).
        public var kind: String {
            switch self {
            case .session: "Session"
            case .chain: "Chain"
            case .pr: "PR"
            case .offMap: "History"
            }
        }

        public var label: String {
            switch self {
            case let .session(_, title), let .offMap(_, title): title
            case let .chain(_, name): name
            case let .pr(_, number, title): "#\(number) \(title)"
            }
        }
    }

    public static func hits(_ query: String, map: AgentMap, prs: [(id: String, number: Int, title: String)],
                            limit: Int = 8) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        func has(_ s: String) -> Bool { s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        let number = Int(q.hasPrefix("#") ? String(q.dropFirst()) : q)
        func chains(_ c: MapChain) -> [MapChain] {
            func inSession(_ s: MapSession) -> [MapChain] { s.subchains.flatMap(chains) + s.children.flatMap(inSession) }
            return [c] + c.subchains.flatMap(chains) + c.roots.flatMap(inSession)
        }
        let sessions = (MapAttention.requests(map) + map.sessions.filter { $0.status.state != .needsYou })
            .filter { has($0.title) }.map { Hit.session(id: $0.id, title: $0.title) }
        let named = map.chains.flatMap(chains).filter { has($0.name) || $0.slug == q }
            .map { Hit.chain(slug: $0.slug, name: $0.name) }
        let pulls = prs.filter { $0.number == number || has($0.title) }.map { Hit.pr(id: $0.id, number: $0.number, title: $0.title) }
        let kept = map.hidden.filter { has($0.title) }.map { Hit.offMap(id: $0.id, title: $0.title) }
        return Array((sessions + named + pulls + kept).prefix(limit))
    }

    /// The map's hits the ⌘K palette lists (juancode-l4im.63). On the map every kind, so a
    /// pick travels there; elsewhere only chains and PRs, since sessions are already rows.
    public static func paletteHits(_ query: String, map: AgentMap, prs: [(id: String, number: Int, title: String)],
                                   onMap: Bool) -> [Hit] {
        let all = hits(query, map: map, prs: prs, limit: 40)
        return onMap ? all : all.filter { $0.sessionId == nil }
    }
}
