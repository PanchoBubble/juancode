import Foundation

/// What a Mac's Settings → Phone pairing link carries:
/// `juancode://pair?server=…&oracle=…&token=…` (juancode-3aq8.3). The iOS app scans it
/// as a QR; another Mac pastes it into Settings → Hosts (juancode-5gf0).
public struct Pairing: Codable, Equatable, Sendable {
    /// The relay (`tailscale serve` on 443 → that Mac's :4280).
    public var server: URL
    /// That Mac's oracle sidecar (8443), when the link names one.
    public var oracle: URL?
    /// The relay's pairing token (`~/.juancode/remote-token` on that Mac).
    public var token: String

    public init?(url: URL) {
        guard url.scheme == "juancode", url.host() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let server = items.first(where: { $0.name == "server" })?.value.flatMap(URL.init(string:)),
              server.scheme == "https" || server.scheme == "http", server.host() != nil,
              let token = items.first(where: { $0.name == "token" })?.value, !token.isEmpty
        else { return nil }
        self.server = server
        self.oracle = items.first(where: { $0.name == "oracle" })?.value.flatMap(URL.init(string:))
        self.token = token
    }

    /// A pasted link: surrounding whitespace (a copied line) is ignored.
    public init?(link: String) {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(url: url)
    }

    /// What the UI calls this host: the relay's hostname, never the token.
    public var name: String { server.host() ?? server.absoluteString }
}
