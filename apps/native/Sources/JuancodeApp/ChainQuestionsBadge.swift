import AppKit
import SwiftUI
import JuancodeClient
import JuancodeCore
import MarkdownUI
import UniformTypeIdentifiers

enum ChainQuestionsScope {
    case toolbar
    case chain(String)
    /// Everything Needs you lists as a question: chain_ask handoffs and prose questions.
    case needsYou
}

/// One entry the window shows: a chain_ask handoff (one question, maybe with options), or
/// the questions a session's last reply asked in prose (juancode-245v), answered by
/// sending into that session. Each of `asks` gets its own card (juancode-gy6c).
struct QuestionItem: Identifiable {
    enum Source { case handoff(ChainHandoff), prose, terminal(TerminalPrompt) }
    var id: String
    var sessionId: String?
    var chainSlug: String?
    var asks: [String]
    /// The whole reply a prose question came from: the assistant's report.
    var context: String?
    var options: [String]
    /// The option the asker marked "(recommended)", if any.
    var recommended: Int?
    var askedAt: Int
    var source: Source
    /// What the asker said stays blocked (chain_ask's `Blocked:` line), shown apart.
    var blocked: String?
    /// A prose question's parsed context and options, aligned with `asks`.
    var details: [ProseQuestions.Question] = []

    init(_ handoff: ChainHandoff) {
        id = handoff.id; sessionId = handoff.source.sessionId; chainSlug = handoff.chainSlug
        let options = handoff.questionOptions
        self.options = options
        // The option lines become buttons; keep only the ask itself as text.
        let lines = handoff.questionText.split(separator: "\n", omittingEmptySubsequences: false)
        let blockedLine = lines.last { $0.hasPrefix("Blocked: ") }
        blocked = blockedLine.map { String($0.dropFirst("Blocked: ".count)) }
        let ask = lines.filter { line in
            guard line != blockedLine else { return false }
            let line = line.trimmingCharacters(in: .whitespaces)
            return !options.indices.contains { line.hasPrefix("\($0 + 1). \(options[$0])") }
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        asks = [ask.isEmpty ? handoff.questionText : ask]
        recommended = options.indices.first { handoff.summary.contains("\($0 + 1). \(options[$0]) (recommended)") }
        askedAt = handoff.createdAt; source = .handoff(handoff)
    }

    init(sessionId: String, _ question: AppModel.ProseQuestion) {
        id = "prose:" + sessionId; self.sessionId = sessionId
        asks = question.questions; context = question.reply; options = []
        askedAt = question.at; source = .prose
        details = question.details.count == asks.count ? question.details : []
    }

    /// A waiting session's terminal dialog (juancode-zilf). The id changes with the
    /// prompt, so a choice made for one never carries over to the next.
    init(sessionId: String, prompt: TerminalPrompt, askedAt: Int) {
        let q = prompt.question
        id = "s:\(sessionId):" + NeedsYouDismissals.proseSignature(questions: [q.body] + q.options.map(\.label))
        self.sessionId = sessionId
        asks = [q.text]; details = [q]; options = []
        self.askedAt = askedAt; source = .terminal(prompt)
    }

    /// Picked, not typed: a dialog takes a key, so there is no note to send.
    var takesNote: Bool { if case .terminal = source { false } else { true } }

    private func detail(_ index: Int) -> ProseQuestions.Question? {
        details.indices.contains(index) ? details[index] : nil
    }

    /// Ask `index` with its context, and each option's description.
    func number(at index: Int) -> Int { detail(index)?.number ?? index + 1 }
    func combine(_ answers: [String]) -> String {
        ProseQuestions.combine(answers, numbers: asks.indices.map(number))
    }
    func body(at index: Int) -> String { detail(index)?.body ?? asks[index] }
    func notes(at index: Int) -> [String] { detail(index)?.options.map(\.detail) ?? [] }
    func recommended(at index: Int) -> Int? { detail(index)?.recommended ?? recommended }

    /// The buttons for ask `index`: the asker's options, or Yes/No for a yes/no prose question.
    func options(at index: Int) -> [String] {
        if let parsed = detail(index)?.options, !parsed.isEmpty { return parsed.map(\.label) }
        guard options.isEmpty, case .prose = source, asks.indices.contains(index) else { return options }
        return ProseQuestions.yesNoOptions(asks[index])
    }

    /// The queue row's one line: the first ask's first line.
    var summary: String {
        let first = asks.first.map { String($0.prefix { $0 != "\n" }) } ?? ""
        return asks.count > 1 ? "\(asks.count) questions · " + first : first
    }
}

struct ChainQuestionsBadge: View {
    @Environment(AppModel.self) private var model

    private func open() {
        LocalAnalytics.track("toolbar.questions")
        model.questionsWindow.show(.toolbar, model: model)
    }

    var body: some View {
        let count = model.toolbarQuestions.count
        if count > 0 {
            Button(action: open) {
                HStack(spacing: 3) {
                    Image(systemName: "questionmark.bubble.fill")
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(.orange)
            .help("Review chain questions and reply")
            .accessibilityLabel(count == 1 ? "1 unanswered chain question" : "\(count) unanswered chain questions")
            .clickCursor()
        }
    }
}

/// Where Questions shows: docked as a full-height panel on the right of the main window,
/// so the asking session stays readable beside it, or popped out into its own floating
/// window with the queue listed down its side (juancode-gy6c). It opens the way it was
/// last left.
@MainActor @Observable
final class ChainQuestionsWindow: NSObject, NSWindowDelegate {
    private(set) var scope: ChainQuestionsScope = .toolbar
    /// The question shown; nil shows the first.
    var selection: String?
    private(set) var isDocked = false
    @ObservationIgnored private weak var host: NSWindow?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var panel: NSPanel?
    private static let poppedOutKey = "questions.poppedOut"

    var canDock: Bool { host != nil }

    func show(_ scope: ChainQuestionsScope, select: String? = nil, model: AppModel) {
        self.scope = scope
        selection = select
        self.model = model
        host = model.hostWindow ?? host
        if UserDefaults.standard.bool(forKey: Self.poppedOutKey) || host == nil { popOut() } else { dock() }
    }

    private func setDocked(_ docked: Bool) {
        guard isDocked != docked else { return }
        LayoutTransitionGate.shared.begin()
        isDocked = docked
    }

    func dock() {
        guard let host else { return }
        UserDefaults.standard.set(false, forKey: Self.poppedOutKey)
        panel?.close()
        setDocked(true)
        host.makeKeyAndOrderFront(nil)
    }

    func popOut() {
        guard let model else { return }
        UserDefaults.standard.set(true, forKey: Self.poppedOutKey)
        setDocked(false)
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
                                 styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Questions"
            window.collectionBehavior = .fullScreenAuxiliary
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: ChainQuestionsView().environment(model).opensLinksExternally())
            window.contentMinSize = NSSize(width: 420, height: 320)
            window.center()
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
    }

    func close() {
        setDocked(false)
        panel?.close()
    }

    func returnToSession() {
        let source = host
        close()
        source?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { panel = nil }
}

/// The Questions panel: docked in the main window (`docked`), or the popped-out window.
struct ChainQuestionsView: View {
    @Environment(AppModel.self) private var model
    var docked = false
    @State private var replies: [String: QuestionReply] = [:]
    @State private var width: CGFloat = 0

    private var questions: [QuestionItem] {
        switch model.questionsWindow.scope {
        case .toolbar: model.toolbarQuestions.map(QuestionItem.init)
        case .chain(let slug): model.openQuestions(in: slug).map(QuestionItem.init)
        case .needsYou:
            model.assistantQuestions.map(QuestionItem.init)
                + model.sessionProseQuestions.map { QuestionItem(sessionId: $0.session.id, $0.question) }
                + model.terminalPromptQuestions
        }
    }

    var body: some View {
        let questions = questions
        let window = model.questionsWindow
        let index = questions.firstIndex { $0.id == window.selection } ?? (questions.isEmpty ? nil : 0)
        // The queue list needs the popped-out window's width; narrow, it becomes a pager.
        let listsQueue = !docked && width >= 640
        VStack(spacing: 0) {
            topBar(questions, index: index, listsQueue: listsQueue)
            Divider()
            HStack(spacing: 0) {
                if listsQueue {
                    queueList(questions, selected: index.map { questions[$0].id })
                    Divider()
                }
                if let index {
                    let selected = questions[index]
                    ChainQuestionDetail(
                        question: selected,
                        reply: Binding(get: { replies[selected.id, default: QuestionReply()] },
                                       set: { replies[selected.id] = $0 }),
                        docked: docked,
                        onSkip: questions.count > 1 ? { window.selection = questions[(index + 1) % questions.count].id } : nil)
                    .id(selected.id)
                } else {
                    ContentUnavailableView("You're all caught up", systemImage: "checkmark.bubble")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .preferredColorScheme(model.themePreference.colorScheme)
    }

    private func topBar(_ questions: [QuestionItem], index: Int?, listsQueue: Bool) -> some View {
        let window = model.questionsWindow
        return HStack(spacing: 8) {
            if !listsQueue, let index, questions.count > 1 {
                Button { window.selection = questions[(index + questions.count - 1) % questions.count].id } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless).accessibilityLabel("Previous question").clickCursor()
                Text("\(index + 1) of \(questions.count)").font(.callout.weight(.semibold).monospacedDigit())
                Button { window.selection = questions[(index + 1) % questions.count].id } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.borderless).accessibilityLabel("Next question").clickCursor()
                Text("next: " + questions.indices.filter { $0 != index }.map { askerTitle(questions[$0]) }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            } else {
                Text("Questions").font(.headline)
                if !questions.isEmpty {
                    Text("\(questions.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                        .foregroundStyle(.black)
                }
            }
            Spacer(minLength: 0)
            if docked {
                Button { window.popOut() } label: { Image(systemName: "macwindow.on.rectangle") }
                    .buttonStyle(.borderless).help("Pop out into its own window")
                    .accessibilityLabel("Pop out").clickCursor()
                // No Esc here: in the main window Esc belongs to the terminal.
                Button { window.close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close Questions")
                    .accessibilityLabel("Close Questions").clickCursor()
            } else {
                Button("Dock") { window.dock() }
                    .disabled(!window.canDock)
                    .help("Dock Questions on the right of the main window")
                    .clickCursor()
                Button("Close") { window.close() }
                    .keyboardShortcut(.cancelAction)
                    .clickCursor()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func queueList(_ questions: [QuestionItem], selected: String?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("WAITING ON YOU")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.bottom, 4)
                ForEach(questions) { question in
                    let title = askerTitle(question)
                    Button { model.questionsWindow.selection = question.id } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).font(.callout.weight(.medium)).lineLimit(1)
                                Text(question.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(shortAge(question.askedAt)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(question.id == selected ? Color.accentColor.opacity(0.18) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title): \(question.summary)")
                    .accessibilityAddTraits(question.id == selected ? .isSelected : [])
                    .clickCursor()
                }
            }
            .padding(8)
        }
        .frame(width: 240)
        .background(Color.appPanel)
    }

    private func askerTitle(_ question: QuestionItem) -> String {
        model.sessions.first { $0.id == question.sessionId }?.title ?? "Session unavailable"
    }
}

/// One card's answer; the whole set is the draft, saved until it is sent.
private struct CardAnswer: Codable, Equatable {
    var choice: Int?
    var note = ""
    var isAnswered: Bool { choice != nil || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

private struct QuestionReply {
    var cards: [CardAnswer] = []
    /// The card being answered; the others fold to a line once answered.
    var active = 0
    var reportOpen = false
    var sending = false
    var failure: String?
    /// The `askedAt` of the question "save as a note" was checked for. A later prose question
    /// reuses the id, so a plain flag would carry over to it.
    var saveNoteFor: Int?
}

struct ProseReplySheet: View {
    let question: QuestionItem
    let openSession: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var reply = QuestionReply()

    var body: some View {
        VStack(spacing: 0) {
            ChainQuestionDetail(question: question, reply: $reply, reveal: { id in
                dismiss()
                openSession(id)
            })
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).padding(.bottom, 12)
        }
        .frame(width: 680, height: min(560, (NSScreen.main?.visibleFrame.height ?? 760) - 120))
        .onChange(of: question.sessionId.flatMap { model.proseQuestions[$0]?.at }, initial: true) { _, at in
            if at != question.askedAt { dismiss() }
        }
    }
}

private struct ChainQuestionDetail: View {
    @Environment(AppModel.self) private var model
    let question: QuestionItem
    @Binding var reply: QuestionReply
    var insidePanel = true
    var docked = false
    var onSkip: (() -> Void)?
    var reveal: ((String) -> Void)?

    private var asker: SessionMeta? {
        model.sessions.first { $0.id == question.sessionId }
    }

    private var answers: [String] {
        question.asks.indices.map { index in
            let card = index < reply.cards.count ? reply.cards[index] : CardAnswer()
            let options = question.options(at: index)
            let option = card.choice.flatMap { options.indices.contains($0) ? options[$0] : nil }
            return ProseQuestions.answer(option: option, note: card.note)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if insidePanel {
                ScrollView { cards }
                    .frame(maxHeight: .infinity)
            } else {
                cards
            }
            Divider()
            sendBar
        }
        // The draft outlives a relaunch until it is sent.
        .onAppear(perform: loadDraft)
        .onChange(of: reply.cards) { _, cards in
            if !cards.contains(where: \.isAnswered) { UserDefaults.standard.removeObject(forKey: draftKey) }
            else if let data = try? JSONEncoder().encode(cards) { UserDefaults.standard.set(data, forKey: draftKey) }
        }
    }

    private var draftKey: String { "questions.draft." + question.id }

    private func loadDraft() {
        guard reply.cards.count != question.asks.count else { return }
        let saved = UserDefaults.standard.data(forKey: draftKey)
            .flatMap { try? JSONDecoder().decode([CardAnswer].self, from: $0) }
        reply.cards = saved?.count == question.asks.count ? saved! : Array(repeating: CardAnswer(), count: question.asks.count)
    }

    private var header: some View {
        let asker = asker
        let count = question.asks.count
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Label(asker?.title ?? "Session unavailable", systemImage: "terminal")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(2)
                let chain = question.chainSlug.flatMap { model.chains[$0] }
                let asked = Date(timeIntervalSince1970: Double(question.askedAt) / 1000)
                HStack(spacing: 4) {
                    // juancode-hd99.4: the chain is a way back to it, not plain text.
                    if let chain {
                        Button { model.openChain(slug: chain.slug) } label: {
                            Text(chain.name + " ›").foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Open the \(chain.name) chain; this question stays open here")
                        .clickCursor()
                        Text("·")
                    }
                    if let role = askerRole { Text(role.capitalized); Text("·") }
                    Text("asked \(asked, style: .relative) ago\(count > 1 ? " · \(count) questions" : "")")
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if question.blocked != nil || handoffTicket != nil { blockedLine }
            }
            Spacer()
            if let asker {
                Button("Open session") { openSession(asker.id) }
                    .controlSize(.small)
                    .clickCursor()
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(.background)
    }

    private var askerRole: String? {
        guard let slug = question.chainSlug, let id = question.sessionId else { return nil }
        return model.chains[slug]?.members.first { $0.kind == .session && $0.ref == id }?.role
    }

    private var handoffTicket: String? {
        if case let .handoff(h) = question.source { return h.beadsIssue }
        return nil
    }

    /// "Blocked · <what> / <ticket ›>", as recorded on the question.
    private var blockedLine: some View {
        HStack(spacing: 6) {
            Text("Blocked").fontWeight(.semibold)
            if let blocked = question.blocked { Text("· " + blocked).lineLimit(2) }
            if let ticket = handoffTicket {
                Text("/")
                Button(ticket + " ›") { _ = model.openTerminalRef(ticket) }
                    .buttonStyle(.plain).fontWeight(.semibold)
                    .help("Open \(ticket)")
                    .clickCursor()
            }
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        .padding(.top, 3)
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(question.asks.indices, id: \.self) { index in
                if index < reply.cards.count {
                    QuestionCard(
                        number: question.asks.count > 1 ? question.number(at: index) : nil,
                        ask: question.body(at: index),
                        options: question.options(at: index),
                        notes: question.notes(at: index),
                        recommended: question.recommended(at: index),
                        answer: $reply.cards[index],
                        folded: reply.cards[index].isAnswered && (index != reply.active || reply.reportOpen),
                        rows: docked || question.options(at: index).contains { $0.count > 40 }
                            || question.notes(at: index).contains { !$0.isEmpty },
                        noteOnly: question.options(at: index).isEmpty,
                        takesNote: question.takesNote,
                        send: send,
                        activate: {
                            if reply.active != index || reply.reportOpen { reply.active = index; reply.reportOpen = false }
                        })
                    .disabled(reply.sending)
                }
            }
            if let report = question.context {
                ReportFold(report: report, open: $reply.reportOpen)
            }
        }
        .padding(14)
    }

    private var sendBar: some View {
        let answers = answers
        let answered = answers.filter { !$0.isEmpty }.count
        let combined = question.combine(answers)
        let several = question.asks.count > 1
        return VStack(alignment: .leading, spacing: 6) {
            if let failure = reply.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if question.takesNote {
                SaveNoteToggle(asker: question.sessionId, isOn: Binding(
                    get: { reply.saveNoteFor == question.askedAt },
                    set: { reply.saveNoteFor = $0 ? question.askedAt : nil }))
                    .font(.caption)
                    .disabled(reply.sending)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            HStack(spacing: 10) {
                Group {
                    if docked || combined.isEmpty {
                        if several { Text("\(answered) of \(question.asks.count) answered") }
                        else if let name = asker?.title { Text("Reply goes to \(name) only.") }
                    } else {
                        Text("Sends as one reply: “\(combined.replacingOccurrences(of: "\n", with: " "))”")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if let onSkip {
                    Button("Skip", action: onSkip)
                        .buttonStyle(.borderless)
                        .help("Leave this one for later and show the next")
                        .clickCursor()
                }
                Button("Ignore", action: ignore)
                    .buttonStyle(.borderless)
                    .disabled(reply.sending)
                    .help("Ignore this question without replying")
                    .clickCursor()
                Button(action: send) {
                    HStack(spacing: 6) {
                        Text(reply.sending ? "Sending…" : several ? "Send \(answered) \(answered == 1 ? "answer" : "answers")"
                             : asker.map { "Reply to \($0.title)" } ?? "Send reply")
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.borderedProminent)
                // Several cards share a page outside the panel, so only the panel binds it.
                .keyboardShortcut(insidePanel ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(reply.sending || answered == 0)
                .clickCursor()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let slug = question.chainSlug, let chain = model.chains[slug] {
                ChainSteerActions(chain: chain).padding(.horizontal, 18).padding(.bottom, 10)
            }
        }
    }

    private func openSession(_ id: String) {
        if let reveal { reveal(id); return }
        let member = ChainMemberRef(kind: .session, ref: id)
        // Docked, the session opens beside the panel; popped out, the window steps aside.
        if insidePanel && !docked { model.questionsWindow.returnToSession() }
        model.showingBrief = false
        if let slug = question.chainSlug, model.chains[slug]?.contains(member) == true {
            if model.chainView?.slug == slug {
                model.selectChainMember(member)
            } else {
                model.openChain(slug: slug, member: member)
            }
        } else if model.isOracleSession(id) {
            model.openAssistantChat?(id)
        } else {
            model.selectSidebarSession(id)
        }
    }

    private func ignore() {
        UserDefaults.standard.removeObject(forKey: draftKey)
        model.ignoreQuestion(question)
    }

    private func send() {
        let answer = question.combine(answers)
        guard !reply.sending, !answer.isEmpty else { return }
        let saveNote = reply.saveNoteFor == question.askedAt
        reply.sending = true
        reply.failure = nil
        Task {
            defer { reply.sending = false }
            do {
                switch question.source {
                case let .handoff(handoff): try await model.answerQuestion(handoff, answer, saveNote: saveNote)
                case .prose: if let id = question.sessionId { try await model.answerProseQuestion(id, answer, saveNote: saveNote) }
                case let .terminal(prompt):
                    if let id = question.sessionId, let choice = reply.cards.first?.choice {
                        try await model.answerTerminalPrompt(id, prompt, option: choice)
                    }
                }
                reply.cards = Array(repeating: CardAnswer(), count: question.asks.count)
                reply.saveNoteFor = nil
            } catch {
                reply.failure = error.localizedDescription
            }
        }
    }
}

/// One question and its own answer: option buttons (or radio rows) and a note that can
/// carry an image path. Answered and not being worked on, it folds to one line.
private struct QuestionCard: View {
    let number: Int?
    let ask: String
    let options: [String]
    let notes: [String]
    let recommended: Int?
    @Binding var answer: CardAnswer
    let folded: Bool
    let rows: Bool
    let noteOnly: Bool
    var takesNote = true
    let send: () -> Void
    let activate: () -> Void
    @State private var showAll = false
    @FocusState private var noting: Bool

    /// The ask's first sentence, shown bold and in full; the rest is clamped.
    private var parts: (lead: String, rest: String) {
        let text = ask.trimmingCharacters(in: .whitespacesAndNewlines)
        var end = text.endIndex
        if let newline = text.firstIndex(of: "\n") { end = newline }
        if let stop = text.range(of: #"[.?!](\s)"#, options: .regularExpression), stop.lowerBound < end {
            end = text.index(after: stop.lowerBound)
        }
        return (String(text[..<end]), text[end...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        let parts = parts
        let answered = answer.isAnswered
        Group {
            if folded {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(inline(parts.lead)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(foldedAnswer).lineLimit(1)
                    Button("Change", action: activate).buttonStyle(.link).clickCursor()
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if answered {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if let number {
                            Text("\(number)").font(.caption.weight(.semibold).monospacedDigit())
                                .frame(width: 18, height: 18).background(.quaternary, in: Circle())
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(inline(parts.lead)).font(.body.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            if !parts.rest.isEmpty {
                                Text(inline(parts.rest)).foregroundStyle(.secondary)
                                    .lineLimit(showAll ? nil : 4)
                                    .fixedSize(horizontal: false, vertical: true)
                                // shortcut: guesses overflow from length, not measured layout.
                                if parts.rest.count > 280 || parts.rest.filter({ $0 == "\n" }).count > 3 {
                                    Button(showAll ? "Show less" : "Show all") { showAll.toggle() }
                                        .buttonStyle(.link).font(.caption).clickCursor()
                                }
                            }
                        }
                        .textSelection(.enabled)
                    }
                    if !options.isEmpty {
                        if rows {
                            optionRows
                        } else {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 6) { ForEach(options.indices, id: \.self, content: chip) }
                                optionRows
                            }
                        }
                    }
                    if takesNote { noteField }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, folded ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appPanel.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(answered ? Color.green.opacity(0.55) : Color.secondary.opacity(0.25)))
        .onChange(of: noting) { _, focused in if focused { activate() } }
    }

    private var foldedAnswer: String {
        let option = answer.choice.flatMap { options.indices.contains($0) ? options[$0] : nil }
        return ProseQuestions.answer(option: option, note: answer.note).replacingOccurrences(of: "\n", with: " ")
    }

    private var optionRows: some View {
        VStack(spacing: 6) { ForEach(options.indices, id: \.self, content: row) }
    }

    private func pick(_ index: Int) {
        answer.choice = answer.choice == index ? nil : index
        activate()
    }

    private func chip(_ index: Int) -> some View {
        let chosen = answer.choice == index
        return Button { pick(index) } label: {
            HStack(spacing: 6) {
                Text(options[index]).lineLimit(1)
                if index == recommended { recommendedTag }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(chosen ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chosen ? Color.accentColor : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Option \(index + 1): \(options[index])")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .clickCursor()
    }

    private func row(_ index: Int) -> some View {
        let chosen = answer.choice == index
        return Button { pick(index) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(chosen ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(options[index]).fixedSize(horizontal: false, vertical: true)
                    if notes.indices.contains(index), !notes[index].isEmpty {
                        Text(notes[index]).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if index == recommended { recommendedTag }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chosen ? Color.accentColor : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Option \(index + 1): \(options[index])")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .clickCursor()
    }

    private var recommendedTag: some View {
        Text("RECOMMENDED").font(.system(size: 9, weight: .bold)).foregroundStyle(.orange)
    }

    private var noteField: some View {
        let label = noteOnly ? "Your answer" : "Add a note (optional)"
        return HStack(alignment: .top, spacing: 6) {
            // Return sends the whole set from whichever card's note is focused.
            TextField(label, text: $answer.note, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(noteOnly ? 2...8 : 1...6)
                .focused($noting)
                .multilineSubmit(send)
                .accessibilityLabel(number.map { "\(label), question \($0)" } ?? label)
            Button(action: attachImage) { Image(systemName: "photo.badge.plus") }
                .buttonStyle(.borderless)
                .help("Attach an image: its path goes into the note, and the agent opens it")
                .accessibilityLabel("Attach an image")
                .clickCursor()
        }
        .padding(8)
        .background(Color.appPanel, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(noting ? Color.accentColor : Color.secondary.opacity(0.3)))
    }

    private func attachImage() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map { shellQuote($0.path) }.joined(separator: " ")
        answer.note = answer.note.isEmpty ? paths : answer.note + " " + paths
        activate()
    }

    private func inline(_ markdown: String) -> AttributedString {
        (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(markdown)
    }
}

/// The assistant's whole reply, folded to "What the assistant did" and its first line.
private struct ReportFold: View {
    let report: String
    @Binding var open: Bool

    private var summary: String {
        let line = report.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("```") } ?? ""
        let plain = (try? AttributedString(markdown: line)).map { String($0.characters) } ?? line
        return plain.trimmingCharacters(in: CharacterSet(charactersIn: "#>-* "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { open.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("What the assistant did").font(.callout.weight(.semibold))
                        if !open { Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer(minLength: 8)
                    Text(open ? "Hide report" : "Show report").font(.caption).foregroundStyle(Color.accentColor)
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "Hide the assistant's report" : "Show the assistant's report")
            .clickCursor()
            if open {
                Divider()
                Markdown(report)
                    .markdownTheme(.assistantChat)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color.appPanel.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
    }
}

/// juancode-hd99.5: steering a chain apart from answering its question. Message
/// orchestrator types into the one live lead now; Save note only records a human note.
/// Neither touches the question, its draft or the chain's summary.
private struct ChainSteerActions: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @State private var composing: Kind?
    @State private var draft = ["message": "", "note": ""]
    @State private var sending = false
    @State private var failure: String?
    @State private var done: String?

    enum Kind: String, Identifiable { case message, note; var id: String { rawValue } }

    /// The one live orchestrator; nil when there is none or more than one.
    private var lead: SessionMeta? {
        let leads = chain.members.filter { $0.kind == .session && $0.role == "orchestrator" && model.isLive($0.ref) }
        guard leads.count == 1 else { return nil }
        return model.sessions.first { $0.id == leads[0].ref }
    }

    private var leadReason: String {
        let count = chain.members.filter { $0.kind == .session && $0.role == "orchestrator" && model.isLive($0.ref) }.count
        return count == 0 ? "No live orchestrator in \(chain.name)" : "\(count) live orchestrators in \(chain.name); open the one you mean"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Other actions").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Message orchestrator…") { open(.message) }
                .disabled(lead == nil)
                .help(lead.map { "Type a message into \($0.title) now" } ?? leadReason)
                .popover(item: Binding(get: { composing == .message ? .message : nil }, set: { composing = $0 })) { composer($0) }
            Button("Save note without sending…") { open(.note) }
                .help("Add a note to \(chain.name)'s log; no session is woken")
                .popover(item: Binding(get: { composing == .note ? .note : nil }, set: { composing = $0 })) { composer($0) }
            if let done { Text(done).font(.caption).foregroundStyle(.secondary) }
        }
        .controlSize(.small)
    }

    private func open(_ kind: Kind) {
        failure = nil
        done = nil
        composing = kind
    }

    private func composer(_ kind: Kind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(kind == .message ? "To \(lead?.title ?? "the orchestrator") · \(chain.name)" : "Note in \(chain.name) · not sent to anyone")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TextField(kind == .message ? "Message" : "Note", text: Binding(
                get: { draft[kind.rawValue, default: ""] }, set: { draft[kind.rawValue] = $0 }), axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
                .multilineSubmit { submit(kind) }
                .frame(width: 320)
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { composing = nil }.keyboardShortcut(.cancelAction)
                Button(sending ? "Sending…" : kind == .message ? "Send to orchestrator" : "Save note") { submit(kind) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(sending || draft[kind.rawValue, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || (kind == .message && lead == nil))
            }
        }
        .padding(12)
    }

    private func submit(_ kind: Kind) {
        let text = draft[kind.rawValue, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        failure = nil
        if kind == .note {
            do {
                _ = try ChainNotes.append(chainId: chain.id, text: text)
                draft[kind.rawValue] = ""
                composing = nil
                done = "Note saved"
            } catch {
                failure = "The note was not saved: \(error.localizedDescription)"
            }
            return
        }
        guard let lead else { failure = leadReason; return }
        sending = true
        Task {
            defer { sending = false }
            do {
                if let reason = await model.replyBlocker(lead.id) { throw AppModel.ReplyBlocked(message: reason) }
                _ = try await model.core.queueMessageConfirmed(lead.id, text: text)
                draft[kind.rawValue] = ""
                composing = nil
                done = "Sent to \(lead.title)"
            } catch {
                failure = "Not delivered to \(lead.title): \(error.localizedDescription). Your message is kept."
            }
        }
    }
}
