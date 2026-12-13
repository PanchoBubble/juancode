import Foundation

/// The map's one work composer (designs/agents-at-work-v3-fable.fig, 'Create Session & Add
/// Task'): what it is aimed at, and the pure rules that pre-aim it.
public enum MapComposerTarget: Identifiable, Equatable, Sendable {
    /// Flow A: add a task to a chain; `selected` is a session of it the owner had selected.
    case addTask(chain: String, selected: String?)
    /// Flow B: a new session beside `session`: its child, or a sibling under its dispatcher.
    case startInChain(session: String, sibling: Bool)
    /// Flow C: a new chain or solo session in `project`.
    case new(project: String)

    public var id: String {
        switch self {
        case let .addTask(chain, selected): "task/\(chain)/\(selected ?? "")"
        case let .startInChain(session, sibling): "in/\(session)/\(sibling)"
        case let .new(project): "new/\(project)"
        }
    }
}

/// Where a Flow A task goes.
public enum MapTaskRouting: Hashable, Sendable, CaseIterable {
    /// Queued to the chain's lead, which decides who does it.
    case lead
    /// A new loose session in the chain.
    case newInChain
    /// A new session under the selected one.
    case underSelected
}

public enum AgentMapComposerModel {
    /// A session that can still take a queued prompt: running, or asleep and resumable.
    static func reachable(_ s: SessionMeta) -> Bool { s.status == .running || s.dormant }

    /// The chain's lead: its reachable orchestrator, else its first reachable root (a
    /// member no other member dispatched), else its first reachable session. Nil when no
    /// session member can take a prompt.
    public static func lead(of chain: Chain, sessions: [SessionMeta],
                            dispatcher: (String) -> String? = { _ in nil }) -> SessionMeta? {
        let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let members = chain.members.filter { $0.kind == .session }
        let refs = Set(members.map(\.ref))
        func meta(_ m: ChainMember) -> SessionMeta? { byId[m.ref].flatMap { reachable($0) ? $0 : nil } }
        if let m = members.first(where: { $0.role == "orchestrator" && meta($0) != nil }) { return meta(m) }
        if let m = members.first(where: { meta($0) != nil && !(dispatcher($0.ref).map(refs.contains) ?? false) }) {
            return meta(m)
        }
        return members.lazy.compactMap(meta).first
    }

    /// Flow A's default: the lead decides when there is one, else a new session in the chain.
    public static func defaultRouting(lead: SessionMeta?) -> MapTaskRouting {
        lead == nil ? .newInChain : .lead
    }

    /// The routings Flow A offers: the lead only with one, under-selected only with a selection.
    public static func routings(lead: SessionMeta?, selected: String?) -> [MapTaskRouting] {
        MapTaskRouting.allCases.filter {
            switch $0 {
            case .lead: lead != nil
            case .newInChain: true
            case .underSelected: selected != nil
            }
        }
    }

    /// Flow B's parent: the session itself for a child, its dispatcher for a sibling (nil:
    /// a loose member of the chain, since the session leads it).
    public static func parent(of session: String, sibling: Bool, dispatcher: (String) -> String?) -> String? {
        sibling ? dispatcher(session) : session
    }

    /// Flow C's project: the first candidate (clicked territory, map filter, selection, recent
    /// sessions) that is a real repo that is a real repo, never the Assistant's control dir
    /// (`~/.juancode/oracle`), which is not a project a session should start in.
    public static func project(among candidates: [String?], fallback: String, controlDir: String? = nil) -> String {
        candidates.lazy.compactMap { $0 }.first { !MapProjects.isControlPath($0, controlDir: controlDir) } ?? fallback
    }

    /// The composer's project menu: `roots` plus `current`, without the control dir, sorted.
    public static func projects(_ roots: [String], current: String, controlDir: String? = nil) -> [String] {
        Set(roots + [current]).filter { !MapProjects.isControlPath($0, controlDir: controlDir) }.sorted()
    }

    /// The territory (topmost last) whose world rect holds `point`.
    public static func territory(at point: CGPoint, in territories: [(project: String, rect: CGRect)]) -> String? {
        territories.last { $0.rect.contains(point) }?.project
    }

    /// Flow A's recipient line: "Working now · runs after current turn, 2 ahead in queue".
    public static func recipientStatus(activity: SessionActivity?, dormant: Bool, queued: Int) -> String {
        let ahead = queued == 0 ? "" : ", \(queued) ahead in queue"
        if dormant { return "Asleep · resumes for it\(ahead)" }
        if activity == .busy { return "Working now · runs after current turn\(ahead)" }
        return "Idle · runs next\(ahead)"
    }
}
