import SwiftUI
import JuancodeCore
import JuancodeWire

/// Which live question source an in-place map card answers.
enum AgentMapQuestionKind: Equatable {
    case handoff(ChainHandoff)
    case prose(sessionId: String, question: AppModel.ProseQuestion)
}

/// One open question shown in place on an Agents at work pebble, ready to answer
/// without opening the docked Questions side panel.
struct AgentMapQuestion: Identifiable, Equatable {
    /// Stable ID for reconciling drafts when Telegram or another window answers first:
    /// `handoff.id` for `chain_ask`, or `prose:<sessionId>:<at>` so a later prose
    /// question on the same session never inherits an earlier draft.
    var id: String
    var sessionId: String
    var text: String
    var blocked: String?
    var ticket: String?
    var options: [String]
    var recommended: Int?
    var askedAt: Int
    var kind: AgentMapQuestionKind
    /// Each option's description, aligned with `options`.
    var notes: [String] = []

    /// Resolves open questions for `session` across its lineage (`[id] + predecessors`).
    /// `chain_ask` handoffs take precedence over prose questions, matching `NeedsYouPanel`.
    /// Empty when the pebble only waits in its terminal.
    static func resolve(
        for session: MapSession,
        handoffs: [ChainHandoff],
        proseQuestions: [String: AppModel.ProseQuestion]
    ) -> [AgentMapQuestion] {
        let ids = [session.id] + session.predecessors
        let matchedHandoffs = handoffs.filter { h in
            h.source.sessionId.map(ids.contains) == true
        }
        if !matchedHandoffs.isEmpty {
            return matchedHandoffs.map { handoff in
                let item = QuestionItem(handoff)
                return AgentMapQuestion(
                    id: handoff.id,
                    sessionId: handoff.source.sessionId ?? session.id,
                    text: item.asks.joined(separator: "\n\n"),
                    blocked: item.blocked,
                    ticket: handoff.beadsIssue,
                    options: item.options,
                    recommended: item.recommended,
                    askedAt: handoff.createdAt,
                    kind: .handoff(handoff)
                )
            }
        }
        return ids.compactMap { id in
            guard let pq = proseQuestions[id] else { return nil }
            let item = QuestionItem(sessionId: id, pq)
            let options = item.asks.count == 1 ? item.options(at: 0) : []
            // Several questions share one text field, so their options are listed as text.
            let text = item.asks.count == 1
                ? item.body(at: 0)
                : item.asks.indices.map { i in
                    (["\(item.number(at: i)). \(item.body(at: i))"] + zip(item.details.isEmpty ? [] : item.options(at: i), item.notes(at: i))
                        .map { "   • \($0)" + ($1.isEmpty ? "" : ": \($1)") }).joined(separator: "\n")
                }.joined(separator: "\n")
            return AgentMapQuestion(
                id: proseId(sessionId: id, at: pq.at),
                sessionId: id,
                text: text,
                blocked: nil,
                ticket: nil,
                options: options,
                recommended: item.asks.count == 1 ? item.recommended(at: 0) : nil,
                askedAt: pq.at,
                kind: .prose(sessionId: id, question: pq),
                notes: item.asks.count == 1 ? item.notes(at: 0) : []
            )
        }
    }

    static func proseId(sessionId: String, at: Int) -> String {
        "prose:\(sessionId):\(at)"
    }

    /// All currently open reconciliation IDs across `chain_ask` and prose questions.
    static func openIds(
        handoffs: [ChainHandoff],
        proseQuestions: [String: AppModel.ProseQuestion]
    ) -> Set<String> {
        var ids = Set(handoffs.map(\.id))
        for (sessionId, pq) in proseQuestions {
            ids.insert(proseId(sessionId: sessionId, at: pq.at))
        }
        return ids
    }
}

/// Editable draft, lock state and last error for one in-place map question.
struct AgentMapQuestionDraft: Equatable, Sendable {
    var text: String = ""
    var selectedOption: Int? = nil
    var sending: Bool = false
    var error: String? = nil
    var saveNote = false

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSend: Bool {
        !sending && !trimmedText.isEmpty
    }
}

/// Pure state store for in-place map question drafts and ID-based reconciliation.
struct AgentMapQuestionStore: Equatable, Sendable {
    private(set) var drafts: [String: AgentMapQuestionDraft] = [:]
    /// Question IDs whose send succeeded, hidden until the live model drops them.
    private(set) var answered: Set<String> = []

    func draft(for id: String) -> AgentMapQuestionDraft {
        drafts[id] ?? AgentMapQuestionDraft()
    }

    func isAnswered(_ id: String) -> Bool {
        answered.contains(id)
    }

    /// Selecting an option fills the editable draft and never auto-sends.
    /// Clicking the already-selected option while unmodified clears it.
    mutating func selectOption(_ index: Int, options: [String], for id: String) {
        guard options.indices.contains(index) else { return }
        var d = draft(for: id)
        guard !d.sending else { return }
        let option = options[index]
        if d.selectedOption == index && d.trimmedText == option {
            d.selectedOption = nil
            d.text = ""
        } else {
            d.selectedOption = index
            d.text = option
        }
        drafts[id] = d
    }

    /// Updates free-text draft while keeping the selected option chip in sync when verbatim.
    mutating func updateText(_ text: String, options: [String], for id: String) {
        var d = draft(for: id)
        guard !d.sending else { return }
        d.text = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        d.selectedOption = options.firstIndex(of: trimmed)
        drafts[id] = d
    }

    mutating func setSaveNote(_ on: Bool, for id: String) {
        var d = draft(for: id)
        d.saveNote = on
        drafts[id] = d
    }

    /// Locks the draft for an explicit send and returns the trimmed payload, or nil if empty/in flight.
    mutating func beginSend(for id: String) -> String? {
        var d = draft(for: id)
        let payload = d.trimmedText
        guard !d.sending, !payload.isEmpty else { return nil }
        d.sending = true
        d.error = nil
        drafts[id] = d
        return payload
    }

    /// Finishes an in-flight send: clears draft on success, or unlocks and preserves draft with the error
    /// on refusal (unless Telegram or another window already answered the question first).
    mutating func finishSend(for id: String, error: String?, stillOpen: Bool) {
        if let error {
            guard stillOpen else {
                drafts.removeValue(forKey: id)
                answered.remove(id)
                return
            }
            var d = draft(for: id)
            d.sending = false
            d.error = error
            drafts[id] = d
        } else {
            drafts.removeValue(forKey: id)
            if stillOpen { answered.insert(id) } else { answered.remove(id) }
        }
    }

    /// Drops drafts, errors and answered markers for any question no longer open.
    mutating func reconcile(openIds: Set<String>) {
        drafts = drafts.filter { openIds.contains($0.key) }
        answered = answered.intersection(openIds)
    }
}

/// In-place question card rendered beside a Needs you pebble on the Agents at work map.
struct AgentMapQuestionCard: View {
    @Environment(AppModel.self) private var model
    let session: MapSession
    let chain: String?
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    @Binding var store: AgentMapQuestionStore
    let openTerminal: () -> Void

    @State private var activeQuestionId: String?
    @FocusState private var draftFocused: Bool

    private var amber: Color { AgentMapStyle.color(.needsYou) }
    /// Fable v3: #2D2119 card, #FFE7D8 question body.
    static let cardFill = Color(red: 0.1765, green: 0.1294, blue: 0.0980)
    static let bodyText = Color(red: 1.0, green: 0.9059, blue: 0.8471)

    /// Clamps the card inside the map viewport below the top bar.
    static func offset(pebbleCenter: CGPoint, pebbleRadius: CGFloat, cardSize: CGSize, in mapSize: CGSize) -> CGPoint {
        let x = max(12, min(pebbleCenter.x + pebbleRadius + 14, max(12, mapSize.width - cardSize.width - 12)))
        let top = 60 + AgentMapLiveStrip.height
        // Stays above the bottom chrome (minimap, zoom pill, legend), which draws over the card.
        let bottom = mapSize.height - AgentMapView.bottomChromeHeight - 16
        let y = max(top, min(pebbleCenter.y - 40, max(top, bottom - cardSize.height)))
        return CGPoint(x: x, y: y)
    }

    var body: some View {
        let questions = AgentMapQuestion.resolve(
            for: session,
            handoffs: model.assistantQuestions,
            proseQuestions: model.proseQuestions
        )
        let visible = questions.filter { !store.isAnswered($0.id) }
        if !questions.isEmpty && visible.isEmpty {
            // Send succeeded; wait briefly for the daemon broadcast without flashing the terminal card.
            EmptyView()
        } else if let active = visible.first(where: { $0.id == activeQuestionId }) ?? visible.first {
            questionCardBody(active, all: visible)
        } else {
            terminalCardBody
        }
    }

    private func questionCardBody(_ question: AgentMapQuestion, all: [AgentMapQuestion]) -> some View {
        let draft = store.draft(for: question.id)
        let index = all.firstIndex(where: { $0.id == question.id }) ?? 0
        let scrollLimit = max(110, maxHeight - 190)

        return VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                title: "\(session.title) asks",
                subtitle: [chain, "waiting \(shortAge(question.askedAt))"].compactMap { $0 }.joined(separator: " · "),
                pager: all.count > 1 ? (index: index, count: all.count, all: all) : nil
            )

            ViewThatFits(in: .vertical) {
                questionContent(question, draft: draft)
                ScrollView {
                    questionContent(question, draft: draft)
                        .padding(.trailing, 4)
                }
                .frame(maxHeight: scrollLimit)
            }

            draftEditor(question, draft: draft)

            if let error = draft.error {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text(error)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.red.opacity(0.35)))
            }

            SaveNoteToggle(asker: question.sessionId, isOn: Binding(
                get: { store.draft(for: question.id).saveNote },
                set: { store.setSaveNote($0, for: question.id) }))
                .font(.system(size: 11)).foregroundStyle(AgentMapStyle.label)
                .disabled(draft.sending)

            Actions(open: openTerminal, ignore: { model.ignoreQuestion(question) }, sending: draft.sending) {
                Button { send(question) } label: {
                    HStack(spacing: 5) {
                        Text(draft.sending ? "Sending…" : "Send")
                        if draftFocused && !draft.sending {
                            Text("↵").font(.system(size: 10)).opacity(0.75)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(amber).foregroundStyle(AgentMapStyle.badgeInk)
                .controlSize(.regular)
                .keyboardShortcut(draftFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(!draft.canSend)
                .clickCursor()
            }
        }
        .padding(14)
        .frame(width: min(360, max(260, maxWidth)), alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Self.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(amber, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.title) asks a question")
    }

    struct Actions<Primary: View>: View {
        let open: (() -> Void)?
        let ignore: () -> Void
        var sending = false
        @ViewBuilder let primary: () -> Primary

        var body: some View {
            HStack(spacing: 12) {
                primary()
                Button("Ignore", action: ignore)
                    .disabled(sending)
                    .help("Ignore this question without replying")
                Spacer(minLength: 0)
                if let open {
                    Button(action: open) {
                        HStack(spacing: 5) {
                            Text("Open")
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }.help("Open session")
                }
            }
            .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary)
        }
    }

    private var terminalCardBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                title: "\(session.title) waits in its terminal",
                subtitle: chain ?? "Waiting for input",
                pager: nil
            )
            Text("Waiting for your answer in the terminal.")
                .font(.system(size: 12))
                .foregroundStyle(AgentMapStyle.label.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Ignore") { model.ignoreWaitingSession(session.id) }
                    .controlSize(.regular)
                    .help("Ignore this waiting prompt without sending input")
                    .clickCursor()
                Spacer(minLength: 4)
                Button("Open terminal", action: openTerminal)
                    .buttonStyle(.borderedProminent)
                    .tint(amber).foregroundStyle(AgentMapStyle.badgeInk)
                    .controlSize(.regular)
                    .clickCursor()
            }
        }
        .padding(14)
        .frame(width: min(320, max(260, maxWidth)), alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Self.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(amber, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.title) waits in its terminal")
    }

    private func cardHeader(
        title: String,
        subtitle: String,
        pager: (index: Int, count: Int, all: [AgentMapQuestion])?
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Canvas { ctx, sz in
                PebbleArt.draw(&ctx, status: session.status, provider: session.provider, at: CGPoint(x: sz.width / 2, y: sz.height / 2), diameter: 20)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(AgentMapStyle.label)
                    .fixedSize(horizontal: false, vertical: true)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(amber)
                        .lineLimit(1)
                }
            }
            if let pager {
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Button {
                        let prev = (pager.index + pager.count - 1) % pager.count
                        activeQuestionId = pager.all[prev].id
                    } label: {
                        Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .accessibilityLabel("Previous question")
                    Text("\(pager.index + 1)/\(pager.count)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.labelDim)
                    Button {
                        let next = (pager.index + 1) % pager.count
                        activeQuestionId = pager.all[next].id
                    } label: {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .accessibilityLabel("Next question")
                }
            }
        }
    }

    @ViewBuilder
    private func questionContent(_ question: AgentMapQuestion, draft: AgentMapQuestionDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.text)
                .font(.system(size: 12))
                .foregroundStyle(Self.bodyText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if question.blocked != nil || question.ticket != nil {
                blockedBanner(blocked: question.blocked, ticket: question.ticket)
            }

            if !question.options.isEmpty {
                optionPicker(question, draft: draft)
                    .disabled(draft.sending)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func blockedBanner(blocked: String?, ticket: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text("Blocked").fontWeight(.semibold)
            if let blocked, !blocked.isEmpty {
                Text("· \(blocked)").fixedSize(horizontal: false, vertical: true)
            }
            if let ticket, !ticket.isEmpty {
                Text("/")
                Button("\(ticket) ›") { _ = model.openTerminalRef(ticket) }
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .help("Open \(ticket)")
                    .clickCursor()
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(amber)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(amber.opacity(0.12)))
    }

    @ViewBuilder
    private func optionPicker(_ question: AgentMapQuestion, draft: AgentMapQuestionDraft) -> some View {
        let shortChips = question.notes.allSatisfy(\.isEmpty) && question.options.count <= 3 && question.options.allSatisfy { $0.count <= 20 }
        if shortChips {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(question.options.indices, id: \.self) { i in
                        optionChip(i, question: question, draft: draft)
                    }
                }
                optionRows(question, draft: draft)
            }
        } else {
            optionRows(question, draft: draft)
        }
    }

    private func optionRows(_ question: AgentMapQuestion, draft: AgentMapQuestionDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(question.options.indices, id: \.self) { i in
                let selected = draft.selectedOption == i
                Button {
                    store.selectOption(i, options: question.options, for: question.id)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 11))
                            .foregroundStyle(selected ? amber : AgentMapStyle.labelDim)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(question.options[i])
                                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(AgentMapStyle.label)
                            if question.notes.indices.contains(i), !question.notes[i].isEmpty {
                                Text(question.notes[i]).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        if i == question.recommended { recommendedBadge }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(selected ? amber.opacity(0.18) : Color.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(selected ? amber : Color.white.opacity(0.12))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .clickCursor()
                .accessibilityLabel("Option \(i + 1): \(question.options[i])\(i == question.recommended ? ", recommended" : "")")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func optionChip(_ index: Int, question: AgentMapQuestion, draft: AgentMapQuestionDraft) -> some View {
        let selected = draft.selectedOption == index
        return Button {
            store.selectOption(index, options: question.options, for: question.id)
        } label: {
            HStack(spacing: 5) {
                Text(question.options[index])
                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(AgentMapStyle.label)
                    .lineLimit(1)
                if index == question.recommended { recommendedBadge }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? amber.opacity(0.22) : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? amber : Color.white.opacity(0.14))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .clickCursor()
        .accessibilityLabel("Option \(index + 1): \(question.options[index])\(index == question.recommended ? ", recommended" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var recommendedBadge: some View {
        Text("RECOMMENDED")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(amber)
    }

    private func draftEditor(_ question: AgentMapQuestion, draft: AgentMapQuestionDraft) -> some View {
        let binding = Binding<String>(
            get: { store.draft(for: question.id).text },
            set: { store.updateText($0, options: question.options, for: question.id) }
        )
        let placeholder = question.options.isEmpty ? "Write your answer…" : "Edit or write your answer…"
        return TextField(placeholder, text: binding, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(AgentMapStyle.label)
            .lineLimit(2...5)
            .focused($draftFocused)
            .multilineSubmit { send(question) }
            .disabled(draft.sending)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(draftFocused ? amber.opacity(0.85) : Color.white.opacity(0.16))
            )
            .accessibilityLabel("Your answer for \(session.title)")
    }

    private func send(_ question: AgentMapQuestion) {
        guard let payload = store.beginSend(for: question.id) else { return }
        let saveNote = store.draft(for: question.id).saveNote
        Task {
            do {
                switch question.kind {
                case let .handoff(handoff):
                    try await model.answerQuestion(handoff, payload, saveNote: saveNote)
                case let .prose(sessionId, _):
                    try await model.answerProseQuestion(sessionId, payload, saveNote: saveNote)
                }
                let stillOpen = AgentMapQuestion.openIds(
                    handoffs: model.assistantQuestions,
                    proseQuestions: model.proseQuestions
                ).contains(question.id)
                store.finishSend(for: question.id, error: nil, stillOpen: stillOpen)
            } catch {
                let stillOpen = AgentMapQuestion.openIds(
                    handoffs: model.assistantQuestions,
                    proseQuestions: model.proseQuestions
                ).contains(question.id)
                store.finishSend(for: question.id, error: error.localizedDescription, stillOpen: stillOpen)
            }
        }
    }
}
