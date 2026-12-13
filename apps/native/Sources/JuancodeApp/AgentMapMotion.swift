import Foundation
import JuancodeCore
import SwiftUI

// One-shot pebble motion (juancode-l4im.13), frame 'States and motion' in
// designs/pebbles-v2-fable.fig: a new Starting pebble settles into its seat once (320 ms),
// a state change cross-fades (180 ms), a process end shrinks the pebble to its shell
// (240 ms), a pebble entering Failed shakes once (240 ms). The loops (orbiting arc, ripples,
// creeping dashes, pulsing arcs) live in `PebbleArt.draw`.
// Under Reduce Motion none of this is recorded: the swap is instant.

/// Remembers each pebble's last status and world position so changes and seat shifts draw
/// as short eased transitions instead of popping. A plain class, not observed: diffing it
/// in `body` never invalidates the view by itself.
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

    /// A world-coordinate position ease when a seat shifts or a newly dispatched pebble
    /// emerges from its dispatcher's centre.
    struct Move: Equatable {
        static let duration: TimeInterval = 0.36
        var from: CGPoint
        var start: Date
        var duration: TimeInterval = Self.duration

        /// 0…1 through the move (cubic ease-out); nil once it has landed.
        func progress(at t: Date) -> Double? {
            let p = t.timeIntervalSince(start) / duration
            guard p < 1 else { return nil }
            let q = max(0, p)
            return 1 - (1 - q) * (1 - q) * (1 - q)
        }

        func position(at t: Date, to target: CGPoint) -> CGPoint {
            guard let k = progress(at: t) else { return target }
            return CGPoint(x: from.x + (target.x - from.x) * k,
                           y: from.y + (target.y - from.y) * k)
        }
    }

    /// How long a newly finished pebble sends a return pulse back to its dispatcher.
    static let recentFinishDuration: TimeInterval = 6.0

    private var last: [String: (status: MapStatus, center: CGPoint)]?
    private(set) var changes: [String: Change] = [:]
    private(set) var moves: [String: Move] = [:]
    private(set) var finishedAt: [String: Date] = [:]
    /// When each pebble entered Failed, while its one-shot entry shake runs.
    private(set) var shakes: [String: Date] = [:]

    static let shakeDuration: TimeInterval = 0.24

    /// 0…1 through a shake that started at `start`; nil before it or once it is over.
    static func shakeProgress(since start: Date, at t: Date) -> Double? {
        let p = t.timeIntervalSince(start) / shakeDuration
        return p >= 0 && p < 1 ? p : nil
    }

    /// States whose pebble loops while visible, with no hover or selection needed.
    static func loops(_ s: MapState) -> Bool {
        s == .working || s == .needsYou || s == .starting || s == .stalled
    }

    /// Pebbles the ticking layer redraws for their loops: looping states that `isVisible`,
    /// none under Reduce Motion, so an idle or still map keeps its timeline paused.
    static func movingLayer(_ pebbles: [AgentMapScene.Pebble], reduceMotion: Bool,
                            isVisible: (AgentMapScene.Pebble) -> Bool) -> Set<String> {
        guard !reduceMotion else { return [] }
        return Set(pebbles.filter { loops($0.session.status.state) && isVisible($0) }.map(\.session.id))
    }

    static func isShell(_ s: MapStatus) -> Bool { s.processGone && (s.state == .done || s.state == .exited) }

    /// `moves` re-based onto the compacted scene's centres: each keeps its world offset from the
    /// world seat, so a seat shift or a new dispatch below the identity zoom eases instead of snapping.
    func moves(carriedOnto compacted: [AgentMapScene.Pebble], from world: [AgentMapScene.Pebble]) -> [String: Move] {
        let seat = Dictionary(world.map { ($0.session.id, $0.center) }, uniquingKeysWith: { a, _ in a })
        return Dictionary(compacted.compactMap { p -> (String, Move)? in
            guard var m = moves[p.session.id], let at = seat[p.session.id] else { return nil }
            m.from = CGPoint(x: p.center.x + m.from.x - at.x, y: p.center.y + m.from.y - at.y)
            return (p.session.id, m)
        }, uniquingKeysWith: { a, _ in a })
    }

    func recentlyFinished(at now: Date) -> Set<String> {
        Set(finishedAt.compactMap { now.timeIntervalSince($0.value) < Self.recentFinishDuration ? $0.key : nil })
    }

    /// Earliest upcoming end time across active status changes, position moves, and recent-finish pulses,
    /// so each canvas layer can pause as soon as its own animation finishes.
    func nextWake(after now: Date) -> Date? {
        let ends = changes.values.map { $0.start.addingTimeInterval($0.duration) }
            + moves.values.map { $0.start.addingTimeInterval($0.duration) }
            + finishedAt.values.map { $0.addingTimeInterval(Self.recentFinishDuration) }
            + shakes.values.map { $0.addingTimeInterval(Self.shakeDuration) }
        return ends.filter { $0 > now }.min()
    }

    /// Diffs `pebbles` against the previous call; returns when the last transition ends, nil for none.
    /// The first call only remembers: opening the map animates nothing.
    @discardableResult
    func update(_ pebbles: [AgentMapScene.Pebble], now: Date, animate: Bool) -> Date? {
        let current = Dictionary(pebbles.map { ($0.session.id, (status: $0.session.status, center: $0.center)) },
                                 uniquingKeysWith: { a, _ in a })
        defer { last = current }
        changes = changes.filter { current[$0.key] != nil && $0.value.progress(at: now) != nil }
        moves = moves.filter { current[$0.key] != nil && $0.value.progress(at: now) != nil }
        finishedAt = finishedAt.filter { current[$0.key] != nil && now.timeIntervalSince($0.value) < Self.recentFinishDuration }
        shakes = shakes.filter { current[$0.key] != nil && Self.shakeProgress(since: $0.value, at: now) != nil }
        if !animate {
            changes = [:]
            moves = [:]
            finishedAt = [:]
            shakes = [:]
        }
        if let last, animate {
            for p in pebbles {
                let id = p.session.id, status = p.session.status
                guard let old = last[id] else {
                    if status.state == .starting {
                        changes[id] = Change(kind: .settle, from: status, start: now)
                    }
                    if let parentId = p.parentId,
                       let origin = current[parentId]?.center ?? last[parentId]?.center,
                       hypot(p.center.x - origin.x, p.center.y - origin.y) > 0.5 {
                        moves[id] = Move(from: origin, start: now)
                    }
                    continue
                }
                if hypot(p.center.x - old.center.x, p.center.y - old.center.y) > 0.5 {
                    let from = moves[id]?.position(at: now, to: old.center) ?? old.center
                    moves[id] = Move(from: from, start: now)
                }
                guard old.status != status else { continue }
                let kind: Change.Kind = !Self.isShell(old.status) && Self.isShell(status) ? .shrink : .fade
                changes[id] = Change(kind: kind, from: old.status, start: now)
                if status.state == .failed, old.status.state != .failed { shakes[id] = now }
                let justFinished = (old.status.state != .done && status.state == .done)
                    || ((old.status.state == .working || old.status.state == .starting) && status.state == .exited)
                if justFinished {
                    finishedAt[id] = now
                } else if status.state != .done && status.state != .exited {
                    finishedAt[id] = nil
                }
            }
        }
        let ends = changes.values.map { $0.start.addingTimeInterval($0.duration) }
            + moves.values.map { $0.start.addingTimeInterval($0.duration) }
            + finishedAt.values.map { $0.addingTimeInterval(Self.recentFinishDuration) }
            + shakes.values.map { $0.addingTimeInterval(Self.shakeDuration) }
        return ends.max()
    }
}

/// A fly-to: camera transitions (travel, Fit, +/- zoom steps, minimap clicks, focus recentering)
/// ease smoothly instead of jumping. Zoom moves geometrically and the view's centre in a
/// straight line, so the target never swings out of view. None under Reduce Motion.
struct CameraFlight: Equatable {
    static let duration: TimeInterval = 0.32
    static let stepDuration: TimeInterval = 0.22
    var from: AgentMapCamera
    var start: Date
    var duration: TimeInterval = Self.duration

    var end: Date { start.addingTimeInterval(duration) }

    /// The camera to draw at `t` on the way to `to`; `to` itself once the flight is over.
    func camera(at t: Date, to: AgentMapCamera, in size: CGSize) -> AgentMapCamera {
        let p = t.timeIntervalSince(start) / duration
        guard p < 1, from != to else { return to }
        let q = max(0, p), k = 1 - (1 - q) * (1 - q) * (1 - q)
        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
        let a = from.toWorld(mid), b = to.toWorld(mid)
        let z = from.zoom * pow(to.zoom / from.zoom, k)
        let w = CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
        return AgentMapCamera(zoom: z, offset: CGPoint(x: mid.x - w.x * z, y: mid.y - w.y * z))
    }

    /// Chains a new flight cleanly from the current on-screen camera (including any active
    /// in-flight interpolation), so rapid clicks never snap back. Nil when idle or Reduce Motion.
    static func chain(from active: CameraFlight?, currentTarget: AgentMapCamera, to next: AgentMapCamera,
                      in size: CGSize, at now: Date, animate: Bool,
                      duration: TimeInterval = Self.duration) -> CameraFlight? {
        guard animate else { return nil }
        let startCam = active?.camera(at: now, to: currentTarget, in: size) ?? currentTarget
        guard startCam != next else { return nil }
        return CameraFlight(from: startCam, start: now, duration: duration)
    }
}

/// Discrete panel state driving animated transitions on the Agents at work map
/// (open/close session or right panel, beside push, Work/Focus toggle). Dragged widths
/// and window resizes are excluded so active drags and window resizes stay 1:1 immediate.
struct AgentMapPanelMotion: Equatable {
    static let duration: TimeInterval = 0.22
    /// Wait just past `duration` before releasing `deferResize` so the terminal applies
    /// its final bounds once at rest rather than per animation frame.
    static let settleDelayMs = 250
    /// LayoutTransitionGate window covering the slide plus the settled resize pass.
    static let gateDurationMs = 450

    var sessionOpen: Bool
    var tab: MapPanelTab?
    var panelWidth: AgentMapPanelWidth
    /// The tucked edge tabs, so a tuck, resume or dismiss slides them in and out.
    var tucked: [String] = []

    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: duration)
    }

    /// True when changing from `previous` to `self` resizes an already-mounted session panel
    /// (opening/closing a beside panel or toggling Work/Focus), so the embedded terminal
    /// defers PTY resize until the animation settles instead of spamming SIGWINCH.
    func defersTerminalResize(from previous: AgentMapPanelMotion?, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, sessionOpen, let previous, previous.sessionOpen else { return false }
        var settled = previous
        settled.tucked = tucked
        return settled != self
    }
}
