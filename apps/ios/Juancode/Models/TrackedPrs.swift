import Foundation

/// Wire shape of a tracked PR on `trackedPrs` frames (`TrackedPrWire` in juancoded's wire.rs).
struct TrackedPrInfo: Decodable, Identifiable, Equatable {
    struct Decision: Decodable, Equatable, Identifiable {
        var id: String
        var message: String
    }

    var id: String
    var number: Int
    var title: String
    var url: String
    var branch: String?
    /// The shepherd session; null until the daemon has seeded one.
    var sessionId: String?
    var state: String   // watching | fixing | needs_decision
    var checks: String  // passing | failing | pending | none
    /// Open decisions the shepherd will not make on its own (e.g. a changes-requested review).
    var notifications: [Decision]?
    var lastPolledAt: Int?

    /// `owner/name` from the PR url, the same identity the daemon falls back to.
    var repo: String? {
        guard let rest = url.components(separatedBy: "github.com/").dropFirst().first else { return nil }
        let parts = rest.split(separator: "/")
        return parts.count >= 3 && parts[2] == "pull" ? "\(parts[0])/\(parts[1])" : nil
    }

    var decisions: [Decision] { notifications ?? [] }

    /// What the desktop badges orange or red: a decision is waiting, or CI is red.
    var needsAttention: Bool { state == "needs_decision" || !decisions.isEmpty || checks == "failing" }
}
