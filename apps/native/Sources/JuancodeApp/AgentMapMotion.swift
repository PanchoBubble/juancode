import Foundation
import JuancodeCore
import SwiftUI

// One-shot pebble motion (juancode-l4im.13), frame 'States and motion' in
// designs/pebbles-v2-fable.fig: a new Starting pebble settles into its seat once (320 ms),
// a state change cross-fades (180 ms), a process end shrinks the pebble to its shell
// (240 ms), a pebble entering Failed shakes once (240 ms). The loops (orbiting arc, ripples,
// creeping dashes, pulsing arcs) live in `PebbleArt.draw`.
// Under Reduce Motion none of this is recorded: the swap is instant.

/// Remembers each pebble's last status so changes draw as short eased transitions instead of
/// popping (seat shifts ease with the layout tween, `AgentMapLayoutCache.frame`). A plain class, not observed: diffing it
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

    /// How long a newly finished pebble sends a return pulse back to its dispatcher.
    static let recentFinishDuration: TimeInterval = 6.0

    private var last: [String: MapStatus]?
    private(set) var changes: [String: Change] = [:]
    private(set) var finishedAt: [String: Date] = [:]
    /// When each pebble entered Failed, while its one-shot entry shake runs.
    private(set) var shakes: [String: Date] = [:]

    static let shakeDuration: TimeInterval = 0.24

    /// A handoff playing as a cell split (juancode-m3mt.26): the successor `id` took `source`'s
    /// seat at `start`; the source buds off the seat into its docked shell.
    struct Split: Equatable {
        var source: String
        /// The source's look when it handed off, dimming to the sleeping shell.
        var from: MapStatus
        var start: Date
        /// The layout tween's length, so a handoff reads like any other seat change.
        static let duration: TimeInterval = 0.36
        /// 0…1 through the split (cubic ease-out); nil once it is over.
        func progress(at t: Date) -> Double? {
            let p = t.timeIntervalSince(start) / Self.duration
            guard p < 1 else { return nil }
            let q = max(0, p)
            return 1 - (1 - q) * (1 - q) * (1 - q)
        }
    }
    /// Running splits by successor session id.
    private(set) var splits: [String: Split] = [:]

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

    func recentlyFinished(at now: Date) -> Set<String> {
        Set(finishedAt.compactMap { now.timeIntervalSince($0.value) < Self.recentFinishDuration ? $0.key : nil })
    }

    /// Earliest upcoming end time across active status changes, and recent-finish pulses,
    /// so each canvas layer can pause as soon as its own animation finishes.
    func nextWake(after now: Date) -> Date? {
        let ends = changes.values.map { $0.start.addingTimeInterval($0.duration) }
            + finishedAt.values.map { $0.addingTimeInterval(Self.recentFinishDuration) }
            + shakes.values.map { $0.addingTimeInterval(Self.shakeDuration) }
            + splits.values.map { $0.start.addingTimeInterval(Split.duration) }
        return ends.filter { $0 > now }.min()
    }

    /// Diffs `pebbles` against the previous call; returns when the last transition ends, nil for none.
    /// The first call only remembers: opening the map animates nothing.
    @discardableResult
    func update(_ pebbles: [AgentMapScene.Pebble], now: Date, animate: Bool) -> Date? {
        let current = Dictionary(pebbles.map { ($0.session.id, $0.session.status) },
                                 uniquingKeysWith: { a, _ in a })
        defer { last = current }
        changes = changes.filter { current[$0.key] != nil && $0.value.progress(at: now) != nil }
        finishedAt = finishedAt.filter { current[$0.key] != nil && now.timeIntervalSince($0.value) < Self.recentFinishDuration }
        shakes = shakes.filter { current[$0.key] != nil && Self.shakeProgress(since: $0.value, at: now) != nil }
        splits = splits.filter { current[$0.key] != nil && $0.value.progress(at: now) != nil }
        if !animate {
            changes = [:]
            finishedAt = [:]
            shakes = [:]
            splits = [:]
        }
        if let last, animate {
            for p in pebbles {
                let id = p.session.id, status = p.session.status
                guard let old = last[id] else {
                    // A successor taking a pebble that was on the map splits off it instead of settling.
                    if let source = p.session.predecessors.last, let from = last[source] {
                        splits[id] = Split(source: source, from: from, start: now)
                    } else if status.state == .starting {
                        changes[id] = Change(kind: .settle, from: status, start: now)
                    }
                    continue
                }
                guard old != status else { continue }
                let kind: Change.Kind = !Self.isShell(old) && Self.isShell(status) ? .shrink : .fade
                changes[id] = Change(kind: kind, from: old, start: now)
                if status.state == .failed, old.state != .failed { shakes[id] = now }
                let justFinished = (old.state != .done && status.state == .done)
                    || ((old.state == .working || old.state == .starting) && status.state == .exited)
                if justFinished {
                    finishedAt[id] = now
                } else if status.state != .done && status.state != .exited {
                    finishedAt[id] = nil
                }
            }
        }
        let ends = changes.values.map { $0.start.addingTimeInterval($0.duration) }
            + finishedAt.values.map { $0.addingTimeInterval(Self.recentFinishDuration) }
            + shakes.values.map { $0.addingTimeInterval(Self.shakeDuration) }
            + splits.values.map { $0.start.addingTimeInterval(Split.duration) }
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
    var curve: Curve = .cubicOut

    enum Curve: Equatable {
        case cubicOut
        /// SwiftUI's `.easeOut`, the cubic Bézier (0, 0, 0.58, 1), so a flight that rides a panel
        /// slide moves with the panel edge (juancode-m3mt.14).
        case panelEaseOut

        func ease(_ q: Double) -> Double {
            switch self {
            case .cubicOut: return 1 - (1 - q) * (1 - q) * (1 - q)
            case .panelEaseOut:
                guard q > 0, q < 1 else { return min(max(q, 0), 1) }
                // Solve x(t) = q by bisection (x is monotonic), then read y(t).
                var lo = 0.0, hi = 1.0
                for _ in 0..<24 {
                    let t = (lo + hi) / 2
                    let x = 3 * (1 - t) * t * t * 0.58 + t * t * t
                    if x < q { lo = t } else { hi = t }
                }
                let t = (lo + hi) / 2
                return 3 * (1 - t) * t * t + t * t * t
            }
        }
    }

    var end: Date { start.addingTimeInterval(duration) }

    /// The camera to draw at `t` on the way to `to`; `to` itself once the flight is over.
    func camera(at t: Date, to: AgentMapCamera, in size: CGSize) -> AgentMapCamera {
        let p = t.timeIntervalSince(start) / duration
        guard p < 1, from != to else { return to }
        let k = curve.ease(max(0, p))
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
                      duration: TimeInterval = Self.duration, curve: Curve = .cubicOut) -> CameraFlight? {
        guard animate else { return nil }
        let startCam = active?.camera(at: now, to: currentTarget, in: size) ?? currentTarget
        guard startCam != next else { return nil }
        return CameraFlight(from: startCam, start: now, duration: duration, curve: curve)
    }

    /// What the map drew while auto-fitting (`camera == nil`): the fit and the map size it was fitted to.
    struct AutoFit: Equatable {
        var camera: AgentMapCamera
        var size: CGSize
    }

    /// The flight that eases an auto-fitted camera from its last fit to a new one when the layout
    /// changes (juancode-m3mt.9). Nil, so the camera follows at once, when either end is a manual
    /// camera, the fit is unchanged, or the map was resized (window or panel drags stay 1:1).
    /// While a layout tween runs the flight lands with it (`landing`), else it takes `duration`.
    static func fitFlight(from old: AutoFit?, to new: AutoFit?, active: CameraFlight?, at now: Date,
                          animate: Bool, landing: Date? = nil) -> CameraFlight? {
        guard let old, let new, old.size == new.size, old.camera != new.camera else { return nil }
        let length = landing.map { max(0.05, $0.timeIntervalSince(now)) } ?? Self.duration
        return chain(from: active, currentTarget: old.camera, to: new.camera, in: new.size, at: now,
                     animate: animate, duration: length)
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
    /// LayoutTransitionGate window spanning the slide and expiring before `settleDelayMs`,
    /// so releasing `deferResize` applies one immediate fit + resize without a second gate delay.
    static let gateDurationMs = 230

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
