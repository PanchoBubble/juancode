import SwiftUI
import JuancodeCore
import JuancodeWire

/// The sidebar's Needs you panel (juancode-i2hv.8, design columns A–C): what waits on
/// the owner, in the Today board's order (approvals, questions, waiting terminals, then
/// the items TodayColumn places in Needs you). Expanded shows every item, the top one
/// with its why and actions; all clear and collapsed are one line each.
struct NeedsYouPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @AppStorage("sidebar.needsYou.collapsed") private var collapsed = false
    /// Why the last option click sent nothing.
    @State private var promptFailure: String?

    /// One waiting thing, already in priority order.
    private struct Entry: Identifiable {
        enum Source { case approval(AssistantApproval), question(ChainHandoff), prose(SessionMeta), session(SessionMeta), item(AssistantItem) }
        var id: String
        var title: String
        var why: String?
        var due: Date?
        var ageMs: Int?
        var source: Source
    }

    private var entries: [Entry] {
        let assistant = oracle.assistant
        let items = TodayColumn.columns(items: assistant.snapshot?.items ?? [],
                                        ranked: assistant.snapshot?.brief?.itemIds ?? [])[.needsYou] ?? []
        return assistant.approvals.map {
            Entry(id: "a:" + $0.id, title: "Approve \($0.tool)", why: $0.summary,
                  due: AssistantModel.date($0.createdAt)?.addingTimeInterval(AssistantModel.approvalWait),
                  source: .approval($0))
        } + model.assistantQuestions.map { q in
            let asker = model.sessions.first { $0.id == q.source.sessionId }
            return Entry(id: "q:" + q.id, title: "\(asker?.title ?? "A session") asks a question", why: q.summary,
                         ageMs: q.createdAt, source: .question(q))
        } + model.sessionProseQuestions.map { s, q in
            Entry(id: "prose:" + s.id, title: "\(s.title) asks a question", why: q.details.isEmpty ? q.questions.joined(separator: " ") : q.details.map(\.body).joined(separator: "\n"),
                  ageMs: q.at, source: .prose(s))
        } + model.assistantWaitingSessions.map {
            Entry(id: "s:" + $0.id, title: $0.title,
                  why: model.terminalPrompts[$0.id]?.question.body ?? "Waiting for your answer in the terminal",
                  ageMs: $0.updatedAt, source: .session($0))
        } + items.map {
            Entry(id: "i:" + $0.id, title: TodayText.card($0).title, why: TodayText.clean($0.whyNow),
                  due: AssistantModel.date($0.dueAt), source: .item($0))
        }
    }

    var body: some View {
        let entries = entries
        VStack(alignment: .leading, spacing: 8) {
            header(entries)
            if !collapsed, let top = entries.first {
                topCard(top)
                ForEach(entries.dropFirst()) { row($0) }
                footer
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        // Fable v3 warm orange while something waits: #F0965E at 8% fill, 40% border.
        .background(RoundedRectangle(cornerRadius: 8).fill(entries.isEmpty ? Color.appHairline(0.05) : AgentMapAssistantPanel.needsYou.opacity(0.078)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(entries.isEmpty ? Color.appHairline(0.12) : AgentMapAssistantPanel.needsYou.opacity(0.40)))
        .accessibilityElement(children: .contain)
    }

    private func header(_ entries: [Entry]) -> some View {
        HStack(spacing: 6) {
            Text("Needs you").font(.system(size: 12, weight: .semibold))
            Text("\(entries.count)").font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundStyle(entries.isEmpty ? Color.secondary : AgentMapStyle.badgeInk)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(entries.isEmpty ? Color.appHairline(0.12) : AgentMapAssistantPanel.needsYou))
            // Collapsed: the top item's deadline stays in view.
            if collapsed, let top = entries.first {
                Text("· " + (top.due.map { "\(top.title) by \(Self.time($0))" } ?? top.title))
                    .font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if entries.isEmpty {
                briefButton
            } else {
                Button { withAnimation(.snappy(duration: 0.2)) { collapsed.toggle() } } label: {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .accessibilityLabel(collapsed ? "Expand Needs you" : "Collapse Needs you")
            }
        }
    }

    private func topCard(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(Color.orange).frame(width: 6, height: 6)
                Text(entry.title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                Spacer(minLength: 4)
                when(entry)
            }
            if let why = entry.why, !why.isEmpty, why != entry.title {
                Text(why).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(prompt(entry) == nil ? 2 : 10).padding(.leading, 12)
            }
            if case let .session(s) = entry.source, let prompt = prompt(entry) {
                choices(s.id, prompt)
            }
            HStack(spacing: 6) {
                Button("Review") { review(entry) }.buttonStyle(.borderedProminent)
                switch entry.source {
                case .question, .prose, .session:
                    Button("Ignore") { ignore(entry) }
                        .help(ignoreHelp(entry))
                case let .item(item):
                    Button("Done") { Task { await oracle.assistant.done(item) } }
                    Button("Snooze") {
                        Task {
                            await oracle.assistant.itemAction(item, .snooze(itemId: item.id,
                                until: FixtureAssistantClient.instant(Date().addingTimeInterval(3600))), state: "snoozed")
                        }
                    }
                    .help("Snooze for 1 hour")
                case .approval:
                    EmptyView()
                }
            }
            .controlSize(.small).clickCursor().padding(.leading, 12)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.orange, lineWidth: onMap(entry) ? 1.5 : 0))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(onMap(entry) ? .isSelected : [])
    }

    private func prompt(_ entry: Entry) -> TerminalPrompt? {
        if case let .session(s) = entry.source { model.terminalPrompts[s.id] } else { nil }
    }

    /// The dialog's choices: buttons that press its key, or plain text where no key is safe.
    private func choices(_ sessionId: String, _ prompt: TerminalPrompt) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(prompt.question.options.enumerated()), id: \.offset) { index, option in
                let text = option.detail.isEmpty ? option.label : "\(option.label): \(option.detail)"
                if prompt.keys.isEmpty {
                    Text("• " + text).font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    Button {
                        promptFailure = nil
                        Task {
                            do { try await model.answerTerminalPrompt(sessionId, prompt, option: index) }
                            catch { promptFailure = error.localizedDescription }
                        }
                    } label: {
                        Text(index == prompt.question.recommended ? text + " (recommended)" : text)
                            .font(.system(size: 11)).multilineTextAlignment(.leading).lineLimit(3)
                    }
                    .controlSize(.small).clickCursor()
                }
            }
            if let promptFailure { Text(promptFailure).font(.system(size: 11)).foregroundStyle(.red) }
        }
        .padding(.leading, 12)
    }

    /// Whether the open map has this entry's pebble selected (juancode-l4im.15): selecting
    /// either end focuses both.
    private func onMap(_ entry: Entry) -> Bool {
        model.showingAgentMap && Self.sessionId(entry).map(model.agentMapSelection.contains) == true
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 4) {
            Button { review(entry) } label: {
                HStack(spacing: 6) {
                    Circle().fill(Self.dot(entry)).frame(width: 6, height: 6)
                    Text(entry.title).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    when(entry)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor().help(entry.why ?? entry.title)
            .accessibilityAddTraits(onMap(entry) ? .isSelected : [])
            if canIgnore(entry) {
                Button { ignore(entry) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).clickCursor()
                .help(ignoreHelp(entry))
                .accessibilityLabel("Ignore \(entry.title)")
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.orange.opacity(onMap(entry) ? 0.18 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.orange, lineWidth: onMap(entry) ? 1 : 0))
        .padding(.horizontal, -4).padding(.vertical, -2)
    }

    private func canIgnore(_ entry: Entry) -> Bool {
        switch entry.source {
        case .question, .prose, .session: true
        case .approval, .item: false
        }
    }

    private func ignoreHelp(_ entry: Entry) -> String {
        switch entry.source {
        case .question, .prose: "Ignore this question without replying"
        case .session: "Ignore this waiting prompt without sending input"
        case .approval, .item: ""
        }
    }

    private func ignore(_ entry: Entry) {
        switch entry.source {
        case let .question(q): model.ignoreQuestion(q)
        case let .prose(s): model.ignoreProseQuestion(sessionId: s.id)
        case let .session(s): model.ignoreWaitingSession(s.id)
        case .approval, .item: break
        }
    }

    private var footer: some View {
        HStack {
            let fyi = oracle.assistant.snapshot?.fyi?.count ?? 0
            if fyi > 0 { Text("\(fyi) FYI").font(.system(size: 11)).foregroundStyle(.secondary) }
            Spacer()
            briefButton
        }
    }

    private var briefButton: some View {
        Button("Brief ›") { oracle.assistant.briefSection = .brief; model.openBrief() }
            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor).clickCursor()
            .accessibilityLabel("Open the Brief")
    }

    /// A deadline in orange, else how long it has waited.
    @ViewBuilder private func when(_ entry: Entry) -> some View {
        if let due = entry.due {
            Text(Self.time(due)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.orange)
        } else if let age = entry.ageMs, age > 0 {
            Text(shortAge(age)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    private static func dot(_ entry: Entry) -> Color {
        switch entry.source {
        case .approval: .orange
        case .question, .prose, .session: .blue
        case .item: .secondary
        }
    }

    enum QuestionReviewTarget: Equatable {
        case focusMap(sessionId: String)
        case questionsWindow(select: String)
    }

    /// On the map, a question whose session has a pebble focuses that pebble for in-place
    /// answering; outside the map or with no map pebble, it falls back to Questions.
    static func questionReviewTarget(
        sessionId: String?,
        selectId: String,
        showingAgentMap: Bool,
        hasMapPebble: (String) -> Bool
    ) -> QuestionReviewTarget {
        if showingAgentMap, let sessionId, hasMapPebble(sessionId) {
            return .focusMap(sessionId: sessionId)
        }
        return .questionsWindow(select: selectId)
    }

    /// Questions answer in place on the map (or open the Questions window outside it);
    /// sessions open in place; approvals open their sheet; items run their Today action.
    private func review(_ entry: Entry) {
        let hasPebble: (String) -> Bool = { id in
            model.agentMap.sessions.contains { $0.id == id || $0.predecessors.contains(id) }
        }
        switch entry.source {
        case let .approval(a):
            oracle.assistant.approvalSheet = a
        case let .question(q):
            switch Self.questionReviewTarget(
                sessionId: q.source.sessionId,
                selectId: q.id,
                showingAgentMap: model.showingAgentMap,
                hasMapPebble: hasPebble
            ) {
            case let .focusMap(id) where model.focusAgentMap(id):
                if model.questionsWindow.isDocked { model.questionsWindow.close() }
            case .focusMap, .questionsWindow:
                model.questionsWindow.show(.needsYou, select: q.id, model: model)
            }
        case let .prose(s):
            switch Self.questionReviewTarget(
                sessionId: s.id,
                selectId: entry.id,
                showingAgentMap: model.showingAgentMap,
                hasMapPebble: hasPebble
            ) {
            case let .focusMap(id) where model.focusAgentMap(id):
                if model.questionsWindow.isDocked { model.questionsWindow.close() }
            case .focusMap, .questionsWindow:
                model.questionsWindow.show(.needsYou, select: entry.id, model: model)
            }
        case let .session(s):
            if model.focusAgentMap(s.id) { return }
            if let item = model.terminalPromptQuestions.first(where: { $0.sessionId == s.id }) {
                model.questionsWindow.show(.needsYou, select: item.id, model: model)
            } else {
                open(s.id)
            }
        case let .item(item):
            let action: AssistantAction = item.kind == "dispatch" ? .reviewDispatch(itemId: item.id) : .open(itemId: item.id)
            Task { await oracle.assistant.perform(action) }
        }
    }

    private static func sessionId(_ entry: Entry) -> String? {
        switch entry.source {
        case let .question(q): q.source.sessionId
        case let .prose(s), let .session(s): s.id
        case .approval, .item: nil
        }
    }

    private func open(_ sessionId: String) {
        model.showingBrief = false
        if model.isOracleSession(sessionId) { model.openAssistantChat?(sessionId) } else { model.revealSession(sessionId) }
    }
}
