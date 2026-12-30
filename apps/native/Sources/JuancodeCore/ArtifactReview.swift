import Foundation

/// A snapshot an agent asked the owner to review (juancode-geyo). The daemon owns it and
/// it never changes, so its line anchors hold; names and contents are display data only.
public struct ArtifactReview: Codable, Sendable, Equatable {
    public var id: String
    /// The session that asked, which the feedback goes to.
    public var sessionId: String
    public var title: String
    public var files: [DiffFile]

    public static let targetPrefix = "artifact:"
    /// The review id its comments live under, distinct from every session and PR.
    public var targetId: String { Self.targetPrefix + id }
    /// What the feedback message says it is about.
    public var label: String { "\(title) · review \(id)" }
}
