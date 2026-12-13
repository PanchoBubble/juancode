import JuancodeCore

/// The work an Assistant chat started, rolled up from the map's top-level groups
/// (designs/agents-at-work-v3-fable.fig, 'Assistant & Project Filter': "A chat knows the work
/// it started"). Repos come from `MapProjects.groups`, which already leaves the Oracle control
/// dir out, so a chat's own folder never reads as a project.
struct AssistantWorkRollup: Equatable {
    /// One spawned chain, or one unchained (solo) tree.
    struct Row: Equatable, Identifiable {
        /// The chain slug, else the solo tree's first session.
        var id: String
        /// Nil for a solo tree.
        var chain: String?
        var title: String
        /// Repo roots, primary first.
        var projects: [String]
        /// Work sessions (Assistant chats excluded), each with its pebble.
        var sessions: [MapSession]
        var working: Int
        var needsYou: Int
    }

    var rows: [Row] = []
    /// Repo roots across every row, most sessions first.
    var repos: [String] = []

    var isEmpty: Bool { rows.isEmpty }
    var chainCount: Int { rows.filter { $0.chain != nil }.count }
    var soloCount: Int { rows.count - chainCount }
    var sessionCount: Int { rows.reduce(0) { $0 + $1.sessions.count } }
    var working: Int { rows.reduce(0) { $0 + $1.working } }
    var needsYou: Int { rows.reduce(0) { $0 + $1.needsYou } }

    /// "juancode +1 · 2 chains · 5 sessions" (the leading ● is drawn in the repo's hue).
    var subline: String {
        var parts: [String] = []
        if let first = repos.first { parts.append(MapProjects.name(first) + (repos.count > 1 ? " +\(repos.count - 1)" : "")) }
        if chainCount > 0 { parts.append("\(chainCount) chain\(chainCount == 1 ? "" : "s")") }
        if soloCount > 0 { parts.append("\(soloCount) solo") }
        parts.append("\(sessionCount) session\(sessionCount == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    /// Every chat's rollup, keyed by its id; chats with no spawned work are absent.
    static func byChat(map: AgentMap, groups: [MapProjects.Group]) -> [String: AssistantWorkRollup] {
        let pebbles = Dictionary(map.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var names: [String: String] = [:]
        func walk(_ c: MapChain) { names[c.slug] = c.name; c.subchains.forEach(walk) }
        map.chains.forEach(walk)
        var out: [String: AssistantWorkRollup] = [:]
        var counts: [String: [String: Int]] = [:]
        for g in groups {
            guard let chat = g.origin?.id else { continue }
            let sessions = g.workSessions.compactMap { pebbles[$0] }
            guard !sessions.isEmpty else { continue }
            let title = g.chainSlug.flatMap { names[$0] } ?? sessions[0].title
            out[chat, default: AssistantWorkRollup()].rows.append(Row(
                id: g.chainSlug ?? sessions[0].id, chain: g.isChain ? g.chainSlug : nil, title: title,
                projects: g.projects, sessions: sessions,
                working: sessions.filter { $0.status.state == .working }.count,
                needsYou: sessions.filter { $0.status.state == .needsYou }.count))
            counts[chat, default: [:]].merge(g.projectCounts, uniquingKeysWith: +)
        }
        for (chat, c) in counts {
            out[chat]?.repos = c.keys.sorted { (c[$0] ?? 0, MapProjects.name($1)) > (c[$1] ?? 0, MapProjects.name($0)) }
        }
        return out
    }

    static func build(chat: String, map: AgentMap, groups: [MapProjects.Group]) -> AssistantWorkRollup {
        byChat(map: map, groups: groups.filter { $0.origin?.id == chat })[chat] ?? AssistantWorkRollup()
    }
}
