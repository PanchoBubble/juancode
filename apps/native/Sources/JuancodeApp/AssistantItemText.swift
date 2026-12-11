import SwiftUI
import JuancodeCore

/// Where an assistant item sits: Needs you (NeedsYouPanel), To do or Agent working (My tasks).
/// Finished, dismissed and untriaged items are in none of them.
enum TodayColumn {
    case needsYou, todo, working

    static func columns(items: [AssistantItem], ranked: [String]) -> [TodayColumn: [AssistantItem]] {
        var out: [TodayColumn: [AssistantItem]] = [:]
        // The plan's ranking first, then the rest in the order the sidecar keeps them.
        let rank = Dictionary(ranked.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let ordered = items.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? ranked.count + a.offset, rb = rank[b.element.id] ?? ranked.count + b.offset
            return ra < rb
        }.map(\.element)
        // Untriaged proposals sit in the Today inbox, not on the board.
        for item in ordered where !item.inInbox {
            let column: TodayColumn?
            switch item.state {
            case "dismissed", "completed", "failed": column = nil
            case "dispatched", "accepted": column = .working
            default: column = item.kind == "dispatch" && item.state != "snoozed" ? .needsYou : .todo
            }
            if let column { out[column, default: []].append(item) }
        }
        // Snoozed sits at the bottom of To do.
        out[.todo] = out[.todo].map { $0.filter { $0.state != "snoozed" } + $0.filter { $0.state == "snoozed" } }
        return out
    }
}

/// What an assistant item or FYI row prints, cleaned of the raw text the sources hand over:
/// full addresses, URLs, rule lines of underscores, and filler the model used to add.
@MainActor enum TodayText {
    struct Card { var title: String; var sender: String?; var preview: String?; var source: String? }
    struct Fyi { var source: String; var at: Date?; var text: String }

    static func card(_ item: AssistantItem) -> Card {
        var lines = (item.body ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var title = item.headline
        // Older triage cards are all titled "Mail needs you" with the action as the body's last line.
        if item.title?.hasSuffix(" needs you") == true, lines.count >= 2 { title = lines.removeLast() }
        var sender: String?
        var preview = lines.first
        // notify_owner bodies from triage start "author: text"; an author has no spaces.
        if let line = lines.first, let colon = line.range(of: ": "), !line[..<colon.lowerBound].contains(" ") {
            sender = shortName(String(line[..<colon.lowerBound]))
            preview = String(line[colon.upperBound...])
        }
        let cleaned = preview.map(clean)
        return Card(title: clean(title), sender: sender,
                    preview: cleaned?.isEmpty == false && cleaned != clean(title) ? cleaned : nil,
                    source: item.sourceRefs.first?.sourceKind ?? item.link.flatMap(sourceOf))
    }

    /// "chris.swadling@lumalabs.ai" → "Chris Swadling"; anything else is kept.
    static func shortName(_ author: String) -> String {
        guard let at = author.firstIndex(of: "@"), at > author.startIndex else { return author }
        return author[..<at].split(whereSeparator: { ".-_+".contains($0) })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[_=*~\-]{3,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\s\-–—:.…]+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func sourceOf(_ link: String) -> String? {
        guard let host = URL(string: link)?.host else { return nil }
        return host.hasPrefix("mail.") ? "gmail" : host.hasPrefix("calendar.") ? "calendar" : host.hasSuffix("slack.com") ? "slack" : nil
    }

    /// The button that replaces a printed URL.
    static func openLabel(_ link: String) -> String {
        switch sourceOf(link) {
        case "gmail": "Open in Gmail"
        case "calendar": "Open in Calendar"
        case "slack": "Open in Slack"
        default: "Open link"
        }
    }

    /// "gmail 2026-12-07T11:00:00Z: text", or the older "gmail: text".
    static func fyi(_ line: String) -> Fyi {
        guard let colon = line.range(of: ": ") else { return Fyi(source: "", at: nil, text: line) }
        let head = line[..<colon.lowerBound].split(separator: " ", maxSplits: 1)
        guard let kind = head.first, !kind.contains(where: { !$0.isLetter }) else { return Fyi(source: "", at: nil, text: line) }
        var text = String(line[colon.upperBound...])
        // Older lines end with advice meant for the planner, not for the owner.
        for filler in [#"[.;,]?\s*(it'?s )?worth (a line|a glance|reviewing)[^.;]*[.;]?"#,
                       #"[.;,]?\s*(there is )?no reply( or decision)? (is )?(needed|pending)[.;]?"#] {
            text = text.replacingOccurrences(of: filler, with: "", options: [.regularExpression, .caseInsensitive])
        }
        // Lead-ins that push the subject past the one-line clamp.
        text = clean(text.replacingOccurrences(of: #"^(auto-generated|automated|upcoming)\s+"#, with: "",
                                               options: [.regularExpression, .caseInsensitive]))
        text = text.prefix(1).uppercased() + text.dropFirst()
        return Fyi(source: String(kind), at: head.count > 1 ? AssistantModel.date(String(head[1])) : nil, text: text)
    }
}
