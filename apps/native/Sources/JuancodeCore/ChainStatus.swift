import Foundation

/// What a chain shows for one session: does it need the owner, is it blocked and why,
/// is it working, or is it done (design 'Chain statuses B', designs/sidebar-collapsed-
/// history-status.fig, juancode-jx9m.15). A failure only stays visible when something is
/// stuck on it; one nobody has to act on folds into Done as grey 'ended early'.
public enum ChainStatus: Equatable, Sendable {
    case needsYou
    case blocked(reason: String)
    case working
    case done(endedEarly: Bool)

    /// - superseded: the chain moved past this session (a later sibling took over), so a
    ///   crash here no longer blocks anything.
    /// - settled: the whole chain is over (an Older card): nothing waits on it, so a stall or
    ///   failure there is ended early, never Blocked (juancode-jx9m.17).
    public static func of(_ s: MapSession, superseded: Bool = false, settled: Bool = false) -> ChainStatus {
        switch s.status.state {
        case .needsYou: return .needsYou
        case .stalled where settled, .failed where settled: return .done(endedEarly: true)
        case .stalled: return .blocked(reason: "Stalled: stuck, or a handoff it owns was not picked up")
        case .working, .starting: return .working
        case .done, .idle: return .done(endedEarly: false)
        // An acknowledged crash settles into exited with its non-zero code.
        case .exited: return .done(endedEarly: (s.exitCode ?? 0) != 0)
        case .failed:
            guard let code = s.exitCode else { return .blocked(reason: "Never started: the prompt was not delivered") }
            return superseded || isKilled(code) ? .done(endedEarly: true) : .blocked(reason: "Crashed (exit \(code)) and nothing took over")
        }
    }

    /// 128 + SIGHUP/SIGKILL/SIGTERM: closed or killed on purpose, not a crash.
    public static func isKilled(_ exitCode: Int) -> Bool { [129, 137, 143].contains(exitCode) }

    /// Statuses of sessions in dispatch order: a session with a later sibling is superseded.
    public static func of(siblings: [MapSession]) -> [ChainStatus] {
        siblings.indices.map { of(siblings[$0], superseded: $0 < siblings.count - 1) }
    }

    /// Every pebble's status, siblings judged together (a chain's roots, a dispatcher's children).
    public static func all(in map: AgentMap) -> [String: ChainStatus] {
        var out: [String: ChainStatus] = [:]
        func level(_ list: [MapSession]) {
            for (s, status) in zip(list, of(siblings: list)) {
                out[s.id] = status
                level(s.children)
                s.subchains.forEach(chain)
            }
        }
        func chain(_ c: MapChain) { level(c.roots); c.subchains.forEach(chain) }
        map.chains.forEach(chain)
        // Unchained sessions are unrelated work: none supersedes another.
        for s in map.unchained { level([s]) }
        return out
    }

    /// The most urgent of several (a task branch's sessions); nil when there are none.
    public static func rollup(_ all: [ChainStatus]) -> ChainStatus? {
        all.min { $0.rank < $1.rank }
    }

    /// Needs you or Blocked: the attention band.
    public var needsAttention: Bool { rank < 2 }

    /// Sort order: Needs you, Blocked, Working, Done, ended early.
    public var rank: Int {
        switch self {
        case .needsYou: 0
        case .blocked: 1
        case .working: 2
        case .done(let early): early ? 4 : 3
        }
    }

    public var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .blocked: "Blocked"
        case .working: "Working"
        case .done(let early): early ? "Ended early" : "Done"
        }
    }

    public var reason: String? {
        if case .blocked(let r) = self { return r }
        return nil
    }
}
