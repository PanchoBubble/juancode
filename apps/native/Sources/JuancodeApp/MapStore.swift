import Foundation
import JuancodeCore
import Observation

/// The Agents at work map's built model (juancode-m3mt.19), apart from `AppModel` so the map
/// Canvas depends on it alone. Whatever `build` reads is observed; a change to any of it
/// schedules one rebuild on the next main-queue turn, however many changes land before it
/// (tracking is one-shot until that rebuild re-arms it), and the rebuilt values are assigned
/// only when they differ. Reading `map` compares nothing.
@MainActor @Observable final class MapStore {
    private(set) var map: AgentMap
    /// Top-level project and origin groups of `map`.
    private(set) var groups: [MapProjects.Group]
    /// Navigation over `map`, rebuilt with it.
    private(set) var nav: MapNavigation

    /// Surface rebuilds are scoped to the requested session, never the selected sidebar row.
    private(set) var terminalRefresh: [String: Int] = [:]

    func refreshTerminal(_ id: String) {
        terminalRefresh[id, default: 0] &+= 1
    }

    /// Builds so far, for tests.
    @ObservationIgnored private(set) var builds = 1
    @ObservationIgnored private let build: @MainActor () -> (AgentMap, [MapProjects.Group])?
    @ObservationIgnored private let relay: Relay

    /// `build` must succeed now; it returns nil once its source is gone, and the store then stops.
    init(build: @escaping @MainActor () -> (AgentMap, [MapProjects.Group])?) {
        let relay = Relay()
        let (map, groups) = Self.tracked(build, relay)!
        self.build = build
        self.relay = relay
        self.map = map
        self.groups = groups
        nav = MapNavigation(map)
        relay.store = self
    }

    /// Builds now, observing the inputs again, and assigns what changed.
    func rebuild() {
        guard let (map, groups) = Self.tracked(build, relay) else { return }
        builds += 1
        if map != self.map { self.map = map; nav = MapNavigation(map) }
        if groups != self.groups { self.groups = groups }
    }

    private static func tracked(_ build: @MainActor () -> (AgentMap, [MapProjects.Group])?,
                                _ relay: Relay) -> (AgentMap, [MapProjects.Group])? {
        withObservationTracking(build) { [weak relay] in
            DispatchQueue.main.async { MainActor.assumeIsolated { relay?.store?.rebuild() } }
        }
    }

    /// Lets the first tracked build, run before `self` exists, reach the store.
    @MainActor private final class Relay { weak var store: MapStore? }
}
