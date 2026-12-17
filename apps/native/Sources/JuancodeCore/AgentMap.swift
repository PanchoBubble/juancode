import Foundation

/// The Agents at work map's model (juancode-l4im.3): the tree the pebble layout places,
/// built from what the app already holds. Chains with their nested chains, each
/// session under the session that dispatched it, a context successor in its
/// predecessor's seat, unchained sessions on their own, plus the task handoffs and PR
/// watches drawn between them. Pure, so it is rebuilt on every activity change while
/// seats (`MapSeats`) live apart and never move.
///
/// Design: designs/pebbles-v2-fable.fig ('States and motion', 'Overview', 'Phi rule');
/// rules in docs/design/agents-at-work/README.md.

/// The eight map states. Colour means state and nothing else.
public enum MapState: String, Sendable, CaseIterable {
    case working, starting, needsYou, stalled, failed, done, idle, exited
}

/// A session's state on the map, with "process gone" kept apart: the design draws
/// needs you and failed hollow, done and exited as a shell, when the process is gone.
public struct MapStatus: Equatable, Sendable {
    public var state: MapState
    public var processGone: Bool
    /// Needs you in its terminal form (a prompt answered in the terminal), not a question.
    public var terminal: Bool

    public init(state: MapState, processGone: Bool, terminal: Bool = false) {
        self.state = state
        self.processGone = processGone
        self.terminal = terminal
    }

    /// The first state the evidence supports, in the README's order, except that an
    /// open question wins over everything: it can outlive its process (and a failure),
    /// and the map must never hide an owner request.
    /// - meta: the session's row, nil when the store no longer has it.
    /// - openQuestion: the Needs you panel lists a question from this session.
    /// - stalledHandoff: it owns an open handoff whose standing is stalled.
    /// - stuck: the daemon flagged it stuck (repeating one call, or quiet while claiming to
    ///   work). A busy session is never Stalled (juancode-l4im.35): an orchestrator waiting on
    ///   its children is quiet and busy, so the flag only counts once the turn has ended.
    /// - memberDone: its chain marked it done.
    public static func of(_ meta: SessionMeta?, activity: SessionActivity?, openQuestion: Bool,
                          stalledHandoff: Bool = false, stuck: Bool = false, memberDone: Bool = false,
                          waitingIgnored: Bool = false) -> MapStatus {
        let gone = meta.map { $0.status != .running || $0.dormant } ?? true
        if openQuestion { return MapStatus(state: .needsYou, processGone: gone) }
        guard let meta else { return MapStatus(state: memberDone ? .done : .exited, processGone: true) }
        let running = !gone
        let delivery = meta.promptDelivery?.state
        if delivery == "refused" || delivery == "failed" { return MapStatus(state: .failed, processGone: gone) }
        // A reaped (dormant) session was put to sleep on purpose; only a real crash is a failure.
        if !running, !meta.dormant, let code = meta.exitCode, code != 0 {
            return MapStatus(state: .failed, processGone: true)
        }
        if running, activity == .waitingInput, !waitingIgnored {
            return MapStatus(state: .needsYou, processGone: false, terminal: true)
        }
        if running, activity == .busy { return MapStatus(state: .working, processGone: false) }
        if running, stuck || stalledHandoff { return MapStatus(state: .stalled, processGone: false) }
        if memberDone, delivery != "pending" { return MapStatus(state: .done, processGone: gone) }
        if running, activity == nil || delivery == "pending" {
            return MapStatus(state: .starting, processGone: false)
        }
        return MapStatus(state: running ? .idle : .exited, processGone: !running)
    }
}

/// The Assistant chat that spawned a top-level chain or unchained group on the map,
/// kept separate from the repo project where the work runs.
public struct MapAssistantOrigin: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// One pebble: a session, or the head of a context-succession lineage.
public struct MapSession: Equatable, Sendable, Identifiable {
    /// The live session this pebble stands for: the lineage's latest successor.
    public var id: String
    /// The stable seat key: the lineage's first session. A successor takes its
    /// predecessor's seat, so seats are keyed by this, never by `id`.
    public var seatKey: String
    public var title: String
    public var role: String?
    public var status: MapStatus
    /// Earlier sessions of the lineage, oldest first; they dock as shells beside the pebble.
    public var predecessors: [String]
    /// Sessions this one (or an earlier session of its lineage) dispatched, in dispatch order.
    public var children: [MapSession]
    /// Chains whose orchestrator this session dispatched.
    public var subchains: [MapChain]
    /// Originating Assistant chat for a top-level unchained group spawned from Assistant.
    public var origin: MapAssistantOrigin? = nil
    /// The agent CLI it runs; its icon is the pebble's mark. Claude when the row is gone.
    public var provider: ProviderId = .claude
    /// The process's exit code once it ended, nil while it runs or when unknown.
    public var exitCode: Int? = nil

    public var isDispatcher: Bool { !children.isEmpty || !subchains.isEmpty }

    /// The first real title; a blank one or a uuid says nothing (juancode-l4im.33: chips
    /// read 'b5767f1f-86f4-…'), so then the role, the project folder, or "Session".
    static func shownTitle(_ titles: [String?], role: String?, cwd: String?) -> String {
        let real = titles.lazy.compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && UUID(uuidString: $0) == nil }
        let folder = cwd.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        return real ?? role.map { "\($0) session" } ?? folder ?? "Session"
    }
}

public struct MapChain: Equatable, Sendable, Identifiable {
    public var slug: String
    public var name: String
    /// The repo most of its non-oracle sessions work in (a worktree counts as its repo), "" when unknown.
    public var project: String = ""
    /// Top-level sessions: the lead and any member with no recorded dispatcher in the
    /// chain. A loose member never gets a manufactured dispatcher.
    public var roots: [MapSession]
    /// Nested chains with no recorded dispatcher among this chain's sessions.
    public var subchains: [MapChain]
    /// Originating Assistant chat when this chain was spawned from an Assistant chat.
    public var origin: MapAssistantOrigin? = nil

    public var id: String { slug }
}

/// Where a nested chain hangs: `MapSession.subchains` of `session` in `chain`, else `MapChain.subchains`.
public struct MapChainHost: Equatable, Sendable {
    public var chain: String
    public var session: String?

    public init(chain: String, session: String? = nil) {
        self.chain = chain
        self.session = session
    }
}

public enum MapLinkKind: Equatable, Sendable {
    /// A session → session task handoff (open or historical; the record says which).
    case handoff(ChainHandoff)
    /// predecessor → successor context handover.
    case successor
    /// An explicit PR watch: watcher session → tracked PR key, with the PR's number to label it.
    case prWatch(prKey: String, number: Int)
}

/// A link drawn between pebbles. Dispatch is the tree itself and is not repeated here.
public struct MapLink: Equatable, Sendable {
    public var from: String
    public var to: String
    public var kind: MapLinkKind
}

public struct AgentMap: Equatable, Sendable {
    public var chains: [MapChain]
    /// Sessions in no active chain, each under its unchained dispatcher if it has one.
    public var unchained: [MapSession]
    public var links: [MapLink]
    /// Sessions kept off the default field (juancode-l4im.28): unchained sessions and root chains
    /// with nothing running, nothing asking the owner and nothing pinned back. History lists them.
    public var hidden: [MapSession] = []
    /// Each nested chain's parent and the parent's member that dispatched its lead (nil when
    /// none did), as the tree above places it; hidden chains included (the sidebar nests by it).
    public var chainHosts: [String: MapChainHost] = [:]

    /// Every pebble, depth first.
    public var sessions: [MapSession] {
        var out: [MapSession] = []
        func walk(_ s: MapSession) { out.append(s); s.children.forEach(walk); s.subchains.forEach(walkChain) }
        func walkChain(_ c: MapChain) { c.roots.forEach(walk); c.subchains.forEach(walkChain) }
        chains.forEach(walkChain)
        unchained.forEach(walk)
        return out
    }

    /// Follow a replaced live seat, while leaving explicit predecessor history open.
    public func replacementSelection(for selected: String?, previous: [MapSession]) -> String? {
        guard let selected, previous.contains(where: { $0.id == selected }) else { return nil }
        return (sessions + hidden).first { $0.predecessors.contains(selected) }?.id
    }

    /// The links as pairs of pebble seat keys, for `PebbleLayout`'s link affinity
    /// (juancode-l4im.57). Two sessions watching the same PR count as linked.
    public var layoutLinks: [(String, String)] {
        var key: [String: String] = [:]
        for s in sessions { key[s.id] = s.seatKey; for p in s.predecessors { key[p] = s.seatKey } }
        var out: [(String, String)] = []
        var watchers: [String: [String]] = [:]
        for l in links {
            guard let a = key[l.from] else { continue }
            if case .prWatch(let pr, _) = l.kind { watchers[pr, default: []].append(a) }
            if let b = key[l.to], a != b { out.append((a, b)) }
        }
        for ws in watchers.values { for (a, b) in zip(ws, ws.dropFirst()) where a != b { out.append((a, b)) } }
        return out
    }

    /// Pebbles per state, for the tally.
    public var tally: [MapState: Int] {
        sessions.reduce(into: [:]) { $0[$1.status.state, default: 0] += 1 }
    }

    /// - sessions: the store's rows; archived and non-agent rows stay off the map.
    /// - questionAskers: sessions the Needs you panel lists a question for (chain_ask or prose);
    ///   a question an earlier session of a lineage asked shows on the lineage's pebble.
    /// - stuck: sessions the daemon currently flags stuck.
    /// - acknowledgedFailures: failures the owner acknowledged (`MapExit`); they settle into a
    ///   shell instead of staying full size and red.
    public static func build(sessions: [SessionMeta], activities: [String: SessionActivity],
                             chains book: ChainBook, handoffs: [ChainHandoff],
                             trackedPrs: [TrackedPr], questionAskers: Set<String>,
                             stuck: Set<String> = [], acknowledgedFailures: Set<String> = [],
                             pinned: Set<String> = [], results: [AttentionItem] = [],
                             oracleControlDir: String? = nil,
                             ignoredWaiting: Set<String> = []) -> AgentMap {
        // Saved results persist across turns and reactivation; unresolved turn-end completions
        // only mark non-orchestrator workers until work resumes.
        let savedResults = Set(results.compactMap { $0.result != nil ? $0.sessionId : nil })
        let unresolvedCompletions = Set(results.compactMap { item in
            item.kind == "completion" && !item.resolved && item.source != "program" ? item.sessionId : nil
        })
        let roles = Dictionary(results.compactMap { item in item.result?.role.map { (item.sessionId, $0) } },
                               uniquingKeysWith: { a, _ in a })
        let rows = sessions.filter { $0.kind == .agent && !$0.archived }
        let meta = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let allMeta = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // Context succession: fold each lineage onto its latest session.
        var successor: [String: String] = [:]
        for r in rows.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            if let old = r.successorOf, old != r.id { successor[old] = r.id }
        }
        func head(_ id: String) -> String {
            var at = id, seen: Set<String> = [id]
            while let n = successor[at], seen.insert(n).inserted { at = n }
            return at
        }
        func lineage(_ headId: String) -> [String] {  // oldest first, ending at headId
            var out = [headId], seen: Set<String> = [headId]
            while let old = (meta[out[0]] ?? allMeta[out[0]])?.successorOf, seen.insert(old).inserted { out.insert(old, at: 0) }
            return out
        }
        func isOracle(_ id: String) -> Bool {
            guard let row = allMeta[id] else { return false }
            return MapProjects.isControlPath(row.cwd, controlDir: oracleControlDir)
        }
        func oracleOrigin(_ id: String) -> MapAssistantOrigin {
            let h = head(id)
            let row = allMeta[h] ?? allMeta[id]
            let title = MapSession.shownTitle([row?.title], role: nil, cwd: nil)
            return MapAssistantOrigin(id: h, title: title == "Session" ? "Assistant" : title)
        }
        /// Walks dispatch ancestry (including context-succession lineages) to find the
        /// originating Assistant chat, if any.
        func assistantOrigin(ofSession id: String) -> MapAssistantOrigin? {
            var cur: String? = head(id)
            var seen: Set<String> = []
            while let c = cur, seen.insert(c).inserted {
                let line = lineage(c)
                if let o = line.first(where: isOracle) { return oracleOrigin(o) }
                let parent = line.lazy.compactMap { allMeta[$0]?.parentSessionId }.first
                cur = parent.map(head)
            }
            return nil
        }
        // A lineage hangs off whoever dispatched its first session, so a successor (which
        // often records no parent of its own) keeps its predecessor's hollow and seat.
        func dispatchedBy(_ headId: String) -> String? {
            lineage(headId).lazy.compactMap { meta[$0]?.parentSessionId }.first.map(head)
        }

        let stalledOwners = Set(handoffs.filter { h in
            guard h.isOpen, let t = h.target.sessionId else { return false }
            return h.standing(owner: meta[t], activity: activities[t]) == .stalled
        }.compactMap(\.target.sessionId))

        let chains = book.active
        let chained = Set(chains.flatMap { $0.members.filter { $0.kind == .session }.map { head($0.ref) } })

        // A dispatched chain hangs under the session that dispatched its orchestrator.
        func dispatcher(of chain: Chain) -> String? {
            let s = chain.members.filter { $0.kind == .session }
            let lead = s.first { $0.role == "orchestrator" } ?? s.first
            return lead.flatMap { dispatchedBy(head($0.ref)) }
        }

        let liveDispatchers = Set(rows.compactMap { r -> String? in
            let h = head(r.id)
            guard meta[h]?.status == .running, meta[h]?.dormant == false,
                  let p = dispatchedBy(h), p != h else { return nil }
            return p
        })
        func hasLiveSession(_ s: MapSession) -> Bool {
            !s.status.processGone || s.children.contains(where: hasLiveSession)
                || s.subchains.contains(where: hasLiveChain)
        }
        func hasLiveChain(_ c: MapChain) -> Bool {
            c.roots.contains(where: hasLiveSession) || c.subchains.contains(where: hasLiveChain)
        }
        var placed = Set<String>()
        func pebble(_ headId: String, member: [String: ChainMember], childrenOf: [String: [String]],
                    chainsUnder: [String: [Chain]]) -> MapSession {
            placed.insert(headId)
            let line = lineage(headId)
            let row = meta[headId]
            var kids: [MapSession] = []
            for kid in childrenOf[headId] ?? [] where !placed.contains(kid) {
                kids.append(pebble(kid, member: member, childrenOf: childrenOf, chainsUnder: chainsUnder))
            }
            let subchains = (chainsUnder[headId] ?? []).map(mapChain)
            // A lead's successor may not be a chain member itself; it inherits the lineage's role.
            let role = line.reversed().lazy.compactMap { member[$0]?.role ?? roles[$0] }.first
            let running = row?.status == .running && row?.dormant == false
            let hasSavedResult = line.contains(where: savedResults.contains)
            let isOrchestratorOrDispatcher = role == "orchestrator" || hasSavedResult
                || liveDispatchers.contains(headId)
                || kids.contains(where: hasLiveSession) || subchains.contains(where: hasLiveChain)
            let completionDone = running
                ? (!isOrchestratorOrDispatcher && line.contains(where: unresolvedCompletions.contains))
                : (hasSavedResult || line.contains(where: unresolvedCompletions.contains))
            var status = MapStatus.of(row, activity: activities[headId],
                                      openQuestion: line.contains(where: questionAskers.contains),
                                      stalledHandoff: stalledOwners.contains(headId),
                                      stuck: stuck.contains(headId),
                                      memberDone: member[headId]?.done == true || completionDone,
                                      waitingIgnored: ignoredWaiting.contains(headId))
            if status.state == .failed, acknowledgedFailures.contains(headId) {
                status = MapStatus(state: status.processGone ? .exited : .idle, processGone: status.processGone)
            }
            return MapSession(
                id: headId, seatKey: line[0],
                title: MapSession.shownTitle([row?.title, member[headId]?.title], role: line.reversed().lazy.compactMap { member[$0]?.role }.first, cwd: row?.cwd),
                role: role, status: status,
                predecessors: Array(line.dropLast()), children: kids,
                subchains: subchains,
                provider: row?.provider ?? .claude, exitCode: row?.exitCode)
        }

        // `order`'s sessions (folded to lineage heads), each under its dispatcher when that
        // is one of them, children in dispatch order. A session already on the map (in an
        // earlier chain) is not drawn twice.
        func tree(_ order: [String], member: [String: ChainMember],
                  chainsUnder: [String: [Chain]]) -> [MapSession] {
            var heads: [String] = [], seen = placed
            for h in order.map(head) where seen.insert(h).inserted { heads.append(h) }
            let members = Set(heads)
            var childrenOf: [String: [String]] = [:]
            var roots: [String] = []
            for h in heads.sorted(by: { (meta[$0]?.createdAt ?? 0, $0) < (meta[$1]?.createdAt ?? 0, $1) }) {
                if let p = dispatchedBy(h), p != h, members.contains(p) {
                    childrenOf[p, default: []].append(h)
                } else {
                    roots.append(h)
                }
            }
            var out: [MapSession] = []
            for r in heads where roots.contains(r) && !placed.contains(r) {
                out.append(pebble(r, member: member, childrenOf: childrenOf, chainsUnder: chainsUnder))
            }
            // A dispatch cycle leaves no root; surface its sessions flat rather than drop them.
            for h in heads where !placed.contains(h) {
                out.append(pebble(h, member: member, childrenOf: [:], chainsUnder: chainsUnder))
            }
            return out
        }

        var chainSeen = Set<String>()
        var hosts: [String: MapChainHost] = [:]
        func mapChain(_ chain: Chain) -> MapChain {
            chainSeen.insert(chain.slug)
            let sessionMembers = chain.members.filter { $0.kind == .session }
            let member = Dictionary(sessionMembers.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
            // A predecessor that left the chain still folds into its successor's seat.
            let members = Set(sessionMembers.map { head($0.ref) }).subtracting(placed)
            var under: [String: [Chain]] = [:]
            var loose: [Chain] = []
            for child in chains where child.parent == chain.slug && !chainSeen.contains(child.slug) {
                if let d = dispatcher(of: child), members.contains(d) {
                    under[d, default: []].append(child)
                    hosts[child.slug] = MapChainHost(chain: chain.slug, session: d)
                } else {
                    loose.append(child)
                    hosts[child.slug] = MapChainHost(chain: chain.slug)
                }
            }
            let roots = tree(sessionMembers.map(\.ref), member: member, chainsUnder: under)
            let subchains = loose.filter { !chainSeen.contains($0.slug) }.map(mapChain)
            // A chain named after its project, a hash or a uuid says nothing: show its lead's title.
            let lead = roots.first
            func firstNonOracle(_ s: MapSession) -> MapSession? {
                if !isOracle(s.id) { return s }
                return s.children.lazy.compactMap(firstNonOracle).first
                    ?? s.subchains.lazy.compactMap { $0.roots.lazy.compactMap(firstNonOracle).first }.first
            }
            let workLead = roots.lazy.compactMap(firstNonOracle).first
            func project(_ id: String) -> String? {
                guard let row = meta[id], !MapProjects.isControlPath(row.cwd, controlDir: oracleControlDir) else { return nil }
                return URL(fileURLWithPath: projectCwd(for: row.cwd)).lastPathComponent
            }
            // The project most non-oracle members work in; the non-oracle lead's breaks a tie.
            var counts = Dictionary(sessionMembers.compactMap { project($0.ref) }.map { ($0, 1) }, uniquingKeysWith: +)
            if counts.isEmpty {
                func allIds(_ s: MapSession) -> [String] { [s.id] + s.children.flatMap(allIds) + s.subchains.flatMap(allChainIds) }
                func allChainIds(_ c: MapChain) -> [String] { c.roots.flatMap(allIds) + c.subchains.flatMap(allChainIds) }
                let desc = roots.flatMap(allIds) + subchains.flatMap(allChainIds)
                counts = Dictionary(desc.compactMap(project).map { ($0, 1) }, uniquingKeysWith: +)
            }
            let leadProject = workLead.flatMap { project($0.id) }
            let main = counts.sorted { (-$0.value, $0.key == leadProject ? 0 : 1, $0.key) < (-$1.value, $1.key == leadProject ? 0 : 1, $1.key) }.first?.key
            let nameLead = workLead ?? lead
            let name = ChainFold.displayName(chain.name, project: main ?? leadProject ?? "",
                                             firstMemberTitle: nameLead?.title)
            let hasWork = workLead != nil || subchains.contains { !$0.project.isEmpty }
            let origin: MapAssistantOrigin? = hasWork
                ? (roots.lazy.compactMap { assistantOrigin(ofSession: $0.id) }.first
                    ?? sessionMembers.lazy.compactMap { assistantOrigin(ofSession: $0.ref) }.first)
                : nil
            return MapChain(slug: chain.slug, name: name, project: main ?? "", roots: roots,
                            subchains: subchains, origin: origin)
        }

        let roots = chains.filter { c in c.parent.flatMap { book[$0] }?.isActive != true }
        var mapped = roots.map(mapChain)
        func live(_ s: MapSession) -> Bool {
            s.status.state == .needsYou || !s.status.processGone || (pinned.contains(s.id) || s.predecessors.contains(where: pinned.contains))
        }
        var hidden: [MapSession] = []
        // Split at retired dispatchers so a live descendant cannot resurrect its entire tree.
        var promoted: [MapSession] = []
        func visible(_ session: MapSession) -> MapSession? {
            var s = session
            let children = s.children.compactMap(visible)
            if live(s) {
                s.children = children
                return s
            }
            promoted += children
            s.children = []
            hidden.append(s)
            return nil
        }
        func hasNonOracle(_ s: MapSession) -> Bool {
            !isOracle(s.id) || s.children.contains(where: hasNonOracle)
                || s.subchains.contains { $0.roots.contains(where: hasNonOracle) }
        }
        let free = rows.filter { !chained.contains(head($0.id)) }
        let solo = tree(free.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map(\.id), member: [:], chainsUnder: [:])
            .compactMap(visible)
        let unchained = (solo + promoted).map { root -> MapSession in
            var s = root
            if hasNonOracle(s) { s.origin = assistantOrigin(ofSession: s.id) }
            return s
        }

        // Active chains keep their structure and fold finished members onto shelves.
        mapped = mapped.filter { c in
            let all = AgentMap(chains: [c], unchained: [], links: []).sessions
            if all.contains(where: live) { return true }
            hidden += all
            return false
        }
        placed.subtract(hidden.map(\.id))

        // Links between pebbles on the map. Successors draw from the shell they replaced.
        var links: [MapLink] = []
        for r in rows {
            if let old = r.successorOf, placed.contains(head(r.id)) { links.append(MapLink(from: old, to: r.id, kind: .successor)) }
        }
        let lineagePairs = Set(links.map { "\($0.from)->\($0.to)" })
        for h in handoffs.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            guard let s = h.source.sessionId, let t = h.target.sessionId, s != t,
                  !lineagePairs.contains("\(s)->\(t)"), placed.contains(head(s)), placed.contains(head(t))
            else { continue }
            links.append(MapLink(from: head(s), to: head(t), kind: .handoff(h)))
        }
        for pr in trackedPrs where placed.contains(head(pr.sessionId)) {
            links.append(MapLink(from: head(pr.sessionId), to: pr.id, kind: .prWatch(prKey: pr.id, number: pr.number)))
        }
        var map = AgentMap(chains: mapped, unchained: unchained, links: links)
        map.hidden = hidden
        map.chainHosts = hosts
        return map
    }
}

// MARK: - Seats

/// Who holds which seat, per scope: scope key (a dispatcher's seat key, a chain
/// slug, or `MapSeats.origin`) → member key (a session's seat key, or a chain's
/// slug) → seat index. The layout engine (juancode-l4im.2) takes it and returns the
/// updated one; a seat belongs to one member for good, so this store only ever adds.
public typealias MapSeats = [String: [String: Int]]

public extension MapSeats {
    /// The scope for chains and unchained sessions around the map's origin.
    static let origin = "origin"
    /// Not a scope: session id → its pebble number (`MapSeatStore.numbers`).
    static let numbers = "number"
}

/// Persists `MapSeats` so every session keeps its seat across a relaunch.
public final class MapSeatStore: @unchecked Sendable {
    public static let defaultsKey = "agentMap.seats"
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: MapSeats?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var seats: MapSeats {
        lock.lock(); defer { lock.unlock() }
        if let cache { return cache }
        let read = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(MapSeats.self, from: $0) } ?? [:]
        cache = read
        return read
    }

    /// Store the engine's output. An existing seat is never moved or dropped here, so a
    /// stale or buggy input cannot reshuffle the map; only new assignments are added.
    public func save(_ next: MapSeats) {
        var merged = seats
        for (scope, members) in next {
            merged[scope, default: [:]].merge(members) { kept, _ in kept }
        }
        lock.lock(); defer { lock.unlock() }
        guard merged != cache else { return }
        cache = merged
        if let data = try? JSONEncoder().encode(merged) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Tidy only (juancode-l4im.18): the owner asked to repack, so `next` replaces every seat.
    /// Pebble numbers are not seats and stay.
    public func replace(_ next: MapSeats) {
        var next = next
        next[MapSeats.numbers] = seats[MapSeats.numbers]
        lock.lock(); defer { lock.unlock() }
        cache = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Each session's pebble number (juancode-l4im.54), given once and kept for good: a
    /// session new to the store gets the next number, in the order `ids` lists them (the
    /// map's dispatch order), so a later dispatch never renumbers the ones before it.
    public func numbers(for ids: [String]) -> [String: Int] {
        var numbers = seats[MapSeats.numbers] ?? [:]
        var next = (numbers.values.max() ?? 0) + 1
        var added = false
        for id in ids where numbers[id] == nil {
            numbers[id] = next
            next += 1
            added = true
        }
        if added { save([MapSeats.numbers: numbers]) }
        return numbers
    }
}
