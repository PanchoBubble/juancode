import Foundation

/// Pure grouping for the right panel's Tickets tab (juancode-gxoe.2): one epic's
/// children in four sections, plus done/total for the other epics.
public enum EpicSection: Int, CaseIterable, Sendable {
    case inProgress, ready, blocked, done
}

/// One child of the epic, with its blockers already shortened for display.
public struct EpicTicket: Sendable, Equatable {
    public var issue: BeadsIssue
    /// `blockedBy` with the epic prefix dropped: "juancode-gxoe.4" → ".4".
    public var blockers: [String]
    /// Ids of the epic's other children that wait on this one.
    public var unblocks: [String]
}

public struct EpicProgress: Sendable, Equatable {
    public var epic: BeadsIssue
    public var done: Int
    public var total: Int
}

public enum EpicTickets {
    /// Sections in display order, empty ones omitted; each sorted by priority then id.
    /// `children` must include closed ones (`getEpicTickets`).
    public static func sections(epic: String, children: [BeadsIssue]) -> [(EpicSection, [EpicTicket])] {
        var buckets: [EpicSection: [EpicTicket]] = [:]
        for issue in children {
            let ticket = EpicTicket(
                issue: issue,
                blockers: issue.blockedBy.map { shorten($0, epic: epic) },
                unblocks: children.filter { $0.blockedBy.contains(issue.id) }.map(\.id).sorted())
            buckets[section(of: issue), default: []].append(ticket)
        }
        return EpicSection.allCases.compactMap { s in
            guard let items = buckets[s], !items.isEmpty else { return nil }
            return (s, items.sorted { BeadsGrouping.sort($0.issue, $1.issue) })
        }
    }

    /// done/total of the open epics other than `except`, from every issue (closed
    /// included), most-recently-listed order kept.
    public static func progress(all: [BeadsIssue], except: String?) -> [EpicProgress] {
        let kids = Dictionary(grouping: all.filter { $0.parent != nil }, by: { $0.parent! })
        return all.filter { $0.issueType == "epic" && !$0.isClosed && $0.id != except }.map { epic in
            let c = kids[epic.id] ?? []
            return EpicProgress(epic: epic, done: c.filter(\.isClosed).count, total: c.count)
        }
    }

    /// The open epic to show when neither the scope nor the selected chain names one:
    /// the most recently updated open epic (counting updates to the epic itself or its
    /// children), falling back to `all`'s order when stamps tie or are absent.
    public static func defaultEpic(in all: [BeadsIssue]) -> BeadsIssue? {
        let openEpics = all.filter { $0.issueType == "epic" && !$0.isClosed }
        guard !openEpics.isEmpty else { return nil }
        var latestByEpic: [String: Date] = [:]
        for issue in all {
            guard let date = issue.updatedAt.flatMap(parseIso8601) else { continue }
            let key = issue.issueType == "epic" ? issue.id : issue.parent
            guard let key else { continue }
            if let cur = latestByEpic[key], cur >= date { continue }
            latestByEpic[key] = date
        }
        var best = openEpics[0]
        var bestDate = latestByEpic[best.id]
        for epic in openEpics.dropFirst() {
            guard let date = latestByEpic[epic.id] else { continue }
            if bestDate == nil || date > bestDate! {
                best = epic
                bestDate = date
            }
        }
        return best
    }

    /// The chain associated with `ticket`: the chain holding the latest non-orchestrator
    /// session member tagged with `ticket`, else the chain holding `ticket` as a `.beads`
    /// member.
    public static func chain(for ticket: String, in book: ChainBook) -> Chain? {
        let exact = book.chains
            .flatMap { c in
                c.members
                    .filter { $0.kind == .session && $0.role != "orchestrator" && matches($0.ticket, ticket) }
                    .map { (chain: c, addedAt: $0.addedAt) }
            }
            .max { $0.addedAt < $1.addedAt }
        return exact?.chain ?? book.chain(of: .beads, ref: ticket)
    }

    /// The session working `ticket`: preferring the latest non-orchestrator session
    /// member in `book` whose `ticket` matches `ticket`, falling back to the latest
    /// non-orchestrator, non-planner session without a `ticket` in the chain holding
    /// `ticket` as a `.beads` member. Only sessions passing `exists` are returned.
    public static func workingSession(for ticket: String, in book: ChainBook,
                                      exists: (String) -> Bool) -> String? {
        let exact = book.chains
            .flatMap(\.members)
            .filter { $0.kind == .session && $0.role != "orchestrator" && matches($0.ticket, ticket) && exists($0.ref) }
            .max { $0.addedAt < $1.addedAt }
        if let exact { return exact.ref }
        guard let chain = book.chain(of: .beads, ref: ticket) else { return nil }
        return chain.members
            .filter { $0.kind == .session && $0.role != "orchestrator" && $0.role != "planner" && $0.ticket == nil && exists($0.ref) }
            .max { $0.addedAt < $1.addedAt }?.ref
    }

    private static func matches(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }

    static func section(of issue: BeadsIssue) -> EpicSection {
        if issue.isClosed { return .done }
        if issue.status == "in_progress" { return .inProgress }
        if issue.blocked || !issue.blockedBy.isEmpty || issue.status == "blocked" { return .blocked }
        return .ready
    }

    /// ".N" when the blocker shares the epic's prefix, else the full id.
    static func shorten(_ id: String, epic: String) -> String {
        id.hasPrefix(epic + ".") ? String(id.dropFirst(epic.count)) : id
    }
}
