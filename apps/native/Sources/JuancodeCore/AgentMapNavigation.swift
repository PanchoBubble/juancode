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

/// The top bar's Find (juancode-l4im.26) and ⌘K search: chains first (ordered by last use),
/// then sessions on the field (ordered by last use), then sessions kept off the field
/// (juancode-l4im.47), then PRs. Matches case/diacritic-insensitively or by fuzzy subsequence,
/// and surfaces recent chains and sessions when the query is empty.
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

    /// Most recent activity timestamp (ms since epoch) for a chain: max member session
    /// `updatedAt` across the chain and its nested subchains (in `chains` and on `map`),
    /// falling back to member `addedAt`, `closedAt`, and `createdAt`.
    public static func chainLastUsedAt(
        slug: String,
        chains: ChainBook,
        map: AgentMap? = nil,
        sessionUpdatedAt: [String: Int]
    ) -> Int {
        var best = 0
        for c in chains.subtree(of: slug) {
            best = max(best, c.createdAt, c.closedAt ?? 0)
            for member in c.members {
                best = max(best, member.addedAt)
                if member.kind == .session, let t = sessionUpdatedAt[member.ref] {
                    best = max(best, t)
                }
            }
        }
        if let map {
            for id in MapNavigation.members(ofChain: slug, in: map) {
                if let t = sessionUpdatedAt[id] {
                    best = max(best, t)
                }
            }
        }
        return best
    }

    private struct GroupedHits {
        var chains: [Hit]
        var sessions: [Hit]
        var offMap: [Hit]
        var prs: [Hit]
    }

    private static func grouped(
        _ query: String,
        map: AgentMap,
        prs: [(id: String, number: Int, title: String)],
        chains book: ChainBook,
        sessionUpdatedAt: [String: Int],
        chainDisplayName: (Chain) -> String
    ) -> GroupedHits {
        let q = query.trimmingCharacters(in: .whitespaces)
        func has(_ s: String) -> Bool {
            s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func matches(_ s: String) -> Bool {
            q.isEmpty || has(s) || fuzzyScore(query: q, in: s) != nil
        }
        func allMapChains(_ c: MapChain) -> [MapChain] {
            func inSession(_ s: MapSession) -> [MapChain] {
                s.subchains.flatMap(allMapChains) + s.children.flatMap(inSession)
            }
            return [c] + c.subchains.flatMap(allMapChains) + c.roots.flatMap(inSession)
        }
        func sessionRecency(_ s: MapSession) -> Int {
            ([s.id] + s.predecessors).compactMap { sessionUpdatedAt[$0] }.max() ?? 0
        }

        // Map chains first, then any off-map chains from the book, deduped by slug.
        var seenSlugs = Set<String>()
        var chainEntries: [(slug: String, name: String, rawName: String?, lastUsedAt: Int, createdAt: Int)] = []
        for mc in map.chains.flatMap(allMapChains) where seenSlugs.insert(mc.slug).inserted {
            let bookChain = book[mc.slug]
            chainEntries.append((
                slug: mc.slug,
                name: mc.name,
                rawName: bookChain?.name,
                lastUsedAt: chainLastUsedAt(slug: mc.slug, chains: book, map: map, sessionUpdatedAt: sessionUpdatedAt),
                createdAt: bookChain?.createdAt ?? 0
            ))
        }
        for c in book.chains where seenSlugs.insert(c.slug).inserted {
            chainEntries.append((
                slug: c.slug,
                name: chainDisplayName(c),
                rawName: c.name,
                lastUsedAt: chainLastUsedAt(slug: c.slug, chains: book, map: map, sessionUpdatedAt: sessionUpdatedAt),
                createdAt: c.createdAt
            ))
        }
        let named = chainEntries
            .filter { entry in
                q.isEmpty
                    || matches(entry.name)
                    || has(entry.slug)
                    || (entry.rawName.map(has) ?? false)
            }
            .sorted { a, b in
                if a.lastUsedAt != b.lastUsedAt { return a.lastUsedAt > b.lastUsedAt }
                if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
                return a.slug < b.slug
            }
            .map { Hit.chain(slug: $0.slug, name: $0.name) }

        let orderedSessions = MapAttention.requests(map) + map.sessions.filter { $0.status.state != .needsYou }
        let sessions = orderedSessions.enumerated()
            .filter { matches($0.element.title) }
            .sorted { a, b in
                let ra = sessionRecency(a.element), rb = sessionRecency(b.element)
                if ra != rb { return ra > rb }
                return a.offset < b.offset
            }
            .map { Hit.session(id: $0.element.id, title: $0.element.title) }

        let kept = map.hidden.enumerated()
            .filter { matches($0.element.title) }
            .sorted { a, b in
                let ra = sessionRecency(a.element), rb = sessionRecency(b.element)
                if ra != rb { return ra > rb }
                return a.offset < b.offset
            }
            .map { Hit.offMap(id: $0.element.id, title: $0.element.title) }

        let number = q.isEmpty ? nil : Int(q.hasPrefix("#") ? String(q.dropFirst()) : q)
        let pulls = prs
            .filter { q.isEmpty || $0.number == number || has($0.title) }
            .map { Hit.pr(id: $0.id, number: $0.number, title: $0.title) }

        return GroupedHits(chains: named, sessions: sessions, offMap: kept, prs: pulls)
    }

    public static func hits(
        _ query: String,
        map: AgentMap,
        prs: [(id: String, number: Int, title: String)],
        chains: ChainBook = ChainBook(),
        sessionUpdatedAt: [String: Int] = [:],
        chainDisplayName: (Chain) -> String = { $0.name },
        limit: Int = 8
    ) -> [Hit] {
        let g = grouped(query, map: map, prs: prs, chains: chains,
                        sessionUpdatedAt: sessionUpdatedAt, chainDisplayName: chainDisplayName)
        return Array((g.chains + g.sessions + g.offMap + g.prs).prefix(limit))
    }

    /// The map's hits the ⌘K palette lists (juancode-l4im.63). On the map every kind, so a
    /// pick travels there; elsewhere only chains and PRs, since sessions are already rows.
    /// Chains always precede sessions and PRs, ordered by last use.
    public static func paletteHits(
        _ query: String,
        map: AgentMap,
        prs: [(id: String, number: Int, title: String)],
        chains: ChainBook = ChainBook(),
        sessionUpdatedAt: [String: Int] = [:],
        chainDisplayName: (Chain) -> String = { $0.name },
        onMap: Bool,
        limit: Int = 40
    ) -> [Hit] {
        let g = grouped(query, map: map, prs: prs, chains: chains,
                        sessionUpdatedAt: sessionUpdatedAt, chainDisplayName: chainDisplayName)
        let chainsPart = Array(g.chains.prefix(limit))
        let prsPart = Array(g.prs.prefix(limit))
        guard onMap else { return chainsPart + prsPart }
        let sessionsPart = Array((g.sessions + g.offMap).prefix(limit))
        return chainsPart + sessionsPart + prsPart
    }
}
