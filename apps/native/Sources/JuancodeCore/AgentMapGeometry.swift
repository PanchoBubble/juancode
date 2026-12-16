import Foundation

/// Presentation filters for the Agents at work map.
public enum AgentMapGeometry {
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
}
