import Foundation
import JuancodeCore
import Observation

/// The Agents at work map's built model (juancode-m3mt.19), apart from `AppModel` so the map
/// Canvas depends on it alone. Whatever `build` reads is observed; a change to any of it
/// schedules one rebuild on the next main-queue turn, however many changes land before it
/// (tracking is one-shot until that rebuild re-arms it), and the rebuilt values are assigned
/// only when they differ. Reading `map` compares nothing.
@MainActor @Observable final class MapStore {
    typealias Built = (map: AgentMap, groups: [MapProjects.Group], liveSessionIds: Set<String>)

    private(set) var map: AgentMap
    /// Top-level project and origin groups of `map`.
    private(set) var groups: [MapProjects.Group]
    /// Navigation over `map`, rebuilt with it.
    private(set) var nav: MapNavigation
    /// Live, non-archived, non-external agent session ids present on `map`.
    private(set) var liveSessionIds: Set<String>

    /// Surface rebuilds are scoped to the requested session, never the selected sidebar row.
    private(set) var terminalRefresh: [String: Int] = [:]

    func refreshTerminal(_ id: String) {
        terminalRefresh[id, default: 0] &+= 1
    }

    /// Active open sessions in the given map scope. Reads `groups` and `liveSessionIds` only,
    /// so activity frames that leave live membership unchanged do not invalidate callers.
    func openSessionCount(project: String?, origin: MapProjects.OriginFilter?) -> Int {
        guard !liveSessionIds.isEmpty else { return 0 }
        var total = 0
        for group in groups where group.matches(project: project, origin: origin) {
            for id in group.sessions where liveSessionIds.contains(id) {
                total += 1
            }
        }
        return total
    }

    /// Builds so far, for tests.
    @ObservationIgnored private(set) var builds = 1
    @ObservationIgnored private let build: @MainActor () -> Built?
    @ObservationIgnored private let relay: Relay

    /// `build` must succeed now; it returns nil once its source is gone, and the store then stops.
    init(build: @escaping @MainActor () -> Built?) {
        let relay = Relay()
        let built = Self.tracked(build, relay)!
        self.build = build
        self.relay = relay
        self.map = built.map
        self.groups = built.groups
        self.liveSessionIds = built.liveSessionIds
        nav = MapNavigation(built.map)
        relay.store = self
    }

    /// Builds now, observing the inputs again, and assigns what changed.
    func rebuild() {
        guard let built = Self.tracked(build, relay) else { return }
        builds += 1
        if built.map != self.map { self.map = built.map; nav = MapNavigation(built.map) }
        if built.groups != self.groups { self.groups = built.groups }
        if built.liveSessionIds != self.liveSessionIds { self.liveSessionIds = built.liveSessionIds }
    }

    private static func tracked(_ build: @MainActor () -> Built?,
                                _ relay: Relay) -> Built? {
        withObservationTracking(build) { [weak relay] in
            DispatchQueue.main.async { MainActor.assumeIsolated { relay?.store?.rebuild() } }
        }
    }

    /// Lets the first tracked build, run before `self` exists, reach the store.
    @MainActor private final class Relay { weak var store: MapStore? }
}
