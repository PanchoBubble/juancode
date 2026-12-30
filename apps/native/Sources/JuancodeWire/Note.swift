import Foundation

public enum NoteState: String, Codable, Sendable, CaseIterable {
    case active
    case archived
    case trashed
}

/// A standalone note, whole, as the daemon keeps it. Not an entry in a chain's notes log
/// (`ChainNote`). `chainId` is derived from the chain it is a member of.
public struct Note: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var body: String
    public var targetDate: String?
    public var projectCwd: String?
    public var beadsIssueId: String?
    public var chainId: String?
    public var state: NoteState
    public var createdAt: Int
    public var updatedAt: Int
    public var revision: Int

    public init(id: String, title: String, body: String, targetDate: String? = nil,
                projectCwd: String? = nil, beadsIssueId: String? = nil, chainId: String? = nil,
                state: NoteState = .active, createdAt: Int = 0, updatedAt: Int = 0, revision: Int = 1) {
        self.id = id
        self.title = title
        self.body = body
        self.targetDate = targetDate
        self.projectCwd = projectCwd
        self.beadsIssueId = beadsIssueId
        self.chainId = chainId
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.revision = revision
    }

    /// The nullable fields are written as null rather than omitted, as the daemon does.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(body, forKey: .body)
        try c.encode(targetDate, forKey: .targetDate)
        try c.encode(projectCwd, forKey: .projectCwd)
        try c.encode(beadsIssueId, forKey: .beadsIssueId)
        try c.encode(chainId, forKey: .chainId)
        try c.encode(state, forKey: .state)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(revision, forKey: .revision)
    }
}

/// What a create or a full-replacement update carries.
public struct NoteFields: Codable, Sendable, Equatable {
    public var title: String
    public var body: String
    public var targetDate: String?
    public var projectCwd: String?
    public var beadsIssueId: String?
    public var chainId: String?
    public var state: NoteState

    public init(title: String, body: String, targetDate: String? = nil, projectCwd: String? = nil,
                beadsIssueId: String? = nil, chainId: String? = nil, state: NoteState = .active) {
        self.title = title
        self.body = body
        self.targetDate = targetDate
        self.projectCwd = projectCwd
        self.beadsIssueId = beadsIssueId
        self.chainId = chainId
        self.state = state
    }

    /// `state` defaults to active, as an omitted one does on the wire.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(title: try c.decode(String.self, forKey: .title),
                  body: try c.decode(String.self, forKey: .body),
                  targetDate: try c.decodeIfPresent(String.self, forKey: .targetDate),
                  projectCwd: try c.decodeIfPresent(String.self, forKey: .projectCwd),
                  beadsIssueId: try c.decodeIfPresent(String.self, forKey: .beadsIssueId),
                  chainId: try c.decodeIfPresent(String.self, forKey: .chainId),
                  state: try c.decodeIfPresent(NoteState.self, forKey: .state) ?? .active)
    }

    public init(_ note: Note) {
        self.init(title: note.title, body: note.body, targetDate: note.targetDate,
                  projectCwd: note.projectCwd, beadsIssueId: note.beadsIssueId,
                  chainId: note.chainId, state: note.state)
    }
}

public struct NoteSearch: Sendable, Equatable {
    public var query: String?
    /// Nil searches every state; the default is active.
    public var state: NoteState?
    public var chainId: String?
    public var targetDateFrom: String?
    public var targetDateTo: String?
    public var limit: Int
    public var offset: Int

    public init(query: String? = nil, state: NoteState? = .active, chainId: String? = nil,
                targetDateFrom: String? = nil, targetDateTo: String? = nil,
                limit: Int = 50, offset: Int = 0) {
        self.query = query
        self.state = state
        self.chainId = chainId
        self.targetDateFrom = targetDateFrom
        self.targetDateTo = targetDateTo
        self.limit = limit
        self.offset = offset
    }
}

public struct NoteSearchResult: Sendable, Equatable {
    public var notes: [Note]
    public var total: Int

    public init(notes: [Note], total: Int) {
        self.notes = notes
        self.total = total
    }
}

/// A client's copy of the notes, kept by applying whole frames. Newest change first.
public struct NoteBook: Sendable, Equatable {
    public private(set) var notes: [Note]

    public init(_ notes: [Note] = []) {
        self.notes = Self.sorted(notes)
    }

    public subscript(id: String) -> Note? {
        notes.first { $0.id == id }
    }

    public mutating func replace(with notes: [Note]) {
        self.notes = Self.sorted(notes)
    }

    /// An older revision is ignored: one in flight when the snapshot was taken can land after it.
    public mutating func upsert(_ note: Note) {
        if let held = self[note.id], held.revision > note.revision { return }
        notes.removeAll { $0.id == note.id }
        notes.append(note)
        notes = Self.sorted(notes)
    }

    private static func sorted(_ notes: [Note]) -> [Note] {
        notes.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
    }
}
