import CoreGraphics
import Foundation

/// Limits on how two panes share their area.
public enum SessionPaneLayout {
    /// Neither pane may be dragged narrower than this share: a few-column TUI is
    /// unreadable and its reflow garbles it.
    public static let fractionRange: ClosedRange<Double> = 0.2...0.8
    /// Width of the gap the divider sits in.
    public static let gap: CGFloat = 8

    public static func clamp(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return 0.5 }
        return min(fractionRange.upperBound, max(fractionRange.lowerBound, fraction))
    }
}

/// Two agent sessions shown side by side in one pane, made by dragging a
/// sidebar session onto the open one (juancode-8rk). Symmetric: selecting either
/// member shows both, in the same places, with the selected one holding the keyboard.
public struct SessionPair: Equatable, Sendable {
    public var first: String
    public var second: String
    /// `first`'s share of the pane, kept inside `SessionPaneLayout.fractionRange`.
    public var fraction: Double

    public init(first: String, second: String, fraction: Double = 0.5) {
        self.first = first
        self.second = second
        self.fraction = SessionPaneLayout.clamp(fraction)
    }

    public func contains(_ id: String) -> Bool { id == first || id == second }

    /// The other member, or nil when `id` is not in this pair.
    public func partner(of id: String) -> String? {
        id == first ? second : id == second ? first : nil
    }
}

/// Where a session dragged over the pane would land: the half nearest the pointer.
public enum SessionDropZone: Equatable, Sendable {
    case leading, trailing

    public static func at(_ point: CGPoint, in size: CGSize) -> SessionDropZone {
        point.x < size.width / 2 ? .leading : .trailing
    }

    public var dropsFirst: Bool { self == .leading }

    /// The half of a pane of `size` this zone highlights.
    public func rect(in size: CGSize) -> CGRect {
        let w = max(0, size.width), h = max(0, size.height)
        switch self {
        case .leading: return CGRect(x: 0, y: 0, width: w / 2, height: h)
        case .trailing: return CGRect(x: w / 2, y: 0, width: w / 2, height: h)
        }
    }
}

/// Every session pair, a session in at most one. Pure bookkeeping: the panes live
/// in the view, this only records who is beside whom.
public struct SessionPairs: Equatable, Sendable {
    public private(set) var pairs: [SessionPair] = []

    public init() {}

    public func pair(for id: String) -> SessionPair? {
        pairs.first { $0.contains(id) }
    }

    /// Show `dropped` beside `target` in `zone`. Either session leaves any pair it
    /// was in first. Refused (false) for a session dropped on itself.
    @discardableResult
    public mutating func split(_ target: String, with dropped: String, zone: SessionDropZone) -> Bool {
        guard target != dropped else { return false }
        pairs.removeAll { $0.contains(target) || $0.contains(dropped) }
        pairs.append(zone.dropsFirst
                     ? SessionPair(first: dropped, second: target)
                     : SessionPair(first: target, second: dropped))
        return true
    }

    /// Keep visible partners adjacent without reintroducing filtered-out sessions.
    public func sidebarOrder(_ ids: [String]) -> [String] {
        let visible = Set(ids)
        var emitted = Set<String>()
        var result: [String] = []
        for id in ids where !emitted.contains(id) {
            let members = pair(for: id).map { [$0.first, $0.second] } ?? [id]
            for member in members where visible.contains(member) && emitted.insert(member).inserted {
                result.append(member)
            }
        }
        return result
    }

    /// End the pair `id` is in (it closed, or went back to one pane). Returns the
    /// pair that ended.
    @discardableResult
    public mutating func remove(session id: String) -> SessionPair? {
        guard let idx = pairs.firstIndex(where: { $0.contains(id) }) else { return nil }
        return pairs.remove(at: idx)
    }

    /// A divider drag settled on `fraction` for the pair `id` is in.
    public mutating func setFraction(_ fraction: Double, for id: String) {
        guard let idx = pairs.firstIndex(where: { $0.contains(id) }) else { return }
        pairs[idx].fraction = SessionPaneLayout.clamp(fraction)
    }

    /// Swap which member is first.
    public mutating func swap(for id: String) {
        guard let idx = pairs.firstIndex(where: { $0.contains(id) }) else { return }
        let p = pairs[idx]
        pairs[idx] = SessionPair(first: p.second, second: p.first, fraction: 1 - p.fraction)
    }
}

/// Where a pair's two panes and the divider between them sit in the pane area.
/// Agents translate above the bottom panel. Shell tabs resize to the divider height.
public struct SessionPairFrames: Equatable, Sendable {
    public var first: CGRect
    public var second: CGRect
    public var divider: CGRect

    public static func layout(size: CGSize, fraction: Double,
                              bottomInset: CGFloat) -> SessionPairFrames {
        let w = max(0, size.width), h = max(0, size.height)
        let inset = min(max(0, bottomInset), h)
        let f = CGFloat(SessionPaneLayout.clamp(fraction))
        let gap = SessionPaneLayout.gap
        let usable = max(0, w - gap)
        let firstW = (usable * f).rounded()
        return SessionPairFrames(
            first: CGRect(x: 0, y: 0, width: firstW, height: h),
            second: CGRect(x: firstW + gap, y: 0, width: usable - firstW, height: h),
            divider: CGRect(x: firstW, y: 0, width: gap, height: h - inset))
    }
}
