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
