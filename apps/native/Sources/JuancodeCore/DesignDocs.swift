import Foundation

/// The sidecar's design-doc routes (juancode-st5u.2, `apps/oracle-mcp/src/design-tools.ts`)
/// as the Designs panel reads them (juancode-st5u.3).

/// One `.fig` under `<project>/designs/`. `mtimeMs` moves on every save, ours or another
/// editor's: it is the panel's change signal (juancode-g6gr).
public struct DesignDoc: Decodable, Sendable, Equatable, Identifiable {
    public var path: String
    public var name: String
    public var mtimeMs: Double
    public var id: String { path }
}

/// A top-level layer of a page, in design points.
public struct DesignFrame: Decodable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var width: Double
    public var height: Double
}

public struct DesignPage: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var frames: [DesignFrame]
}

public enum DesignRoutes {
    public static func docs(_ base: URL, project: String) -> URL {
        url(base, "api/designs", ["project": project])
    }

    public static func frames(_ base: URL, path: String) -> URL {
        url(base, "api/designs/frames", ["path": path])
    }

    /// `version` (the doc's `mtimeMs`) only busts caches; the sidecar ignores it.
    public static func png(_ base: URL, path: String, frame: String, scale: Double, version: Double) -> URL {
        url(base, "api/designs/frame.png",
            ["path": path, "id": frame, "scale": String(format: "%.2f", scale),
             "v": String(format: "%.0f", version)])
    }

    /// A render scale that gives about `pixels` across, within the sidecar's (0, 4].
    public static func scale(fitting pixels: Double, width: Double) -> Double {
        guard width > 0 else { return 1 }
        return min(4, max(0.05, pixels / width))
    }

    private static func url(_ base: URL, _ path: String, _ query: [String: String]) -> URL {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // `+` in a path would read back as a space on the server.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}
