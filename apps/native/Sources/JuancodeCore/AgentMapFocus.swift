import Foundation

/// The map's focus lens (designs/agents-at-work-v3-fable.fig, 'Chain Focus & Highlight'):
/// a chain tab, an Assistant origin pill or a project territory selects everything related
/// to it. A lens, not a filter: it only says which sessions stay lit, so layout, seats and
/// camera never read it.
public enum MapFocusScope: Hashable, Sendable {
    /// Chains with their nested chains and members; Shift-click adds or removes one.
    case chains(Set<String>)
    /// An Assistant chat (origin id) and everything it spawned.
    case origin(String)
    /// Every chain and solo session working in this repo root.
    case project(String)

    /// Unrelated work outside the lens.
    public static let dimmed = 0.25
    /// A Needs you pebble outside the lens stays lit.
    public static let needsYouOutside = 0.70

    /// The scope after a click on `click`: the active scope again clears it; Shift on a chain
    /// while chains are focused adds it to them, or removes it if it was already there.
    public static func next(_ current: MapFocusScope?, click: MapFocusScope, shift: Bool = false) -> MapFocusScope? {
        if current == click { return nil }
        if shift, case let .chains(add) = click, case let .chains(have)? = current {
            let combined = have.symmetricDifference(add)
            return combined.isEmpty ? nil : .chains(combined)
        }
        return click
    }

    /// What the lens lights on `map` (the map as shown), with `groups` its top-level groups.
    public func resolve(in map: AgentMap, groups: [MapProjects.Group]) -> MapFocusResolution {
        var names: [String: String] = [:]
        var allChains: [MapChain] = []
        func walk(_ s: MapSession) { s.children.forEach(walk); s.subchains.forEach(walkChain) }
        func walkChain(_ c: MapChain) {
            names[c.slug] = c.name
            allChains.append(c)
            c.roots.forEach(walk)
            c.subchains.forEach(walkChain)
        }
        map.chains.forEach(walkChain)
        map.unchained.forEach(walk)
        let shown = map.sessions
        let onMap = Set(shown.map(\.id))

        var lit: Set<String> = []
        switch self {
        case let .chains(slugs):
            for slug in slugs { lit.formUnion(MapNavigation.members(ofChain: slug, in: map)) }
        case let .origin(id):
            func subtree(_ s: MapSession) -> [String] { [s.id] + s.children.flatMap(subtree) + s.subchains.flatMap(chainIds) }
            func chainIds(_ c: MapChain) -> [String] { c.roots.flatMap(subtree) + c.subchains.flatMap(chainIds) }
            for g in groups where g.origin?.id == id { lit.formUnion(g.sessions) }
            for c in allChains where c.origin?.id == id { lit.formUnion(chainIds(c)) }
            for s in shown where s.origin?.id == id { lit.formUnion(subtree(s)) }
        case let .project(p):
            for g in groups where g.project == p { lit.formUnion(g.sessions) }
        }
        lit.formIntersection(onMap)

        let touched = groups.filter { !lit.isDisjoint(with: $0.sessions) }
        var out = MapFocusResolution(sessions: lit)
        // Every chain whose members are all lit, nested chains included.
        for c in allChains {
            let m = MapNavigation.members(ofChain: c.slug, in: map)
            if !m.isEmpty, m.isSubset(of: lit) { out.chains.insert(c.slug) }
        }
        out.origins = Set(touched.compactMap(\.origin?.id))
        if case let .origin(id) = self { out.origins.insert(id) }
        out.projects = Set(touched.compactMap(\.project))
        for s in shown {
            if lit.contains(s.id) { out.tally[s.status.state, default: 0] += 1 }
            else if s.status.state == .needsYou { out.needsYouOutside.append(s.id) }
        }
        out.dimmed = onMap.count - lit.count

        // project › origin › parent chains › focus; each crumb widens to its own level.
        let project = out.projects.count == 1 ? out.projects.first : nil
        let origins = Set(touched.compactMap(\.origin))
        let origin = origins.count == 1 ? origins.first : nil
        var crumbs: [MapFocusCrumb] = []
        if let project { crumbs.append(.init(title: MapProjects.name(project), scope: .project(project))) }
        switch self {
        case .project:
            break
        case let .origin(id):
            crumbs.append(.init(title: origin?.title ?? groups.first { $0.origin?.id == id }?.origin?.title ?? "Assistant", scope: self))
        case let .chains(slugs):
            if let origin { crumbs.append(.init(title: origin.title, scope: .origin(origin.id))) }
            if slugs.count == 1, let slug = slugs.first {
                var up: [String] = []
                var seen: Set<String> = [slug]
                var cur = slug
                while let parent = map.chainHosts[cur]?.chain, seen.insert(parent).inserted {
                    up.insert(parent, at: 0)
                    cur = parent
                }
                for a in up where names[a] != nil { crumbs.append(.init(title: names[a]!, scope: .chains([a]))) }
            }
            crumbs.append(.init(title: slugs.map { names[$0] ?? $0 }.sorted().joined(separator: " + "), scope: self))
        }
        out.crumbs = crumbs
        return out
    }
}

/// One FOCUS breadcrumb segment and the scope a click on it widens to.
public struct MapFocusCrumb: Equatable, Sendable {
    public var title: String
    public var scope: MapFocusScope
}

/// What a `MapFocusScope` lights on the map.
public struct MapFocusResolution: Equatable, Sendable {
    /// Lit pebbles.
    public var sessions: Set<String>
    /// Chains whose every member is lit (their grounds and sidebar rows outline).
    public var chains: Set<String> = []
    /// Assistant origins whose threads lead into the lens.
    public var origins: Set<String> = []
    /// Repo roots the lit work runs in.
    public var projects: Set<String> = []
    /// project › origin › parent chains › the focus.
    public var crumbs: [MapFocusCrumb] = []
    /// Sessions asking the owner outside the lens, in map order: they stay lit and get a chip.
    public var needsYouOutside: [String] = []
    /// Lit pebbles per state, for the bar and the tally.
    public var tally: [MapState: Int] = [:]
    /// Pebbles on the map outside the lens.
    public var dimmed = 0
}
