import SwiftUI
import JuancodeCore

/// The pinned Today chat in the main pane (juancode-i2hv.11, design frame 2; juancode-la7e):
/// today's brief with its items inline, then today's messages interleaved with the live
/// notification feed (everything the notify router routes toward Telegram), chips and a
/// composer. It is the other face of the Today overlay; "Board ⌘↩" flips to the board.
struct BriefChatView: View {
    @Bindable var assistant: AssistantModel
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @FocusState private var composerFocused: Bool
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let error = assistant.error {
                            Text(error).font(.system(size: 12)).foregroundStyle(.red)
                        }
                        briefBlock
                        ForEach(timeline) { row in
                            switch row {
                            case let .message(m): message(for: m)
                            case let .notice(entry): feedRow(entry)
                            }
                        }
                        if assistant.busy && !assistant.refreshing {
                            ProgressView().controlSize(.small)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: AssistantChatView.columnWidth, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: timeline.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
            VStack(alignment: .leading, spacing: 8) {
                chips
                composer
            }
            .frame(maxWidth: AssistantChatView.columnWidth)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .background(Color.appPanel)
        // Today's runner has no tools to read a file, so a drop goes to the Assistant chat's composer.
        .dropDestination(for: URL.self) { urls, _ in
            let files = AssistantChatView.adding(urls, to: [])
            guard !files.isEmpty else { return false }
            oracle.handedFiles = AssistantChatView.adding(files, to: oracle.handedFiles)
            model.showingToday = false
            if let id = oracle.oracleSessionId { oracle.openAssistantChat(id) } else { oracle.startAgent() }
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay { if dropTargeted { AssistantChatView.dropOverlay } }
        .task { if assistant.snapshot == nil { await assistant.load() } }
        .task {
            // Polled while open: the router is the record, so a missed poll only delays a row.
            while !Task.isCancelled {
                await assistant.loadFeed()
                await Nap.duration(.seconds(3))
            }
        }
        .onAppear { composerFocused = true }
        .onExitCommand { model.showingToday = false }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.max").foregroundStyle(.orange)
            Text("Today").font(.system(size: 14, weight: .semibold))
            Spacer()
            Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            if !assistant.feed.isEmpty {
                Button("Clear all") { Task { await assistant.clearFeed() } }
                    .controlSize(.small).help("Clear every notification; none of them will go to Telegram").clickCursor()
            }
            Button { assistant.showBoard = true } label: { Text("Board ⌘↩").font(.system(size: 11, weight: .medium)) }
                .keyboardShortcut(.return, modifiers: .command)
                .controlSize(.small).help("Show the Today board").clickCursor()
            Button { model.showingToday = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Close").clickCursor()
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var summary: String {
        let count = assistant.briefToDo.count
        var parts = [count == 0 ? "Nothing to do" : "\(count) to do"]
        if let next = assistant.nextDue {
            parts.append("next: \(TodayText.card(next.item).title) \(next.at.formatted(date: .omitted, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Brief, messages and the feed

    private enum Row: Identifiable {
        case message(AssistantMessage)
        case notice(NotifyFeedEntry)
        var id: String {
            switch self {
            case let .message(m): "m:\(m.id)"
            case let .notice(e): "n:\(e.id)"
            }
        }
    }

    /// Today's messages and the feed, in time order.
    private var timeline: [Row] {
        let dated = assistant.briefMessages.map { (AssistantModel.date($0.createdAt) ?? .distantPast, Row.message($0)) }
            + assistant.feed.map { (Date(timeIntervalSince1970: $0.at / 1000), Row.notice($0)) }
        // Stable for equal times: messages keep their order.
        return dated.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element.1)
    }

    /// The session a feed row is about, by its pane title.
    private func sessionTitle(_ entry: NotifyFeedEntry) -> String? {
        guard let id = entry.sessionId else { return nil }
        return (model.sessions + model.externalSessions).first { $0.id == id }?.title
    }

    private func feedRow(_ entry: NotifyFeedEntry) -> some View {
        let session = sessionTitle(entry)
        let icon = switch entry.kind {
        case "urgent": "exclamationmark.triangle.fill"
        case "blocking": "bell.badge.fill"
        default: "bell"
        }
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(entry.resolved ? Color.secondary : entry.kind == "info" ? .blue : .orange)
                .accessibilityLabel(entry.kind)
            VStack(alignment: .leading, spacing: 3) {
                stamp([session ?? "Notification", entry.resolved ? "handled" : nil].compactMap { $0 }.joined(separator: " · "),
                      Date(timeIntervalSince1970: entry.at / 1000))
                Text(entry.title).font(.system(size: 13, weight: .medium))
                if !entry.body.isEmpty {
                    Text(entry.body).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(6).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if let id = entry.approvalId, !entry.resolved {
                        Button("Review…") { assistant.reviewApproval(id: id) }
                            .buttonStyle(.borderedProminent).help("See what it wants to run, then approve or deny")
                    }
                    if let id = entry.sessionId {
                        Button("Open") { model.showingToday = false; model.revealSession(id) }
                            .help("Go to the session")
                    }
                    Button("Task") {
                        let title = session.map { "\($0): \(entry.title)" } ?? entry.title
                        Task { await assistant.feedToTask(entry, title: title) }
                    }
                    .help("Turn this into a Today card and clear it")
                    Button("Clear") { Task { await assistant.clearFeed([entry.id]) } }
                        .help("Clear it here; it won't go to Telegram")
                }
                .controlSize(.small).padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .opacity(entry.resolved ? 0.6 : 1)
        .padding(10)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
        .clickCursor()
    }

    @ViewBuilder private var briefBlock: some View {
        if let brief = assistant.todaysBrief {
            VStack(alignment: .leading, spacing: 8) {
                stamp("Brief", AssistantModel.date(brief.generatedAt))
                let items = assistant.briefToDo
                Text(items.isEmpty ? "Nothing needs you today." : "Morning. \(items.count == 1 ? "One thing" : "\(items.count) things") for today, in this order:")
                    .font(.system(size: 13))
                if !items.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            itemRow(index + 1, item)
                        }
                    }
                    .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        } else if assistant.snapshot != nil {
            Text("No brief yet today.").font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }

    private func itemRow(_ number: Int, _ item: AssistantItem) -> some View {
        HStack(spacing: 10) {
            Text("\(number)").font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(.orange)
            Text(TodayText.card(item).title).font(.system(size: 13)).lineLimit(2)
            if item.state == "snoozed" { Text("Snoozed").font(.system(size: 11)).foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            if item.kind == "dispatch" {
                Button("Review") { Task { await assistant.perform(.reviewDispatch(itemId: item.id)) } }
                    .buttonStyle(.borderedProminent)
            } else if ["proposed", "snoozed"].contains(item.state) {
                Button("Do it") { Task { await assistant.doIt(item) } }
                    .help("Hand this to the Assistant chat")
            }
            Button("Done") { Task { await assistant.done(item) } }
        }
        .controlSize(.small)
        .disabled(assistant.pendingItems.contains(item.id))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .clickCursor()
    }

    @ViewBuilder private func message(for m: AssistantMessage) -> some View {
        if m.role == "user" {
            HStack {
                Spacer(minLength: 60)
                Text(m.text).font(.system(size: 13)).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                stamp("Today", AssistantModel.date(m.createdAt))
                Text(m.text).font(.system(size: 13)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func stamp(_ who: String, _ at: Date?) -> some View {
        Text(at.map { "\(who) · \($0.formatted(date: .omitted, time: .shortened))" } ?? who)
            .font(.system(size: 11)).foregroundStyle(.secondary)
    }

    // MARK: Chips and composer

    private var chips: some View {
        HStack(spacing: 6) {
            chip("What's next?") { await assistant.say("What's next?") }
            if !assistant.briefToDo.isEmpty { chip("Snooze all 1 h") { await assistant.snoozeAll() } }
            if let next = assistant.nextDue {
                let title = TodayText.card(next.item).title
                chip("Prep me for \(next.at.formatted(date: .omitted, time: .shortened))") {
                    await assistant.say("Prep me for \(title)")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ label: String, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Text(label).font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .overlay(Capsule().strokeBorder(Color.appDivider))
        }
        .buttonStyle(.plain).disabled(assistant.busy).clickCursor()
    }

    private var composer: some View {
        TextField("Tell Today what to do…", text: $assistant.draft, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6)
            .focused($composerFocused)
            .onSubmit { Task { await assistant.send() } }
            .disabled(assistant.snapshot == nil)
            .padding(10)
            .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(composerFocused ? Color.accentColor.opacity(0.6) : Color.appDivider))
    }
}
