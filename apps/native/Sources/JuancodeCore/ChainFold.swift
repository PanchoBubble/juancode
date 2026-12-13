import Foundation

/// A chain's rows in the sidebar, option 3 + 3c (juancode-cd1v.3): every row with
/// rows below it folds, at any depth, with a glyph strip of its running descendants,
/// a bold title over a hidden waiting one, and indentation capped at three levels.
/// Pure decisions; the sidebar draws them.
public enum ChainFold {
    /// What the user last chose for one fold key. No entry: the default decides.
    public enum Choice: Equatable, Sendable { case opened, folded }

    /// A folded row's glyphs: one per running descendant in tree order, the first 3
    /// and "+`overflow`" once there are more than 4.
    public struct Strip<T> {
        public var items: [T] = []
        public var overflow = 0
        public init(items: [T] = [], overflow: Int = 0) { self.items = items; self.overflow = overflow }
    }

    /// How one row (the chain row or a member) shows.
    public struct Node<T> {
        /// nil: nothing below it to fold.
        public var fold: DispatchTree.Fold?
        /// Folded over a waiting descendant: bold like a waiting session row.
        public var bold = false
        /// Empty unless folded.
        public var strip = Strip<T>()
    }

    public struct Row<T> {
        public var item: T
        /// Nesting depth in the chain: 0 for a top-level member.
        public var depth: Int
        /// Guide columns in front of it, 1...`maxLevel` (a top-level member is level 1).
        public var level: Int
        /// `continues[l]`: level l+1 has a later sibling, so its line runs on through
        /// this row; the last column is the row's own elbow (`ChainElbows`).
        public var guides: [Bool] = []
        /// Deeper than `maxLevel`: the row it hangs under, for its "↳ role" prefix.
        public var cappedUnder: T?
        public var node = Node<T>()
    }

    public static let maxLevel = 3

    /// When a chain row with no stored choice and nothing selected opens.
    public enum DefaultOpen: Sendable {
        /// While a descendant is waiting (the old sidebar).
        case waiting
        /// While any member is running: an active chain's card is open, a quiet one
        /// collapses to its strip (juancode-v68m).
        case live
    }

    /// The fold key of a chain's own row, kept apart from member (session id) keys.
    public static func chainKey(_ slug: String) -> String { "chain:" + slug }

    /// Choices as stored ("key=o,key=f"). A bare entry is a slug from the old
    /// folded-only list ("sidebar.foldedChains"), so it stays folded.
    public static func decode(_ stored: String) -> [String: Choice] {
        var out: [String: Choice] = [:]
        for entry in stored.split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { out[parts[0]] = parts[1] == "o" ? .opened : .folded }
            else { out[chainKey(parts[0])] = .folded }
        }
        return out
    }

    public static func encode(_ choices: [String: Choice]) -> String {
        choices.keys.sorted().map { "\($0)=\(choices[$0] == .opened ? "o" : "f")" }.joined(separator: ",")
    }

    /// Folds `nested` (a chain's members, `DispatchTree.nest`'s output) under the chain
    /// row keyed `chainKey`; members are keyed by `id`.
    ///
    /// A row with anything below it (the chain row included) is open by default while
    /// a descendant is `waiting` and folded otherwise; a `choices` entry for its key
    /// overrides that default; a `selected` descendant always holds it open (`.forced`).
    /// Only rows whose ancestors are all open come back in `rows`. `chainOpens` sets
    /// the chain row's default and, when `.live`, every member row's: a dispatcher with a
    /// running descendant starts open so its live children are visible.
    public static func fold<T>(chainKey: String, _ nested: [(item: T, depth: Int)],
                               id: (T) -> String, choices: [String: Choice],
                               running: (T) -> Bool, waiting: (T) -> Bool,
                               selected: (T) -> Bool,
                               chainOpens: DefaultOpen = .waiting) -> (chain: Node<T>, rows: [Row<T>]) {
        let chain = node(key: chainKey, below: nested.map(\.item), choices: choices,
                         running: running, waiting: waiting, selected: selected,
                         opensWhileLive: chainOpens == .live)
        if case .folded = chain.fold { return (chain, []) }
        return (chain, rows(nested, base: 1, id: id, choices: choices,
                            running: running, waiting: waiting, selected: selected,
                            opensWhileLive: chainOpens == .live))
    }

    /// The shown rows of `nested` with the same folds, caps and guides as a chain's
    /// members, with no chain row above them. `base` is a root's level: 1 under a
    /// chain row, 0 for loose sessions in a project, whose roots draw no guide.
    public static func rows<T>(_ nested: [(item: T, depth: Int)], base: Int,
                               id: (T) -> String, choices: [String: Choice],
                               running: (T) -> Bool, waiting: (T) -> Bool,
                               selected: (T) -> Bool, opensWhileLive: Bool = false) -> [Row<T>] {
        var rows: [Row<T>] = []
        var i = 0
        while i < nested.count {
            let (item, depth) = nested[i]
            var end = i + 1
            while end < nested.count, nested[end].depth > depth { end += 1 }
            let below = nested[(i + 1)..<end].map(\.item)
            var row = Row(item: item, depth: depth, level: min(depth + base, maxLevel))
            if depth + base > maxLevel, let p = nested[..<i].lastIndex(where: { $0.depth < depth }) {
                row.cappedUnder = nested[p].item
            }
            row.node = node(key: id(item), below: below, choices: choices,
                            running: running, waiting: waiting, selected: selected,
                            opensWhileLive: opensWhileLive)
            rows.append(row)
            if case .folded = row.node.fold { i = end } else { i += 1 }
        }
        let guides = guides(rows.map(\.level))
        for r in rows.indices { rows[r].guides = guides[r] }
        return rows
    }

    /// One row's fold, bold and strip from everything below it.
    private static func node<T>(key: String, below: [T], choices: [String: Choice],
                                running: (T) -> Bool, waiting: (T) -> Bool,
                                selected: (T) -> Bool, opensWhileLive: Bool = false) -> Node<T> {
        var out = Node<T>()
        guard !below.isEmpty else { return out }
        let open: Bool
        if below.contains(where: selected) {
            out.fold = .forced
            return out
        } else if let choice = choices[key] {
            open = choice == .opened
        } else {
            open = opensWhileLive ? below.contains(where: running) : below.contains(where: waiting)
        }
        guard !open else { out.fold = .open(below.count); return out }
        out.fold = .folded(below.count)
        out.bold = below.contains(where: waiting)
        out.strip = strip(below.filter(running))
        return out
    }

    /// Up to 4 glyphs; past that the first 3 and the rest as a count.
    public static func strip<T>(_ running: [T]) -> Strip<T> {
        running.count > 4 ? Strip(items: Array(running.prefix(3)), overflow: running.count - 3)
                          : Strip(items: running)
    }

    /// Each row's guide columns from the shown rows' levels: column l continues when
    /// level l+1 has a later sibling, so a line stops at its level's last child.
    public static func guides(_ levels: [Int]) -> [[Bool]] {
        levels.indices.map { i in
            (0..<levels[i]).map { l in
                levels[(i + 1)...].first { $0 <= l + 1 }.map { $0 == l + 1 } ?? false
            }
        }
    }

    /// A member's title (design 3, rule 5): its role leads, "impl · Floor of 3 rows";
    /// a title that only repeats the chain's name gives just the role, shortened
    /// (`short`); no role leaves
    /// the title as it is. `cappedUnder` is the role of the row a too-deep row hangs
    /// under (`Row.cappedUnder`), which prefixes "↳ role".
    public static func title(_ title: String, role: String?, chainName: String,
                             cappedUnder: String? = nil) -> String {
        var out = title
        if let role, !role.isEmpty {
            let role = short(role)
            out = echoes(title, chainName) ? role : "\(role) · \(title)"
        }
        if let cappedUnder, !cappedUnder.isEmpty { out = "↳ \(short(cappedUnder)) \(out)" }
        return out
    }

    /// A member's label in the redesigned sidebar (juancode-v68m): the short role as
    /// a separate chip, then the session's title unchanged. A nested member (`depth`
    /// >= 1, dispatched by a member) and a member with no role get no chip. An empty
    /// title falls back to the chip's role, then to the chain's name, never "".
    public static func label(_ title: String, role: String?, depth: Int,
                             chainName: String) -> (chip: String?, title: String) {
        let role = role.flatMap { $0.isEmpty ? nil : short($0) }
        let chip = depth == 0 ? role : nil
        let shown = title.trimmingCharacters(in: .whitespaces).isEmpty ? (role ?? chainName) : title
        return (chip, shown)
    }

    /// The name a chain card shows: a chain named after its project (case-insensitive
    /// equal to the project folder name) or after a commit hash (7-40 hex chars) says
    /// nothing, so it shows its first member's title instead. The caller passes the
    /// first member in nest order (`DispatchTree.nest`'s first row: the chain's
    /// earliest root). A uuid name says nothing either. No usable title: the stored name.
    public static func displayName(_ name: String, project: String, firstMemberTitle: String?) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let isHash = (7...40).contains(trimmed.count) && trimmed.allSatisfy(\.isHexDigit)
        guard trimmed.caseInsensitiveCompare(project) == .orderedSame || isHash || UUID(uuidString: trimmed) != nil,
              let first = firstMemberTitle?.trimmingCharacters(in: .whitespaces), !first.isEmpty
        else { return name }
        return first
    }

    /// The designs' short role labels (images 4 and 5); an unknown role stays as stored.
    static func short(_ role: String) -> String {
        switch role {
        case "implementer": "impl"
        case "tester": "tests"
        case "reviewer": "review"
        case "orchestrator": "orch"
        case "planner": "plan"
        default: role
        }
    }

    /// Same words, ignoring case, punctuation and spacing.
    static func echoes(_ title: String, _ chainName: String) -> Bool {
        func words(_ s: String) -> [Substring] {
            s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        }
        let t = words(title)
        return !t.isEmpty && t == words(chainName)
    }
}

// Equatable so a sidebar row built from them can be skipped when unchanged (juancode-bknf).
extension ChainFold.Strip: Equatable where T: Equatable {}
extension ChainFold.Node: Equatable where T: Equatable {}
