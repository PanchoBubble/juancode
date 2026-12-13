import Foundation
import JuancodeCore

// One-shot pebble motion (juancode-l4im.13), frame 'States and motion' in
// designs/pebbles-v2-fable.fig: a new Starting pebble settles into its seat once (320 ms),
// a state change cross-fades (180 ms), a process end shrinks the pebble to its shell
// (240 ms). The loops (halo breathes, beacon swells) live in `PebbleArt.draw`.
// Under Reduce Motion none of this is recorded: the swap is instant.

/// Remembers each pebble's last status so a change can be drawn as a short transition.
/// A plain class, not observed: diffing it in `body` never invalidates the view by itself.
final class PebbleMotion {
    struct Change {
        enum Kind { case settle, fade, shrink }
        var kind: Kind
        var from: MapStatus
        var start: Date
        var duration: Double { kind == .settle ? 0.32 : kind == .shrink ? 0.24 : 0.18 }
        /// 0…1 through the transition, eased out; nil once it is over.
        func progress(at t: Date) -> Double? {
            let p = t.timeIntervalSince(start) / duration
            guard p < 1 else { return nil }
            let q = max(0, p)
            return 1 - (1 - q) * (1 - q)
        }
    }

    private var last: [String: MapStatus]?
    private(set) var changes: [String: Change] = [:]

    static func isShell(_ s: MapStatus) -> Bool { s.processGone && (s.state == .done || s.state == .exited) }

    /// Diffs `pebbles` against the previous call; returns when the last transition ends, nil for none.
    /// The first call only remembers: opening the map animates nothing.
    @discardableResult
    func update(_ pebbles: [AgentMapScene.Pebble], now: Date, animate: Bool) -> Date? {
        let current = Dictionary(pebbles.map { ($0.session.id, $0.session.status) }, uniquingKeysWith: { a, _ in a })
        defer { last = current }
        changes = changes.filter { current[$0.key] != nil && $0.value.progress(at: now) != nil }
        if !animate { changes = [:] }
        if let last, animate {
            for (id, status) in current {
                guard let old = last[id] else {
                    if status.state == .starting {
                        changes[id] = Change(kind: .settle, from: status, start: now)
                    }
                    continue
                }
                guard old != status else { continue }
                let kind: Change.Kind = !Self.isShell(old) && Self.isShell(status) ? .shrink : .fade
                changes[id] = Change(kind: kind, from: old, start: now)
            }
        }
        return changes.values.map { $0.start.addingTimeInterval($0.duration) }.max()
    }
}

/// A fly-to: a travel to a request, a Find hit, a chain or back with Esc eases the camera
/// over 320 ms instead of jumping. Zoom moves geometrically and the view's centre in a
/// straight line, so the target never swings out of view. None under Reduce Motion.
struct CameraFlight: Equatable {
    static let duration = 0.32
    var from: AgentMapCamera
    var start: Date

    var end: Date { start.addingTimeInterval(Self.duration) }

    /// The camera to draw at `t` on the way to `to`; `to` itself once the flight is over.
    func camera(at t: Date, to: AgentMapCamera, in size: CGSize) -> AgentMapCamera {
        let p = t.timeIntervalSince(start) / Self.duration
        guard p < 1, from != to else { return to }
        let q = max(0, p), k = 1 - (1 - q) * (1 - q) * (1 - q)
        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
        let a = from.toWorld(mid), b = to.toWorld(mid)
        let z = from.zoom * pow(to.zoom / from.zoom, k)
        let w = CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
        return AgentMapCamera(zoom: z, offset: CGPoint(x: mid.x - w.x * z, y: mid.y - w.y * z))
    }
}
