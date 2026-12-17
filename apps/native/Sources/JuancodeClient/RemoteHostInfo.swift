import Foundation
import JuancodeCore

/// What a paired Mac can launch (juancode-5gf0.6), from its daemon's `hostInfo` answer.
/// Nil on the client when the remote's daemon predates the frame: callers then offer
/// every provider and only the remote's own session folders.
public struct RemoteHostInfo: Sendable, Equatable {
    /// That Mac's home directory.
    public var home: String?
    /// Providers whose CLI resolves on that Mac.
    public var providers: [ProviderId]

    public init(home: String?, providers: [ProviderId]) {
        self.home = home
        self.providers = providers
    }

    init(frame body: [String: Any]) {
        home = (body["home"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        providers = (body["providers"] as? [String] ?? []).compactMap(ProviderId.init(rawValue:))
    }

    /// The providers a launcher offers: the pickable ones the remote has, or every
    /// pickable one when it cannot say (This Mac, an older remote, or none resolved).
    public static func offered(_ info: RemoteHostInfo?) -> [ProviderId] {
        guard let have = info?.providers else { return ProviderId.pickable }
        let offered = ProviderId.pickable.filter(have.contains)
        return offered.isEmpty ? ProviderId.pickable : offered
    }

    /// Why a spawn on a paired Mac must not go out, or nil when it may. A path is the
    /// remote's only when it is that Mac's home or sits in a folder its own sessions
    /// run in (`roots`): anything else came from this Mac's disk, and the daemon there
    /// would start the CLI in whatever happens to live at the same path.
    public static func remoteSpawnRefusal(host: String, cwd: String, checkoutPath: String?,
                                          roots: [String], home: String?) -> String? {
        func isRemote(_ path: String) -> Bool {
            path == home || roots.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }
        for path in [cwd] + (checkoutPath.map { [$0] } ?? []) where !isRemote(path) {
            return "\(path) is not a project on \(host). Start remote sessions from \(host)'s own projects."
        }
        return nil
    }
}

/// A spawn on a paired Mac refused because it named a path from this Mac.
public struct RemoteSpawnRefused: LocalizedError, CustomStringConvertible {
    public let reason: String
    public var errorDescription: String? { reason }
    public var description: String { reason }
}
