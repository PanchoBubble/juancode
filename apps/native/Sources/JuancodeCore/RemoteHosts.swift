import Foundation

/// The other Macs this app can drive over Tailscale, and which one it drives now
/// (juancode-5gf0). Nil `selected` is "This Mac": the local daemon, the default.
///
/// Kept in `~/.juancode/remote-hosts.json`, 0600, beside `remote-token`: each entry
/// holds that Mac's pairing token, so the file is a credential. Never log its contents.
public struct RemoteHosts: Codable, Equatable, Sendable {
    public var hosts: [Pairing] = []
    /// The `server` of the host the app drives, or nil for This Mac.
    public var selected: URL?

    public init(hosts: [Pairing] = [], selected: URL? = nil) {
        self.hosts = hosts
        self.selected = selected
    }

    /// The host the app drives, or nil for This Mac (also when `selected` names a
    /// host that was removed).
    public var selectedHost: Pairing? { hosts.first { $0.server == selected } }

    /// Add a host, or replace the one with the same relay (a rotated token).
    public func adding(_ host: Pairing) -> RemoteHosts {
        var next = self
        if let i = next.hosts.firstIndex(where: { $0.server == host.server }) { next.hosts[i] = host }
        else { next.hosts.append(host) }
        return next
    }

    /// Forget a host; the app falls back to This Mac if it was the selected one.
    public func removing(_ server: URL) -> RemoteHosts {
        var next = self
        next.hosts.removeAll { $0.server == server }
        if next.selected == server { next.selected = nil }
        return next
    }

    public static var path: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".juancode/remote-hosts.json")
    }

    /// The saved hosts. A missing or unreadable file is This Mac with no hosts: a
    /// broken credentials file must never stop the local app from starting.
    public static func load(at path: String = path) -> RemoteHosts {
        guard let data = FileManager.default.contents(atPath: path) else { return RemoteHosts() }
        do { return try JSONDecoder().decode(RemoteHosts.self, from: data) } catch {
            NSLog("juancode: ignoring unreadable \(path) (\(error.localizedDescription))")
            return RemoteHosts()
        }
    }

    /// Write atomically, created 0600 so the tokens are never world-readable even briefly.
    public func save(at path: String = path) throws {
        let data = try JSONEncoder().encode(self)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tmp = path + ".tmp"
        try? FileManager.default.removeItem(atPath: tmp)
        guard FileManager.default.createFile(atPath: tmp, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp])
        }
        guard rename(tmp, path) == 0 else {
            try? FileManager.default.removeItem(atPath: tmp)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
    }

    /// The desktop mirror for a remote host's session rows: its own file, so driving a
    /// host never reconciles (and deletes) This Mac's rows in `mirrorDatabasePath`.
    public static func mirrorPath(for host: Pairing) -> String {
        let safe = host.name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        return (Config.dataDir as NSString).appendingPathComponent("remote-\(String(safe)).db")
    }
}
