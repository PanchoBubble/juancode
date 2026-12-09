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

    /// A frame's comment threads; POST to it creates one (juancode-st5u.4).
    public static func comments(_ base: URL, path: String, frame: String) -> URL {
        url(base, "api/designs/comments", ["path": path, "frame": frame])
    }

    public static func newComment(_ base: URL) -> URL { base.appendingPathComponent("api/designs/comments") }
    public static func updateComment(_ base: URL) -> URL { base.appendingPathComponent("api/designs/comments/update") }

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

/// A rectangle in frame-local design points; 0 × 0 for a pin.
public struct DesignRegion: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var isPin: Bool { width == 0 && height == 0 }
}

/// A comment thread on a frame (juancode-st5u.4). The text lives in the .fig as a core
/// comment; the region and the layers inside it in the sidecar's side store.
public struct DesignComment: Decodable, Sendable, Equatable, Identifiable {
    public struct Reply: Decodable, Sendable, Equatable, Identifiable {
        public var id: String
        public var author: String
        public var text: String
    }
    public var id: String
    public var text: String
    public var author: String
    public var resolved: Bool
    public var region: DesignRegion
    public var nodeIds: [String]
    public var replies: [Reply]
}

/// What a session gets when comments are sent to it: where each one is and what it says,
/// and how to answer it, so the agent edits, replies and resolves with the design tools.
public enum DesignCommentPrompt {
    public static func text(path: String, frame: DesignFrame, comments: [DesignComment]) -> String {
        let n = comments.count
        var out = "Design feedback on frame \"\(frame.name)\" (id \(frame.id), \(Int(frame.width)) × \(Int(frame.height))) "
            + "in \(path): \(n) comment\(n == 1 ? "" : "s").\n"
        for c in comments {
            let r = c.region
            let place = r.isPin
                ? "pin at \(fmt(r.x)), \(fmt(r.y))"
                : "region \(fmt(r.x)), \(fmt(r.y)) \(fmt(r.width)) × \(fmt(r.height))"
            out += "\n- Comment \(c.id), \(place) in frame points"
            if !c.nodeIds.isEmpty { out += "; layers: \(c.nodeIds.joined(separator: ", "))" }
            out += "\n  \(c.author): \(c.text)"
            for reply in c.replies { out += "\n  \(reply.author): \(reply.text)" }
        }
        out += "\n\nMake each change with the juancode design tools (design_call with path \(path)), "
            + "then reply with what you changed (design_call reply_to_comment {id, text}) "
            + "and resolve it (design_call resolve_comment {id})."
        return out
    }

    private static func fmt(_ v: Double) -> String { String(Int(v.rounded())) }
}
