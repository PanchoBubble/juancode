import Foundation

/// Sessions tucked to the Agents at work map's trailing edge (designs/agents-at-work-v3-fable.fig,
/// 'Tucked Session & Panel Motion'): clicking the canvas slides the session panel away and
/// leaves a notch that resumes it. Tucking only hides the panel; the session keeps running.
/// `Panel` is what the panel remembers (its tab and width), restored on resume.
public struct AgentMapTuckState<Panel: Equatable & Sendable>: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var panel: Panel
    }

    /// One primary notch and two slim tabs; a fourth tuck sends the oldest back to its pebble.
    public static var capacity: Int { 3 }
    /// How far the notch must be pulled, as a share of the panel's width, to open it.
    public static var pullThreshold: Double { 0.4 }

    /// Newest first: the first is the primary notch.
    public private(set) var entries: [Entry] = []

    public init() {}

    public var ids: [String] { entries.map(\.id) }

    /// Tucks `id` on top, remembering `panel`; tucking it again moves it to the top.
    public mutating func tuck(_ id: String, panel: Panel) {
        entries.removeAll { $0.id == id }
        entries.insert(Entry(id: id, panel: panel), at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }

    /// Takes `id` off the edge and returns what its panel remembered; nil when it is not tucked.
    @discardableResult
    public mutating func resume(_ id: String) -> Panel? {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: i).panel
    }

    /// The explicit dismiss ('x', Close): the session leaves the edge without opening.
    public mutating func close(_ id: String) {
        entries.removeAll { $0.id == id }
    }

    /// Drops sessions no longer on the map (archived or removed).
    public mutating func reconcile(liveIds: Set<String>) {
        entries.removeAll { !liveIds.contains($0.id) }
    }

    /// A pull released `dragDistance` points left of the edge opens a panel `panelWidth` wide
    /// once it has come at least 40% of the way.
    public static func dragShouldOpen(dragDistance: Double, panelWidth: Double) -> Bool {
        guard panelWidth > 0, dragDistance.isFinite else { return false }
        return dragDistance >= panelWidth * pullThreshold
    }
}
