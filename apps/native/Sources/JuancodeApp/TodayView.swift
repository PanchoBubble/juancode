import SwiftUI
import JuancodeCore

/// Today as its own main-area view, like Beads (juancode-kpnx): the day's plan as a
/// board of cards. An overlay over the detail area, so the panes underneath stay
/// mounted; Esc, the x, or selecting a session closes it.
struct TodayView: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        if oracle.assistant.showBoard { board } else { BriefChatView(assistant: oracle.assistant) }
    }

    private var board: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
                Text("Today").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button { oracle.assistant.showBoard = false } label: { Text("Brief ⌘↩").font(.system(size: 11, weight: .medium)) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .controlSize(.small).help("Show the Brief chat").clickCursor()
                Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                Button { model.showingToday = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close").clickCursor()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            AssistantViews(assistant: oracle.assistant)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.appSurface)
        // The window key monitor in SwiftTermLive mirrors this for a focused terminal.
        .onExitCommand { model.showingToday = false }
    }
}

/// Today's own toolbar icon, beside the bell; orange when something needs you.
struct TodayToolbarButton: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle

    var body: some View {
        // Pending trust-gate approvals live on AssistantModel, which AppModel cannot see.
        let needsYou = model.todayNeedsYouCount + oracle.assistant.approvals.count
        Button {
            oracle.assistant.showBoard = true
            model.toggleTodayView()
        } label: {
            Label("Today", systemImage: model.showingToday ? "sun.max.fill" : "sun.max")
        }
        .help(needsYou > 0 ? "Today: \(needsYou) need you (⇧⌘A)" : "Today (⇧⌘A)")
        .foregroundStyle(needsYou > 0 ? Color.orange : Color.primary)
        .clickCursor()
    }
}

extension AppModel {
    func openToday() {
        showingToday = true
    }

    func toggleTodayView() {
        showingToday.toggle()
    }

    /// The Today button's badge: what sessions are waiting on you for.
    var todayNeedsYouCount: Int { assistantQuestions.count + sessionProseQuestions.count + assistantWaitingSessions.count }
}

/// Where an assistant item sits on the Today board. Session cards (questions,
/// waiting terminals, finished updates) are placed by the view; this places items.
enum TodayColumn: CaseIterable {
    case needsYou, todo, working, done

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .todo: "To do"
        case .working: "Agent working"
        case .done: "Done"
        }
    }

    var tint: Color {
        switch self {
        case .needsYou: .orange
        case .todo: .gray
        case .working: .blue
        case .done: .green
        }
    }

    static func columns(items: [AssistantItem], ranked: [String], seenOpen: Set<String>) -> [TodayColumn: [AssistantItem]] {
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
            case "dismissed": column = nil
            // No completion time is stored, so "done today" means: in today's plan, or
            // seen open while this app ran.
            case "completed", "failed": column = rank[item.id] != nil || seenOpen.contains(item.id) ? .done : nil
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

/// What a Today card or FYI row prints, cleaned of the raw text the sources hand over:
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
