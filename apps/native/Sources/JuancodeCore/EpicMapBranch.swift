import Foundation

/// A drilldown path uses stable seat IDs, so context successors and activity updates do not
/// throw the user back to the overview. Only ancestors on the current path are retained.
public struct EpicMapBranch: Equatable, Sendable {
    public private(set) var path: [String] = []
    public init() {}

    public static func roots(_ epics: [EpicMapGeometry.Epic]) -> [EpicMapGeometry.Node] {
        epics.map { .init(id: $0.id, sessionID: $0.lead?.sessionID, children: $0.agents) }
    }

    public func nodes(in roots: [EpicMapGeometry.Node]) -> [EpicMapGeometry.Node] {
        var level = roots
        var result: [EpicMapGeometry.Node] = []
        for id in path {
            guard let node = level.first(where: { $0.id == id }) else { break }
            result.append(node)
            level = node.children
        }
        return result
    }

    public mutating func reconcile(in roots: [EpicMapGeometry.Node]) {
        path = nodes(in: roots).map(\.id)
    }

    public mutating func open(_ id: String, in roots: [EpicMapGeometry.Node]) {
        func find(_ level: [EpicMapGeometry.Node], under prefix: [String]) -> [String]? {
            for node in level {
                let next = prefix + [node.id]
                if node.id == id { return next }
                if let result = find(node.children, under: next) { return result }
            }
            return nil
        }
        if let next = find(roots, under: []) { path = next }
    }

    @discardableResult public mutating func back() -> Bool {
        guard !path.isEmpty else { return false }
        path.removeLast()
        return true
    }

    public mutating func returnTo(_ id: String) {
        guard let index = path.firstIndex(of: id) else { return }
        path = Array(path.prefix(index + 1))
    }
}
