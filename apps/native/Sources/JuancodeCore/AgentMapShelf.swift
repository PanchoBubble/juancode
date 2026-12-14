import Foundation

/// A hollow's finished-work shelf on the Agents at work map. A live chain's settled members
/// (`MapExit.settled`: the process is gone and it ended done or exited) leave their seats and
/// fold onto one docked "✓ N finished" chip, so a hollow is sized for its live work, not for
/// everything that ever sat in it. Their seats stay reserved (`PebbleLayout.layout`'s
/// `folded`), so expanding the shelf puts each one back where it sat.
///
/// The owner rule holds: an open question or an unacknowledged failure is never settled, so
/// it never folds; nothing hides an unresolved owner request.
///
/// Design: designs/agents-at-work-v3-fable.fig ('Overview', 'Mid Zoom & Live Activity').
public struct MapShelf: Equatable, Sendable {
    /// Whose hollow the shelf docks on: a dispatcher's (its seat key) for the sessions it
    /// dispatched, or a chain's (its slug) for its loose members.
    public enum Host: Hashable, Sendable {
        case session(String)
        case chain(String)
    }

    public var host: Host
    /// The settled sessions, in dispatch order.
    public var sessions: [MapSession]
    /// The owner opened the shelf: its sessions stay on the map in their seats.
    public var expanded: Bool

    public var count: Int { sessions.count }

    /// Only a settled leaf folds: a dispatcher still holds its children's hollow.
    public static func foldable(_ s: MapSession) -> Bool {
        !s.isDispatcher && MapExit.settled(s.status)
    }

    /// `map` with every live chain's settled members folded onto their hollow's shelf.
    /// A chain's first root never folds: it anchors and names the chain.
    /// - expanded: shelves the owner opened; their sessions stay, and the shelf still lists them.
    /// - keep: sessions that must stay on the map whatever their state (the selection).
    public static func fold(_ map: AgentMap, expanded: Set<Host> = [], keep: Set<String> = [])
        -> (map: AgentMap, shelves: [Host: MapShelf]) {
        var shelves: [Host: MapShelf] = [:]
        var gone: Set<String> = []
        func shelve(_ list: [MapSession], on host: Host, from start: Int) -> [MapSession] {
            var out: [MapSession] = []
            for (i, s) in list.enumerated() {
                guard i >= start, foldable(s), !keep.contains(s.id), !s.predecessors.contains(where: keep.contains) else { out.append(s); continue }
                shelves[host, default: MapShelf(host: host, sessions: [], expanded: expanded.contains(host))].sessions.append(s)
                if expanded.contains(host) { out.append(s) } else { gone.insert(s.id) }
            }
            return out
        }
        func session(_ s: MapSession) -> MapSession {
            var s = s
            s.children = shelve(s.children, on: .session(s.seatKey), from: 0).map(session)
            s.subchains = s.subchains.map(chain)
            return s
        }
        func chain(_ c: MapChain) -> MapChain {
            var c = c
            c.roots = shelve(c.roots, on: .chain(c.slug), from: 1).map(session)
            c.subchains = c.subchains.map(chain)
            return c
        }
        var out = map
        out.chains = map.chains.map(chain)
        out.links = map.links.filter { !gone.contains($0.from) && !gone.contains($0.to) }
        return (out, shelves)
    }

    // MARK: - Cell-filling pebbles

    /// Room left between two pebbles, and between a pebble and its hollow's rim, in world points.
    public static let fillGap = PebbleLayout.rim / 2
    /// Overview targets in screen points: leads up to 58, workers up to 44.
    public static let leadCap = 58.0
    public static let workerCap = 44.0

    /// How much a hollow's pebbles may grow together (1…φ) before any two touch or one
    /// passes the rim: a hollow whose shelf took its settled members fills with its live ones.
    /// One factor per hollow keeps a lead larger than its workers.
    public static func fillScale(hollow: PebbleCircle, members: [PebbleCircle]) -> Double {
        var k = PebbleLayout.phi
        for (i, a) in members.enumerated() {
            let fromCentre = hypot(a.center.x - hollow.center.x, a.center.y - hollow.center.y)
            if a.radius > 0 { k = min(k, (hollow.radius - fillGap - fromCentre) / a.radius) }
            for b in members[(i + 1)...] where a.radius + b.radius > 0 {
                k = min(k, (hypot(a.center.x - b.center.x, a.center.y - b.center.y) - fillGap) / (a.radius + b.radius))
            }
        }
        return max(1, k)
    }

    /// A pebble's on-screen diameter: its world size grown by its hollow's `fill`, at `zoom`,
    /// capped at the lead / worker targets, and never smaller than the plain pebble
    /// (`base` × min(zoom, 1)). A crowded hollow (fill 1) keeps the small dots it always had.
    public static func cellDiameter(base: Double, fill: Double, zoom: Double, lead: Bool) -> Double {
        max(base * min(zoom, 1), min(lead ? leadCap : workerCap, base * fill * zoom))
    }
}
