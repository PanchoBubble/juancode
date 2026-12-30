import Foundation

/// One card per top-level swarm, irrespective of the projects its sessions work in.
public enum DenseMapList {
    /// Initial and incremental page size for older cards so large histories stay responsive.
    public static let defaultOlderLimit = 16

    public struct Card: Identifiable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var chain: String?
        public var sessions: [MapSession]
        public var terminalSessionId: String?
        public var updatedAt: Int = 0

        public init(id: String, title: String, chain: String? = nil, sessions: [MapSession],
                    terminalSessionId: String? = nil, updatedAt: Int = 0) {
            self.id = id
            self.title = title
            self.chain = chain
            self.sessions = sessions
            self.terminalSessionId = terminalSessionId
            self.updatedAt = updatedAt
        }

        public var finished: [MapSession] { sessions.filter { DenseMapList.isFinished($0) } }
        public var active: [MapSession] { sessions.filter { !DenseMapList.isFinished($0) } }
        /// The footer's children after the lead: working ones first, then by last activity (`orderedSessions`).
        public var children: [MapSession] { Array(sessions.dropFirst()) }
        public func contains(sessionId: String?) -> Bool {
            guard let sessionId else { return false }
            return sessions.contains { $0.id == sessionId || $0.predecessors.contains(sessionId) }
        }
    }

    public struct Layout: Equatable, Sendable {
        public var watched: [Card]
        public var live: [Card]
        public var older: [Card]
        public var totalOlder: Int
        public var remainingOlder: Int { max(0, totalOlder - older.count) }

        public init(watched: [Card] = [], live: [Card], older: [Card], totalOlder: Int) {
            self.watched = watched
            self.live = live
            self.older = older
            self.totalOlder = totalOlder
        }
    }

    public static func decodeWatched(_ raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        var seen: Set<String> = []
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func encodeWatched(_ ids: [String]) -> String {
        var seen: Set<String> = []
        let unique = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard let data = try? JSONEncoder().encode(unique),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    public static func toggleWatched(_ card: Card, in watched: [String], chains: ChainBook = ChainBook([])) -> [String] {
        func matches(_ id: String) -> Bool { names(id, card, chains: chains) }
        if watched.contains(where: matches) {
            return watched.filter { !matches($0) }
        }
        return watched + [card.id]
    }

    /// Whether a saved card id still means `card`, after a lead handoff or a move into a chain.
    public static func names(_ id: String, _ card: Card, chains: ChainBook) -> Bool {
        if id == card.id { return true }
        if id.hasPrefix("session:") {
            return card.contains(sessionId: String(id.dropFirst("session:".count)))
        }
        if id.hasPrefix("swarm:"), let cardChain = card.chain {
            let slug = String(id.dropFirst("swarm:".count))
            var cur = chains[slug], seen: Set<String> = [slug]
            while let parent = cur?.parent, let next = chains[parent], seen.insert(next.slug).inserted { cur = next }
            return cur?.slug == cardChain
        }
        return false
    }

    /// New work precedes saved slots within each watch group. Status never breaks a tie.
    public static func activeOrder(_ cards: [Card], watched: Set<String>, order: [String] = [],
                                   chains: ChainBook = ChainBook([]), startedAt: (Card) -> Int) -> [Card] {
        let ranks = Dictionary(zip(order, order.indices), uniquingKeysWith: min)
        return cards.map { card in
            let slot = ranks[card.id] ?? order.firstIndex { names($0, card, chains: chains) } ?? -1
            return (watched.contains(card.id) ? 1 : 0, -slot, startedAt(card), card)
        }.sorted { ($0.0, $0.1, $0.2, $0.3.id) > ($1.0, $1.1, $1.2, $1.3.id) }.map(\.3)
    }

    /// Only rewrite visible slots. Keep previously ordered cards even while they are in Past work.
    public static func movingActive(_ source: String, onto target: String, active: [Card], visible: Set<String>,
                                    watched: Set<String>, order: [String], chains: ChainBook) -> [String] {
        let group = active.filter { watched.contains($0.id) == watched.contains(source) }
        let ids = group.map(\.id).filter(visible.contains)
        let moved = movedOrder(ids, moving: source, onto: target)
        guard moved != ids else { return order }

        var seen: Set<String> = []
        let saved = order.compactMap { old -> String? in
            let id = group.first { names(old, $0, chains: chains) }?.id ?? old
            return seen.insert(id).inserted ? id : nil
        }
        let slots = group.map(\.id).filter { !seen.contains($0) } + saved
        let replacements = Dictionary(uniqueKeysWithValues: zip(ids, moved))
        return slots.map { replacements[$0] ?? $0 }
    }

    public static func isWorking(_ session: MapSession) -> Bool {
        session.status.state == .working || session.status.state == .starting
    }

    public static func isFinished(_ session: MapSession) -> Bool {
        session.status.state == .done || session.status.state == .exited
    }

    /// True only when every session in the card has genuinely exited/closed (never when a live
    /// process transiently pauses at `.done` between turns) and no question is pending.
    public static func isCompleted(_ card: Card, hasPendingQuestion: Bool = false) -> Bool {
        !hasPendingQuestion
            && !card.sessions.isEmpty
            && card.sessions.allSatisfy { isFinished($0) && $0.status.processGone }
    }

    /// The lead, then working children, then the rest by last activity, newest first. Working
    /// ones go oldest first, so two busy agents never swap places as they report.
    fileprivate static func orderedSessions(_ sessions: [MapSession], lead: MapSession?,
                                            startedAt: (MapSession) -> Int,
                                            activityAt: (MapSession) -> Int) -> [MapSession] {
        let children = sessions.filter { $0.id != lead?.id }
        let working = children.filter(isWorking).sorted { (startedAt($0), $0.id) < (startedAt($1), $1.id) }
        let rest = children.filter { !isWorking($0) }.sorted { (activityAt($0), $0.id) > (activityAt($1), $1.id) }
        return (lead.map { [$0] } ?? []) + working + rest
    }

    public static func cards(_ map: AgentMap, startedAt: (MapSession) -> Int = { _ in 0 },
                             activityAt: (MapSession) -> Int = { _ in 0 }) -> [Card] {
        func flatten(_ session: MapSession) -> [MapSession] {
            [session] + session.children.flatMap(flatten) + session.subchains.flatMap(flatten)
        }
        func flatten(_ chain: MapChain) -> [MapSession] {
            chain.roots.flatMap(flatten) + chain.subchains.flatMap(flatten)
        }
        // Search only this chain's sessions; nested chains have their own orchestrators.
        func ownSessions(_ session: MapSession) -> [MapSession] {
            [session] + session.children.flatMap(ownSessions)
        }
        return map.chains.map { chain in
            let lead = chain.roots.flatMap(ownSessions).first { $0.role == "orchestrator" } ?? chain.roots.first
            return Card(id: "swarm:\(chain.slug)", title: chain.name, chain: chain.slug,
                        sessions: orderedSessions(flatten(chain), lead: lead, startedAt: startedAt, activityAt: activityAt),
                        terminalSessionId: lead?.id)
        } + map.unchained.map {
            Card(id: "session:\($0.id)", title: $0.title,
                 sessions: orderedSessions(flatten($0), lead: $0, startedAt: startedAt, activityAt: activityAt),
                 terminalSessionId: $0.id)
        }
    }

    /// Build older cards beyond the live map from `map.hidden`, `chains`, and non-archived closed/dormant
    /// sessions in `sessions`, grouped by root chain whenever possible, filtered by project/origin scope,
    /// deduplicated against live cards, and sorted by resting recency descending.
    public static func olderCards(
        map: AgentMap,
        sessions: [SessionMeta],
        chains: ChainBook,
        activities: [String: SessionActivity] = [:],
        project: String? = nil,
        origin: MapProjects.OriginFilter? = nil,
        controlDir: String? = nil,
        projectOf: (SessionMeta) -> String = { projectCwd(for: $0.cwd) },
        recency: (SessionMeta) -> Int = \.updatedAt
    ) -> [Card] {
        let live = cards(map)
        let ctx = OlderContext(
            map: map, sessions: sessions, chains: chains, activities: activities,
            controlDir: controlDir, projectOf: projectOf, recency: recency
        )
        return ctx.olderCards(excluding: live, project: project, origin: origin)
    }

    /// Resolve the watched cards, live cards, and bounded older page for the Dense List,
    /// guaranteeing that watched cards and `selected` always appear (even when hidden behind
    /// paging, archived, or outside filters) without duplicates.
    public static func layout(
        map: AgentMap,
        unfilteredMap: AgentMap? = nil,
        sessions: [SessionMeta],
        chains: ChainBook,
        activities: [String: SessionActivity] = [:],
        project: String? = nil,
        origin: MapProjects.OriginFilter? = nil,
        liveOnly: Bool = false,
        selected: String? = nil,
        watched: [String] = [],
        olderLimit: Int = defaultOlderLimit,
        controlDir: String? = nil,
        projectOf: (SessionMeta) -> String = { projectCwd(for: $0.cwd) },
        recency: (SessionMeta) -> Int = \.updatedAt
    ) -> Layout {
        let ctx = OlderContext(
            map: map, sessions: sessions, chains: chains, activities: activities,
            controlDir: controlDir, projectOf: projectOf, recency: recency
        )
        var live = ctx.cards(map)
        var allOlder = liveOnly ? [] : ctx.olderCards(excluding: live, project: project, origin: origin)
        let limit = max(1, olderLimit)

        var watchedCards: [Card] = []
        if !watched.isEmpty {
            let unfiltered = unfilteredMap ?? map
            let unfilteredLive = unfilteredMap != nil ? ctx.cards(unfiltered) : live
            var seenWatched: Set<String> = []
            for rawId in watched {
                guard let resolved = ctx.resolveWatched(
                    rawId, live: live, unfilteredLive: unfilteredLive,
                    older: allOlder, unfilteredMap: unfiltered
                ) else { continue }
                if seenWatched.insert(resolved.id).inserted {
                    watchedCards.append(resolved)
                }
            }
            if !watchedCards.isEmpty {
                let watchedSessionIds = Set(watchedCards.flatMap { $0.sessions.flatMap { [$0.id] + $0.predecessors } })
                func isWatched(_ card: Card) -> Bool {
                    seenWatched.contains(card.id)
                        || (!card.sessions.isEmpty && card.sessions.allSatisfy { watchedSessionIds.contains($0.id) })
                }
                live.removeAll(where: isWatched)
                allOlder.removeAll(where: isWatched)
            }
        }

        if let selected,
           !watchedCards.contains(where: { $0.contains(sessionId: selected) }),
           !live.contains(where: { $0.contains(sessionId: selected) }) {
            if let index = allOlder.firstIndex(where: { $0.contains(sessionId: selected) }) {
                if index < limit {
                    return Layout(watched: watchedCards, live: live, older: Array(allOlder.prefix(limit)), totalOlder: allOlder.count)
                }
                // Promote a selected older card past the page boundary so it stays visible.
                let promoted = allOlder[index]
                let rest = allOlder.prefix(max(0, limit - 1))
                return Layout(watched: watchedCards, live: live, older: [promoted] + rest, totalOlder: allOlder.count)
            }
            if let fallback = ctx.fallbackCard(for: selected, unfilteredMap: unfilteredMap ?? map) {
                if let existing = live.firstIndex(where: { $0.id == fallback.id }) {
                    live[existing] = fallback
                    return Layout(watched: watchedCards, live: live, older: Array(allOlder.prefix(limit)), totalOlder: allOlder.count)
                }
                let isActiveFallback = fallback.sessions.contains {
                    $0.status.state == .needsYou || !$0.status.processGone
                }
                if isActiveFallback {
                    live.insert(fallback, at: 0)
                    return Layout(watched: watchedCards, live: live, older: Array(allOlder.prefix(limit)), totalOlder: allOlder.count)
                }
                let rest = Array(allOlder.filter { $0.id != fallback.id }.prefix(max(0, limit - 1)))
                let total = allOlder.contains { $0.id == fallback.id } ? allOlder.count : allOlder.count + 1
                return Layout(watched: watchedCards, live: live, older: [fallback] + rest, totalOlder: total)
            }
        }

        return Layout(watched: watchedCards, live: live, older: Array(allOlder.prefix(limit)), totalOlder: allOlder.count)
    }

    /// How many 14pt children fit beside the lead's 26pt circle and the progress chip.
    public static func childSlots(width: Double, progressWidth: Double) -> Int {
        max(0, Int((width - 26 - 6 - progressWidth) / 17))
    }
}

private struct OlderContext {
    let map: AgentMap
    let chains: ChainBook
    let activities: [String: SessionActivity]
    let controlDir: String?
    let allMeta: [String: SessionMeta]
    let projectsById: [String: String]
    let recencyById: [String: Int]
    let eligibleRows: [SessionMeta]
    let successor: [String: String]
    let hiddenById: [String: MapSession]
    let memberById: [String: ChainMember]

    init(
        map: AgentMap,
        sessions: [SessionMeta],
        chains: ChainBook,
        activities: [String: SessionActivity],
        controlDir: String?,
        projectOf: (SessionMeta) -> String,
        recency: (SessionMeta) -> Int
    ) {
        self.map = map
        self.chains = chains
        self.activities = activities
        self.controlDir = controlDir
        self.allMeta = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.projectsById = Dictionary(sessions.map { ($0.id, projectOf($0)) }, uniquingKeysWith: { a, _ in a })
        self.recencyById = Dictionary(sessions.map { ($0.id, recency($0)) }, uniquingKeysWith: { a, _ in a })
        let eligible = sessions.filter { $0.kind == .agent && !$0.archived }
        self.eligibleRows = eligible
        var succ: [String: String] = [:]
        for r in eligible.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            if let old = r.successorOf, old != r.id { succ[old] = r.id }
        }
        self.successor = succ
        self.hiddenById = Dictionary(map.hidden.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var members: [String: ChainMember] = [:]
        for chain in chains.chains {
            for member in chain.members where member.kind == .session && members[member.ref] == nil {
                members[member.ref] = member
            }
        }
        self.memberById = members
    }

    func head(_ id: String) -> String {
        var at = id, seen: Set<String> = [id]
        while let next = successor[at], seen.insert(next).inserted { at = next }
        return at
    }

    func lineage(_ headId: String) -> [String] {
        var out = [headId], seen: Set<String> = [headId]
        while let old = allMeta[out[0]]?.successorOf, seen.insert(old).inserted { out.insert(old, at: 0) }
        return out
    }

    func rootChain(of chain: Chain) -> Chain {
        var cur = chain, seen: Set<String> = [chain.slug]
        while let parentSlug = cur.parent, let parent = chains[parentSlug], seen.insert(parent.slug).inserted {
            cur = parent
        }
        return cur
    }

    func owningChain(forHead headId: String) -> Chain? {
        let ids = lineage(headId).reversed() + (hiddenById[headId]?.predecessors.reversed() ?? [])
        for id in ids {
            if let chain = chains.chain(forSession: id) { return chain }
        }
        return nil
    }

    func isOracle(_ id: String) -> Bool {
        guard let meta = allMeta[id] else { return false }
        if MapProjects.isControlPath(meta.cwd, controlDir: controlDir) { return true }
        return projectsById[id].map { MapProjects.isControlPath($0, controlDir: controlDir) } ?? false
    }

    func assistantOrigin(ofSession id: String) -> MapAssistantOrigin? {
        var cur: String? = head(id)
        var seen: Set<String> = []
        while let c = cur, seen.insert(c).inserted {
            let line = lineage(c)
            if let oracleId = line.first(where: isOracle) {
                let h = head(oracleId)
                let row = allMeta[h] ?? allMeta[oracleId]
                let title = MapSession.shownTitle([row?.title], role: nil, cwd: nil)
                return MapAssistantOrigin(id: h, title: title == "Session" ? "Assistant" : title)
            }
            let parent = line.lazy.compactMap { allMeta[$0]?.parentSessionId }.first
            cur = parent.map(head)
        }
        return nil
    }

    func mapSession(for headId: String) -> MapSession {
        let line = lineage(headId)
        let roleIds = (hiddenById[headId]?.predecessors ?? []) + line
        let member = roleIds.reversed().lazy.compactMap { memberById[$0] }.first
        if var hidden = hiddenById[headId] {
            if hidden.role == nil { hidden.role = member?.role }
            return hidden
        }
        let meta = allMeta[headId]
        let role = member?.role
        let status = MapStatus.of(meta, activity: activities[headId], openQuestion: false, memberDone: member?.done == true)
        return MapSession(
            id: headId,
            seatKey: line[0],
            title: MapSession.shownTitle([meta?.title, member?.title], role: role, cwd: meta?.cwd),
            role: role,
            status: status,
            predecessors: Array(line.dropLast()),
            children: [],
            subchains: [],
            provider: meta?.provider ?? .claude,
            exitCode: meta?.exitCode
        )
    }

    func startedAt(_ session: MapSession) -> Int {
        let ids = Set([session.id] + session.predecessors + lineage(session.id))
        return ids.compactMap { allMeta[$0]?.createdAt }.min() ?? .max
    }

    /// Live, unlike `recency`, which holds card order still.
    func activityAt(_ session: MapSession) -> Int {
        let ids = Set([session.id] + session.predecessors + lineage(session.id))
        return ids.compactMap { allMeta[$0]?.activityAt }.max() ?? 0
    }

    func cards(_ map: AgentMap) -> [DenseMapList.Card] {
        DenseMapList.cards(map, startedAt: startedAt, activityAt: activityAt)
    }

    func sessionRecency(_ session: MapSession) -> Int {
        let ids = Set([session.id] + session.predecessors + lineage(session.id))
        return ids.compactMap { recencyById[$0] }.max() ?? 0
    }

    func matchesScope(_ card: DenseMapList.Card, project: String?, origin: MapProjects.OriginFilter?) -> Bool {
        guard project != nil || origin != nil else { return true }
        var projects: Set<String> = []
        var oracleCount = 0
        for s in card.sessions {
            if isOracle(s.id) {
                oracleCount += 1
                continue
            }
            if let p = projectsById[s.id], !p.isEmpty {
                projects.insert(p)
            }
        }
        let isAssistantOnly = !card.sessions.isEmpty && oracleCount == card.sessions.count
        if let project, !projects.contains(project) { return false }
        if let origin {
            let cardOrigin = card.sessions.lazy.compactMap(\.origin).first
                ?? card.sessions.lazy.compactMap { assistantOrigin(ofSession: $0.id) }.first
            switch origin {
            case let .assistant(chatId):
                if cardOrigin?.id != chatId { return false }
            case .byHand:
                if cardOrigin != nil || isAssistantOnly { return false }
            }
        }
        return true
    }

    func buildChainCard(root: Chain, heads: [String], contributingChains: [Chain]) -> DenseMapList.Card {
        let pebblesById = Dictionary(heads.map { ($0, mapSession(for: $0)) }, uniquingKeysWith: { a, _ in a })
        var ownOrder: [String] = []
        var seenOwn: Set<String> = []
        for m in root.members where m.kind == .session {
            let h = head(m.ref)
            if pebblesById[h] != nil, seenOwn.insert(h).inserted { ownOrder.append(h) }
        }
        let ownPebbles = ownOrder.compactMap { pebblesById[$0] }
        let nestedPebbles = heads.filter { !seenOwn.contains($0) }
            .compactMap { pebblesById[$0] }
            .sorted { (sessionRecency($0), $0.id) > (sessionRecency($1), $1.id) }
        let allPebbles = ownPebbles + nestedPebbles
        let lead = ownPebbles.first { $0.role == "orchestrator" }
            ?? allPebbles.first { $0.role == "orchestrator" }
            ?? ownPebbles.first
            ?? allPebbles.first
        let ordered = DenseMapList.orderedSessions(allPebbles, lead: lead, startedAt: startedAt, activityAt: activityAt)

        // Names the card, so it must not follow the activity order.
        let workLead = lead.flatMap { isOracle($0.id) ? nil : $0 }
            ?? allPebbles.filter { !isOracle($0.id) }.min { (startedAt($0), $0.id) < (startedAt($1), $1.id) }
            ?? lead
        var projectCounts: [String: Int] = [:]
        for s in ordered where !isOracle(s.id) {
            if let p = projectsById[s.id] {
                let name = MapProjects.name(p)
                if !name.isEmpty { projectCounts[name, default: 0] += 1 }
            }
        }
        let leadProject = workLead.flatMap { projectsById[$0.id] }.map(MapProjects.name)
        let mainProject = projectCounts.sorted {
            (-$0.value, $0.key == leadProject ? 0 : 1, $0.key) < (-$1.value, $1.key == leadProject ? 0 : 1, $1.key)
        }.first?.key
        let title = ChainFold.displayName(root.name, project: mainProject ?? leadProject ?? "",
                                          firstMemberTitle: workLead?.title ?? lead?.title)
        let sessionMax = ordered.map(sessionRecency).max() ?? 0
        let chainMax = contributingChains.flatMap { [$0.closedAt ?? 0, $0.createdAt] }.max() ?? 0
        return DenseMapList.Card(
            id: "swarm:\(root.slug)",
            title: title,
            chain: root.slug,
            sessions: ordered,
            terminalSessionId: lead?.id,
            updatedAt: max(sessionMax, chainMax)
        )
    }

    func buildSoloCard(headId: String) -> DenseMapList.Card {
        let pebble = mapSession(for: headId)
        return DenseMapList.Card(
            id: "session:\(pebble.id)",
            title: pebble.title,
            chain: nil,
            sessions: [pebble],
            terminalSessionId: pebble.id,
            updatedAt: sessionRecency(pebble)
        )
    }

    func olderCards(excluding live: [DenseMapList.Card], project: String?, origin: MapProjects.OriginFilter?) -> [DenseMapList.Card] {
        let liveChainSlugs = Set(live.compactMap(\.chain))
        let liveSessionIds = Set(live.flatMap { $0.sessions.flatMap { [$0.id] + $0.predecessors } })

        var candidateHeads: [String] = []
        var seenHeads: Set<String> = []
        func consider(_ rawId: String) {
            let h = head(rawId)
            guard seenHeads.insert(h).inserted else { return }
            let ids = lineage(h) + (hiddenById[h]?.predecessors ?? [])
            guard !ids.contains(where: liveSessionIds.contains) else { return }
            candidateHeads.append(h)
        }

        for pebble in map.hidden {
            let h = head(pebble.id)
            if let meta = allMeta[h], meta.archived || meta.kind != .agent { continue }
            consider(h)
        }
        for row in eligibleRows where row.status == .exited || row.dormant {
            let h = head(row.id)
            if let headMeta = allMeta[h], headMeta.status == .running && !headMeta.dormant { continue }
            consider(h)
        }

        var chainBuckets: [String: (root: Chain, heads: [String], chains: [Chain])] = [:]
        var soloHeads: [String] = []
        for h in candidateHeads {
            if let owned = owningChain(forHead: h) {
                let root = rootChain(of: owned)
                guard !liveChainSlugs.contains(root.slug) else { continue }
                var entry = chainBuckets[root.slug] ?? (root: root, heads: [], chains: [root])
                entry.heads.append(h)
                if !entry.chains.contains(where: { $0.slug == owned.slug }) { entry.chains.append(owned) }
                chainBuckets[root.slug] = entry
            } else {
                soloHeads.append(h)
            }
        }

        var cards: [DenseMapList.Card] = []
        for entry in chainBuckets.values where !entry.heads.isEmpty {
            let card = buildChainCard(root: entry.root, heads: entry.heads, contributingChains: entry.chains)
            if matchesScope(card, project: project, origin: origin) { cards.append(card) }
        }
        for h in soloHeads {
            let card = buildSoloCard(headId: h)
            if matchesScope(card, project: project, origin: origin) { cards.append(card) }
        }
        return cards.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    func resolveWatched(
        _ watchedId: String,
        live: [DenseMapList.Card],
        unfilteredLive: [DenseMapList.Card],
        older: [DenseMapList.Card],
        unfilteredMap: AgentMap
    ) -> DenseMapList.Card? {
        if watchedId.hasPrefix("swarm:") {
            let slug = String(watchedId.dropFirst("swarm:".count))
            let canonicalSlug = chains[slug].map { rootChain(of: $0).slug } ?? slug
            let canonicalId = "swarm:\(canonicalSlug)"
            let match: (DenseMapList.Card) -> Bool = { $0.id == canonicalId || $0.id == watchedId }
            if let card = unfilteredLive.first(where: match) ?? live.first(where: match) ?? older.first(where: match) {
                return card
            }
            return fallbackChainCard(slug: canonicalSlug)
        }
        if watchedId.hasPrefix("session:") {
            let sessionId = String(watchedId.dropFirst("session:".count))
            let h = head(sessionId)
            let match: (DenseMapList.Card) -> Bool = { $0.contains(sessionId: sessionId) || $0.contains(sessionId: h) }
            if let card = unfilteredLive.first(where: match) ?? live.first(where: match) ?? older.first(where: match) {
                return card
            }
            if let hidden = map.hidden.first(where: { $0.id == sessionId || $0.id == h || $0.predecessors.contains(sessionId) }) {
                return fallbackCard(for: hidden.id, unfilteredMap: unfilteredMap)
            }
            return fallbackCard(for: sessionId, unfilteredMap: unfilteredMap)
        }
        return unfilteredLive.first { $0.id == watchedId }
            ?? live.first { $0.id == watchedId }
            ?? older.first { $0.id == watchedId }
    }

    func fallbackChainCard(slug: String) -> DenseMapList.Card? {
        guard let chain = chains[slug] else { return nil }
        let root = rootChain(of: chain)
        let subtree = chains.subtree(of: root.slug)
        func collect(includeArchived: Bool) -> [String] {
            var heads: [String] = []
            var seen: Set<String> = []
            for c in subtree {
                for m in c.members where m.kind == .session {
                    let memberHead = head(m.ref)
                    guard hiddenById[memberHead] != nil || allMeta[memberHead] != nil else { continue }
                    if !includeArchived, let meta = allMeta[memberHead], meta.archived { continue }
                    if seen.insert(memberHead).inserted { heads.append(memberHead) }
                }
            }
            return heads
        }
        let heads = collect(includeArchived: false)
        let resolved = heads.isEmpty ? collect(includeArchived: true) : heads
        guard !resolved.isEmpty else { return nil }
        return buildChainCard(root: root, heads: resolved, contributingChains: subtree)
    }

    /// Synthesize a card for the currently selected session when it was hidden by filters,
    /// archived, or not yet in the live map.
    func fallbackCard(for selected: String, unfilteredMap: AgentMap) -> DenseMapList.Card? {
        if let card = cards(unfilteredMap).first(where: { $0.contains(sessionId: selected) }) {
            return card
        }
        let h = head(selected)
        guard hiddenById[h] != nil || allMeta[h] != nil || allMeta[selected] != nil else { return nil }
        if let owned = owningChain(forHead: h) ?? chains.chain(forSession: selected) {
            let root = rootChain(of: owned)
            let subtree = chains.subtree(of: root.slug)
            var heads: [String] = []
            var seen: Set<String> = []
            for chain in subtree {
                for m in chain.members where m.kind == .session {
                    let memberHead = head(m.ref)
                    guard hiddenById[memberHead] != nil || allMeta[memberHead] != nil else { continue }
                    if let meta = allMeta[memberHead], meta.archived && memberHead != h && m.ref != selected { continue }
                    if seen.insert(memberHead).inserted { heads.append(memberHead) }
                }
            }
            if seen.insert(h).inserted { heads.append(h) }
            guard !heads.isEmpty else { return nil }
            return buildChainCard(root: root, heads: heads, contributingChains: subtree)
        }
        return buildSoloCard(headId: h)
    }
}
