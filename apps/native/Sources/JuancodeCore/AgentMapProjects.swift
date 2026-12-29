import Foundation
import os

/// The project and origin filters on the Agents at work map:
/// which repo(s) each top-level group works in, and where it started (an Assistant chat vs
/// by hand). A group is a root chain or an unchained pebble tree, in the map's order
/// (`chains` then `unchained`), and it shows or hides whole: filtering never splits a chain
/// or moves a seat.
public enum MapProjects {
    /// Filter by where a chain or solo session started — orthogonal to which repo it works in.
    public enum OriginFilter: Equatable, Hashable, Sendable {
        /// Spawned by a specific Assistant chat (by lineage head session id).
        case assistant(String)
        /// Started directly by the user (not dispatched from an Assistant chat).
        case byHand
    }

    public struct Group: Equatable, Sendable {
        /// Primary repo root (majority of non-oracle sessions; non-oracle lead breaks ties).
        /// Nil when the group has no non-oracle repo sessions (e.g. a standalone Assistant chat).
        public var project: String?
        /// Distinct repo roots this group runs non-oracle sessions in, primary first.
        public var projects: [String]
        /// Non-oracle session count per repo root within this group.
        public var projectCounts: [String: Int]
        public var sessionProjects: [String: String] = [:]
        /// Every pebble in the group, nested chains included.
        public var sessions: [String]
        /// Non-oracle sessions in the group (sessions that represent repo work).
        public var workSessions: [String]
        /// Originating Assistant chat when spawned from Assistant; nil when started by hand
        /// or for a standalone Assistant chat pebble.
        public var origin: MapAssistantOrigin?
        /// True for a top-level chain, false for an unchained session/group.
        public var isChain: Bool
        /// Chain slug when `isChain` is true.
        public var chainSlug: String?
        /// True when every session in this group is an Assistant control-dir session (no repo work).
        public var isAssistantOnly: Bool

        public init(
            project: String?,
            projects: [String] = [],
            projectCounts: [String: Int] = [:],
            sessions: [String],
            workSessions: [String]? = nil,
            origin: MapAssistantOrigin? = nil,
            isChain: Bool = false,
            chainSlug: String? = nil,
            isAssistantOnly: Bool = false
        ) {
            self.project = project
            self.projects = projects.isEmpty ? project.map { [$0] } ?? [] : projects
            self.projectCounts = projectCounts.isEmpty ? (project.map { [$0: sessions.count] } ?? [:]) : projectCounts
            self.sessions = sessions
            self.workSessions = workSessions ?? sessions
            self.origin = origin
            self.isChain = isChain
            self.chainSlug = chainSlug
            self.isAssistantOnly = isAssistantOnly
        }

        /// True when this group runs non-oracle sessions in more than one repo.
        public var isCrossRepo: Bool { projects.count > 1 }

        /// Concise multi-repo breakdown when a group spans >1 repo, e.g. "juancode (2) · luma-core (1)".
        public var multiRepoSummary: String? {
            guard projects.count > 1 else { return nil }
            return projects.map { "\(MapProjects.name($0)) (\(projectCounts[$0] ?? 0))" }.joined(separator: " · ")
        }

        /// Whether this group matches the active repo project and origin filters.
        public func matches(project: String?, origin: OriginFilter?) -> Bool {
            if let project, projectCounts[project] == nil { return false }
            if let origin {
                switch origin {
                case let .assistant(chatId):
                    if self.origin?.id != chatId { return false }
                case .byHand:
                    if self.origin != nil || isAssistantOnly { return false }
                }
            }
            return true
        }
    }

    /// Summary of one repo in the "Projects — where the work runs" picker section.
    public struct ProjectSummary: Equatable, Sendable, Identifiable {
        public var project: String
        /// Non-oracle sessions running in this repo (never inflated by other repos in a cross-repo chain).
        public var sessionCount: Int
        /// Top-level chains touching this repo.
        public var chainCount: Int
        /// Top-level unchained groups touching this repo.
        public var soloCount: Int
        /// Top-level groups touching this repo that started from an Assistant chat.
        public var assistantStartedCount: Int
        /// Cross-repo chains touching this repo.
        public var crossRepoChainCount: Int

        public var id: String { project }

        /// Concise subtitle for the picker row, e.g. "2 chains · 1 solo · 1 from Assistant".
        public var subtitle: String {
            var parts: [String] = []
            if chainCount > 0 { parts.append("\(chainCount) chain\(chainCount == 1 ? "" : "s")") }
            if soloCount > 0 { parts.append("\(soloCount) solo") }
            if assistantStartedCount > 0 { parts.append("\(assistantStartedCount) from Assistant") }
            return parts.joined(separator: " · ")
        }
    }

    /// Summary of one entry in the "Started from" picker section.
    public struct OriginSummary: Equatable, Sendable, Identifiable {
        public var filter: OriginFilter
        public var title: String
        public var chainCount: Int
        public var soloCount: Int
        public var sessionCount: Int
        /// Distinct repos touched by work from this origin, sorted by name.
        public var repos: [String]

        public var id: String {
            switch filter {
            case let .assistant(id): "assistant:\(id)"
            case .byHand: "byHand"
            }
        }

        public var groupCount: Int { chainCount + soloCount }

        public var subtitle: String {
            var parts: [String] = []
            if chainCount > 0 { parts.append("\(chainCount) chain\(chainCount == 1 ? "" : "s")") }
            if soloCount > 0 { parts.append("\(soloCount) solo") }
            if !repos.isEmpty {
                let names = repos.prefix(2).map(MapProjects.name)
                let more = repos.count > 2 ? " +\(repos.count - 2)" : ""
                parts.append(names.joined(separator: ", ") + more)
            }
            return parts.joined(separator: " · ")
        }
    }

    /// True when `path` is the Oracle/Assistant control directory (`~/.juancode/oracle` or an
    /// explicit override), which holds Assistant chats rather than repo work.
    public static func isControlPath(_ path: String, controlDir: String? = nil) -> Bool {
        let dir = (controlDir?.isEmpty ?? true) ? nil : controlDir
        return controlMemo.withLock { memo in
            if memo.dir != dir { memo = ControlMemo(dir: dir) }
            if let hit = memo.hits[path] { return hit }
            let result = classifyControl(path, controlDir: dir)
            if memo.hits.count >= 8192 { memo.hits.removeAll(keepingCapacity: true) }
            memo.hits[path] = result
            return result
        }
    }

    /// `isControlPath` runs for every loaded session on every `MapStore` rebuild (~1.6/s) and the
    /// answer only changes with the path or the control dir, so it is memoized per path
    /// (juancode-m3mt.38). Cleared when the control dir changes; bounded so a path churn cannot grow it.
    private struct ControlMemo {
        var dir: String?
        var hits: [String: Bool] = [:]
    }
    private static let controlMemo = OSAllocatedUnfairLock(initialState: ControlMemo(dir: nil))

    private static func classifyControl(_ path: String, controlDir: String?) -> Bool {
        let std = standardizedPath(path)
        if let controlDir {
            let stdControl = standardizedPath(controlDir)
            if std == stdControl || std.hasPrefix(stdControl + "/") { return true }
        }
        return std.hasSuffix("/.juancode/oracle") || std.contains("/.juancode/oracle/")
    }

    // A native copy: NSHomeDirectory() is a bridged NSString, and splitting one takes Swift's slow foreign path.
    private static let home = String(decoding: Array(NSHomeDirectory().utf8), as: UTF8.self)

    /// `NSString.standardizingPath` for a path that never touches the disk: a leading `~` is the
    /// home dir, `//` and `.` collapse, `..` pops. The NSString original returns bridged strings
    /// whose comparisons fall off Swift's native UTF-8 fast path, and this runs per session per render.
    static func standardizedPath(_ path: String) -> String {
        var expanded = path
        if path == "~" || path.hasPrefix("~/") { expanded = home + path.dropFirst() }
        var out: [Substring] = []
        for part in expanded.split(separator: "/") {
            if part == "." { continue }
            if part == "..", !out.isEmpty, out.last != ".." { out.removeLast(); continue }
            if part == "..", expanded.hasPrefix("/") { continue }
            out.append(part)
        }
        let joined = out.joined(separator: "/")
        return expanded.hasPrefix("/") ? "/" + joined : joined
    }

    /// One entry per top-level group. Excludes Oracle control-dir paths; attributes each group
    /// to the repo(s) where its non-oracle sessions run (majority wins, non-oracle lead breaks ties).
    public static func groups(
        _ map: AgentMap,
        controlDir: String? = nil,
        isOracle: ((String) -> Bool)? = nil,
        originOf: ((String) -> MapAssistantOrigin?)? = nil,
        projectOf: (String) -> String?
    ) -> [Group] {
        func ids(_ s: MapSession) -> [String] { [s.id] + s.children.flatMap(ids) + s.subchains.flatMap(ids) }
        func ids(_ c: MapChain) -> [String] { c.roots.flatMap(ids) + c.subchains.flatMap(ids) }

        func makeGroup(
            members: [String],
            isChain: Bool,
            chainSlug: String?,
            recordedOrigin: MapAssistantOrigin?
        ) -> Group {
            var counts: [String: Int] = [:]
            var sessionProjects: [String: String] = [:]
            var leadProject: String?
            var work: [String] = []
            var oracleCount = 0
            for id in members {
                let raw = projectOf(id)
                let oracle = (isOracle?(id) ?? false) || (raw.map { isControlPath($0, controlDir: controlDir) } ?? false)
                if oracle {
                    oracleCount += 1
                    continue
                }
                work.append(id)
                if let p = raw, !p.isEmpty {
                    sessionProjects[id] = p
                    counts[p, default: 0] += 1
                    if leadProject == nil { leadProject = p }
                }
            }
            let ordered = counts.keys.sorted { a, b in
                let ca = counts[a] ?? 0, cb = counts[b] ?? 0
                if ca != cb { return ca > cb }
                let la = a == leadProject ? 0 : 1, lb = b == leadProject ? 0 : 1
                if la != lb { return la < lb }
                return (name(a).lowercased(), a) < (name(b).lowercased(), b)
            }
            let primary = ordered.first
            let assistantOnly = !members.isEmpty && oracleCount == members.count
            let origin = recordedOrigin ?? originOf.flatMap { lookup in members.lazy.compactMap(lookup).first }
            var group = Group(
                project: primary,
                projects: ordered,
                projectCounts: counts,
                sessions: members,
                workSessions: work,
                origin: origin,
                isChain: isChain,
                chainSlug: chainSlug,
                isAssistantOnly: assistantOnly
            )
            group.sessionProjects = sessionProjects
            return group
        }

        let chainGroups = map.chains.map { c in
            makeGroup(members: ids(c), isChain: true, chainSlug: c.slug, recordedOrigin: c.origin)
        }
        let unchainedGroups = map.unchained.map { s in
            makeGroup(members: ids(s), isChain: false, chainSlug: nil, recordedOrigin: s.origin)
        }
        return chainGroups + unchainedGroups
    }

    /// Each repo with at least one non-oracle session on the map and how many sessions run in it,
    /// by name. Cross-repo chains contribute only their sessions in each repo (no double counting).
    public static func counts(_ groups: [Group]) -> [(project: String, count: Int)] {
        var out: [String: Int] = [:]
        for g in groups {
            for (p, n) in g.projectCounts where n > 0 {
                out[p, default: 0] += n
            }
        }
        return out.map { (project: $0.key, count: $0.value) }
            .sorted { (name($0.project).lowercased(), $0.project) < (name($1.project).lowercased(), $1.project) }
    }

    /// Rich per-repo summaries for the top-bar project picker ("Projects — where the work runs").
    public static func summaries(_ groups: [Group]) -> [ProjectSummary] {
        var map: [String: ProjectSummary] = [:]
        for g in groups {
            for (p, n) in g.projectCounts where n > 0 {
                var s = map[p] ?? ProjectSummary(
                    project: p, sessionCount: 0, chainCount: 0, soloCount: 0,
                    assistantStartedCount: 0, crossRepoChainCount: 0
                )
                s.sessionCount += n
                if g.isChain {
                    s.chainCount += 1
                    if g.isCrossRepo { s.crossRepoChainCount += 1 }
                } else {
                    s.soloCount += 1
                }
                if g.origin != nil { s.assistantStartedCount += 1 }
                map[p] = s
            }
        }
        return map.values.sorted { (name($0.project).lowercased(), $0.project) < (name($1.project).lowercased(), $1.project) }
    }

    /// Origin summaries for the "Started from" section of the top-bar picker: Assistant chats
    /// that spawned work on the map, followed by "By hand" when any user-started work exists.
    public static func origins(_ groups: [Group]) -> [OriginSummary] {
        struct Acc {
            var title: String
            var chains = 0
            var solos = 0
            var sessions = 0
            var repos: Set<String> = []
        }
        var assistant: [String: Acc] = [:]
        var byHand = Acc(title: "By hand")

        for g in groups {
            let count = g.workSessions.isEmpty ? g.sessions.count : g.workSessions.count
            if let origin = g.origin {
                var acc = assistant[origin.id] ?? Acc(title: origin.title)
                if g.isChain { acc.chains += 1 } else { acc.solos += 1 }
                acc.sessions += count
                acc.repos.formUnion(g.projects)
                assistant[origin.id] = acc
            } else {
                if g.isChain { byHand.chains += 1 } else { byHand.solos += 1 }
                byHand.sessions += count
                byHand.repos.formUnion(g.projects)
            }
        }

        func sortedRepos(_ set: Set<String>) -> [String] {
            set.sorted { (name($0).lowercased(), $0) < (name($1).lowercased(), $1) }
        }

        var out = assistant.map { id, acc in
            OriginSummary(
                filter: .assistant(id),
                title: acc.title,
                chainCount: acc.chains,
                soloCount: acc.solos,
                sessionCount: acc.sessions,
                repos: sortedRepos(acc.repos)
            )
        }.sorted { (-$0.sessionCount, $0.title.lowercased(), $0.id) < (-$1.sessionCount, $1.title.lowercased(), $1.id) }

        if byHand.chains + byHand.solos > 0 {
            out.append(OriginSummary(
                filter: .byHand,
                title: byHand.title,
                chainCount: byHand.chains,
                soloCount: byHand.solos,
                sessionCount: byHand.sessions,
                repos: sortedRepos(byHand.repos)
            ))
        }
        return out
    }

    /// Accurate session count for the active filters without inflating a repo with sessions from
    /// other repos in a cross-repo chain.
    public static func sessionCount(in groups: [Group], project: String?, origin: OriginFilter? = nil) -> Int {
        var total = 0
        for g in groups where g.matches(project: project, origin: origin) {
            if let project {
                total += g.projectCounts[project] ?? 0
            } else if origin != nil {
                total += g.workSessions.isEmpty ? g.sessions.count : g.workSessions.count
            } else {
                total += g.sessions.count
            }
        }
        return total
    }

    /// The pebbles `project` and `origin` hide: every session in a group that doesn't match.
    public static func hidden(_ groups: [Group], showing project: String?, origin: OriginFilter? = nil) -> Set<String> {
        guard project != nil || origin != nil else { return [] }
        return Set(groups.filter { !$0.matches(project: project, origin: origin) }.flatMap(\.sessions))
    }

    /// The map as `project` and `origin` show it: only matching groups, so the header and
    /// state tally reflect what is drawn. `groups` is `groups(map)`; nil/nil is the whole map.
    public static func showing(_ map: AgentMap, groups: [Group], project: String?, origin: OriginFilter? = nil) -> AgentMap {
        guard (project != nil || origin != nil), groups.count == map.chains.count + map.unchained.count else { return map }
        var out = map
        out.chains = zip(map.chains, groups).filter { $1.matches(project: project, origin: origin) }.map(\.0)
        out.unchained = zip(map.unchained, groups.dropFirst(map.chains.count)).filter { $1.matches(project: project, origin: origin) }.map(\.0)
        return out
    }

    /// Which project each pebble belongs to, for attribution on the canvas (juancode-l4im.60):
    /// its own repo where known, otherwise the primary repo of its chain. Empty when
    /// the map holds at most one repo, where saying it on every group would only be clutter.
    public static func attribution(_ groups: [Group]) -> [String: String] {
        guard Set(groups.flatMap(\.projects)).count > 1 else { return [:] }
        var out: [String: String] = [:]
        for g in groups { if let p = g.project { for s in g.sessions { out[s] = g.sessionProjects[s] ?? p } } }
        return out
    }

    /// The accents a project can have, in degrees. None is near the orange (22) that means
    /// needs you or the yellow (44) that means working.
    static let hues: [Double] = [188, 255, 95, 215, 160, 290, 328, 125]

    /// A project's accent hue in 0..<1, stable across launches (FNV-1a over its name, not
    /// `hashValue`, which is seeded per process), so the canvas and the sidebar agree.
    public static func hue(_ project: String) -> Double {
        var h: UInt32 = 2_166_136_261
        for b in name(project).utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return hues[Int(h % UInt32(hues.count))] / 360
    }

    public static func name(_ project: String) -> String {
        let last = (project as NSString).lastPathComponent
        return last.isEmpty ? project : last
    }
}
