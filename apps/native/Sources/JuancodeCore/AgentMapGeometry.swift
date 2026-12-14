import Foundation

/// Presentation geometry only. Project cells never rewrite the model's dispatch ancestry.
public enum AgentMapGeometry {
    public static func tree(_ map: AgentMap, projects: [String: String])
        -> (nodes: [PebbleNode], sessions: [String: MapSession], chains: [String: MapChain]) {
        var sessions: [String: MapSession] = [:]
        var chains: [String: MapChain] = [:]
        func node(_ s: MapSession) -> PebbleNode {
            sessions[s.seatKey] = s
            var n = PebbleNode(id: s.seatKey, children: s.children.map(node) + s.subchains.map(chainNode))
            n.project = projects[s.id]
            return n
        }
        func chainNode(_ c: MapChain) -> PebbleNode {
            guard let lead = c.roots.first else {
                let id = "chain:" + c.slug
                chains[id] = c
                var n = PebbleNode(id: id, children: c.subchains.map(chainNode))
                n.cell = true
                return n
            }
            // Without attribution retain the dispatch layout used by older callers.
            guard c.roots.contains(where: { projects[$0.id] != nil }) else {
                var n = node(lead)
                n.children += c.roots.dropFirst().map(node) + c.subchains.map(chainNode)
                n.cell = true
                chains[n.id] = c
                return n
            }
            var members: [MapSession] = []
            func collect(_ s: MapSession) { members.append(s); s.children.forEach(collect) }
            c.roots.forEach(collect)
            var order: [String] = [], buckets: [String: [MapSession]] = [:]
            let home = projects[lead.id] ?? ""
            for s in members {
                sessions[s.seatKey] = s
                let key = projects[s.id] ?? home
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(s)
            }
            func cell(_ key: String) -> PebbleNode {
                let list = buckets[key]!
                let first = list[0]
                var n = PebbleNode(id: first.seatKey, children: list.dropFirst().map { PebbleNode(id: $0.seatKey) }
                                  + list.flatMap { $0.subchains.map(chainNode) })
                n.project = key.isEmpty ? nil : key
                n.cell = true
                return n
            }
            var root = cell(home)
            root.children += order.filter { $0 != home }.map(cell) + c.subchains.map(chainNode)
            chains[root.id] = c
            return root
        }
        return (map.chains.map(chainNode) + map.unchained.map(node), sessions, chains)
    }

    /// Active removes individual idle workers, retaining ancestry and the selected session.
    /// A chain's lead remains its anchor while any of its work is active.
    public static func active(_ map: AgentMap, keeping: Set<String> = []) -> AgentMap {
        let activeStates: Set<MapState> = [.working, .starting, .stalled, .needsYou]
        func session(_ s: MapSession) -> MapSession? {
            var out = s
            out.children = s.children.compactMap(session)
            out.subchains = s.subchains.compactMap(chain)
            return activeStates.contains(s.status.state) || keeping.contains(s.id) || s.predecessors.contains(where: keeping.contains) || out.isDispatcher ? out : nil
        }
        func chain(_ c: MapChain) -> MapChain? {
            var out = c
            out.roots = c.roots.compactMap(session)
            out.subchains = c.subchains.compactMap(chain)
            guard !out.roots.isEmpty || !out.subchains.isEmpty else { return nil }
            if let lead = c.roots.first, out.roots.first?.id != lead.id {
                var anchor = lead
                anchor.children = []
                anchor.subchains = []
                out.roots.insert(anchor, at: 0)
            }
            return out
        }
        var out = map
        out.chains = map.chains.compactMap(chain)
        out.unchained = map.unchained.compactMap(session)
        return out
    }

    /// Seat key → actual dispatcher's seat key, independent of the project-cell packing.
    public static func dispatchParents(_ map: AgentMap) -> [String: String] {
        var parents: [String: String] = [:]
        func session(_ s: MapSession, parent: String?) {
            if let parent { parents[s.seatKey] = parent }
            s.children.forEach { session($0, parent: s.seatKey) }
            s.subchains.forEach { chain($0, parent: s.seatKey) }
        }
        func chain(_ c: MapChain, parent: String?) {
            for (i, s) in c.roots.enumerated() { session(s, parent: i == 0 ? parent : nil) }
            c.subchains.forEach { chain($0, parent: nil) }
        }
        map.chains.forEach { chain($0, parent: nil) }
        map.unchained.forEach { session($0, parent: nil) }
        return parents
    }
}
