import SwiftUI
import JuancodeCore

// The notes modal (designs/chain-notes-modal.fig): browse a chain's notes, remove one with
// an undo, and chat about one with its writer or whoever took over from them. The file and
// the removal format are ChainNotes'; who a chat goes to is ChainNoteTarget's.

struct NotesModalTarget: Identifiable, Equatable {
    /// One modal, so retargeting it does not present a second sheet.
    let id = "notes"
    var chainSlug: String
    var noteId: String?
    var adding = false
}

/// The last removal, kept on the model so closing the modal does not lose the undo.
struct NoteRemoval: Equatable {
    static let window: TimeInterval = 8
    var chainId: String
    var note: ChainNote
    var writer: String
    var until: Date
}

extension AppModel {
    func noteSession(_ id: String) -> SessionMeta? {
        sessions.first { $0.id == id } ?? core.session(id)
    }

    /// "You", the writer's current title, or the name the note kept.
    func noteWriter(_ note: ChainNote) -> String {
        if note.byYou { return "You" }
        if let title = noteSession(note.author)?.title, !title.isEmpty { return title }
        return note.authorName ?? String(note.author.prefix(8))
    }

    func noteTarget(_ note: ChainNote, chain: Chain) -> ChainNoteTarget {
        ChainNoteTarget.resolve(note, chain: chain, session: noteSession, successor: handoffSuccessor(of:))
    }

    /// Writers past the sidebar's load limit, and through them their successors.
    func loadNoteSessions(_ notes: [ChainNote], chain: Chain) {
        let before = sessions.count
        ensureLoaded(Set(notes.map(\.author) + chain.members.filter { $0.kind == .session }.map(\.ref)))
        if sessions.count != before { scheduleRefresh() }
    }

    /// Known ticket ids in agent text gain their title and become links that open the
    /// ticket in Beads; unknown ids stay as written.
    func linkedNoteText(_ raw: String) -> AttributedString {
        let titles = knownTicketTitles
        let text = TerminalRefLink.titled(raw, titles: titles)
        var out = AttributedString(text)
        for span in TerminalRefLink.ticketSpans(in: text, ticketIds: Array(titles.keys)) {
            guard let lo = AttributedString.Index(span.range.lowerBound, within: out),
                  let hi = AttributedString.Index(span.range.upperBound, within: out),
                  let url = URL(string: "juancode-ticket://\(span.id)") else { continue }
            out[lo..<hi].link = url
        }
        return out
    }

    /// Send into `id` now when it is idle; wait for the turn to end when it is busy. A sleeping
    /// or ended session is resumed first, and the queue holds the text until its CLI is up.
    /// Throws when the message did not get in.
    func sendAboutNote(_ id: String, text: String) async throws {
        let wasLive = isLive(id)
        if let reason = await replyBlocker(id) { throw ReplyBlocked(message: reason) }
        if wasLive, let live = liveSession(id), (activity(id) ?? live.activity) != .busy {
            let outcome = await withCheckedContinuation { c in live.submit(text) { c.resume(returning: $0) } }
            switch outcome {
            case .delivered: return
            case let .rejected(reason), let .aborted(reason): throw ReplyBlocked(message: "Not sent: \(reason)")
            }
        }
        _ = try await core.queueMessageConfirmed(id, text: text)
        liveSession(id)?.kickQueue()
    }

    /// Nobody is left to ask: a new session in the chain opens with the note and the question.
    func askAboutNoteInNewSession(_ chain: Chain, text: String) async throws -> String {
        let project = chainProject(chain.slug)
        let choice = NewSessionChoice.load(project: project)
        let block = chainPromptBlock(name: chain.name, parent: nil, brief: chain.brief)
        guard let session = await create(
            provider: choice.provider, cwd: project, skipPermissions: true,
            isolateWorktree: folderGitState(project)?.git != false && worktreeDefault(forProject: project),
            initialInput: block + "\n\n" + text, model: choice.models[choice.provider.rawValue],
            chain: chain.slug)
        else {
            let reason = errorMessage ?? "The session could not be started."
            errorMessage = nil
            throw ReplyBlocked(message: reason)
        }
        return session.id
    }
}

enum NoteStyle {
    static let handoff = Color(.sRGB, red: 0xAB / 255, green: 0x9D / 255, blue: 0xF2 / 255, opacity: 1)

    static func kind(_ note: ChainNote) -> (label: String, icon: String, color: Color) {
        switch note.kind {
        case "summary": ("Headline", "flag", WorkspaceTheme.accent)
        case "handoff": ("Handoff", "arrow.left.arrow.right", handoff)
        case "context": ("Context", "doc.text", WorkspaceTheme.secondary)
        default: ("Note", "doc.text", WorkspaceTheme.secondary)
        }
    }

    static func date(_ note: ChainNote) -> Date { Date(timeIntervalSince1970: TimeInterval(note.at) / 1000) }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        return f
    }
    private static let dayFormat = formatter("d MMM")
    private static let timeFormat = formatter("HH:mm")

    static func day(_ note: ChainNote) -> String { dayFormat.string(from: date(note)) }
    static func time(_ note: ChainNote) -> String { timeFormat.string(from: date(note)) }
    static func stamp(_ note: ChainNote) -> String { "\(day(note)) \(time(note))" }

    /// One paragraph for a row. A leading "ticket-id (what it is)" drops the id: the words say more.
    static func preview(_ note: ChainNote) -> String {
        let flat = note.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.replacing(/^[a-z][a-z0-9]*-[a-z0-9.]+ (?=\()/, with: "")
    }

    /// What the session receives: the note it is about, then the question.
    static func message(_ question: String, about note: ChainNote, writer: String, chain: Chain) -> String {
        let quoted = note.text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }.joined(separator: "\n")
        let files = (note.attachments ?? []).map { "- \($0.kind) \($0.ref)" }.joined(separator: "\n")
        return "About this \(kind(note).label.lowercased()) in the chain \"\(chain.name)\" "
            + "(\(stamp(note)), by \(note.byYou ? "me" : writer)):\n\n\(quoted)\n\n"
            + (files.isEmpty ? "" : "Attached to it:\n\(files)\n\n") + question
    }
}

/// "Add a note or request ↩ Add", under the list and in the empty state.
private struct AddNoteField: View {
    let chain: Chain
    let focusOnAppear: Bool
    let added: (ChainNote) -> Void
    @State private var draft = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("Add a note or request", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...4).focused($focused).multilineSubmit(add)
                Button(action: add) { Label("Add", systemImage: "return") }
                    .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.secondary).disabled(isEmpty)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .font(WorkspaceTheme.Typography.label)
            .workspaceField(isFocused: focused)
            if let error { Text(error).font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.error) }
        }
        .onAppear { if focusOnAppear { focused = true } }
    }

    private func add() {
        guard !isEmpty else { return }
        do {
            let note = try ChainNotes.append(chainId: chain.id, text: draft)
            draft = ""
            error = nil
            added(note)
        } catch {
            self.error = "Could not save the note. Notes are at most \(ChainNotes.maxChars) characters."
        }
    }
}

struct NotesModal: View {
    @Environment(AppModel.self) private var model
    let target: NotesModalTarget

    private enum Filter: String, CaseIterable {
        case all = "All", notes = "Notes", handoffs = "Handoffs", headlines = "Headlines"

        func includes(_ note: ChainNote) -> Bool {
            switch self {
            case .all: true
            case .notes: note.kind != "handoff" && !note.isSummary
            case .handoffs: note.kind == "handoff"
            case .headlines: note.isSummary
            }
        }
    }

    @State private var slug: String
    /// Newest first.
    @State private var notes: [ChainNote] = []
    @State private var loadedChain: String?
    @State private var filter: Filter = .all
    @State private var query = ""
    @State private var selected: String?
    @State private var composing: Bool
    /// Unsent questions by note id, so looking at another note does not lose one.
    @State private var drafts: [String: String]
    @State private var sending = false
    @State private var error: String?
    @FocusState private var searchFocused: Bool
    @FocusState private var messageFocused: Bool

    /// `draft` opens the composer on the target note.
    init(target: NotesModalTarget, draft: String? = nil) {
        self.target = target
        _slug = State(initialValue: target.chainSlug)
        _selected = State(initialValue: target.noteId)
        _composing = State(initialValue: draft != nil)
        _drafts = State(initialValue: target.noteId.flatMap { id in draft.map { [id: $0] } } ?? [:])
    }

    private var size: CGSize {
        let window = model.hostWindow?.frame.size ?? CGSize(width: 1440, height: 900)
        return CGSize(width: min(1080, max(760, window.width - 80)), height: min(700, max(480, window.height - 80)))
    }

    /// The headline card stands for every headline in the plain list.
    private var showsHeadlineCard: Bool { filter == .all && query.isEmpty }

    private var visible: [ChainNote] {
        notes.filter { note in
            guard filter.includes(note), !(showsHeadlineCard && note.isSummary) else { return false }
            return query.isEmpty || note.text.localizedCaseInsensitiveContains(query)
                || model.noteWriter(note).localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let chain = model.chains[slug]
        VStack(spacing: 0) {
            header(chain)
            rule
            filters
            rule
            if let chain {
                if notes.isEmpty, loadedChain == chain.id {
                    empty(chain)
                } else {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            list
                            rule
                            AddNoteField(chain: chain, focusOnAppear: target.adding, added: added).padding(12)
                        }
                        .frame(width: size.width * 400 / 1080)
                        Rectangle().fill(WorkspaceTheme.border).frame(width: 1)
                        detail(chain)
                    }
                }
            } else {
                Text("This chain is gone.").foregroundStyle(WorkspaceTheme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: size.width, height: size.height)
        .font(WorkspaceTheme.Typography.label)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "juancode-ticket" else { return NSWorkspace.shared.open(url) ? .handled : .discarded }
            return openTicket(url.host ?? "") ? .handled : .discarded
        })
        // Agents write through the sidecar; a cheap re-read is enough to follow them.
        .task(id: slug) {
            while !Task.isCancelled {
                reload()
                await Nap.duration(.seconds(2))
            }
        }
    }

    private var rule: some View { Rectangle().fill(WorkspaceTheme.border).frame(height: 1) }

    // MARK: Header

    private func header(_ chain: Chain?) -> some View {
        HStack(spacing: 20) {
            Text("Notes").font(WorkspaceTheme.Typography.heading)
            Menu {
                ForEach(model.chains.active) { chainItem($0) }
                let closed = model.chains.chains.filter { !$0.isActive }
                if !closed.isEmpty {
                    Menu("Closed chains") { ForEach(closed) { chainItem($0) } }
                }
            } label: {
                HStack {
                    Text(chain?.name ?? "Choose a chain").lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down").foregroundStyle(WorkspaceTheme.secondary)
                }
                .frame(width: 276)
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(WorkspaceButtonStyle(role: .secondary))
            .fixedSize().accessibilityLabel("Chain")
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.secondary)
                TextField("Search notes", text: $query).textFieldStyle(.plain).focused($searchFocused)
            }
            .padding(.horizontal, 9).frame(width: 230, height: 28)
            .font(WorkspaceTheme.Typography.label)
            .workspaceField(isFocused: searchFocused)
            WorkspaceIconButton(label: "Close notes", systemImage: "xmark") { model.notesModal = nil }
                .keyboardShortcut(composing ? nil : KeyboardShortcut.cancelAction)
        }
        .padding(.leading, 20).padding(.trailing, 18).frame(height: 55)
    }

    private func chainItem(_ chain: Chain) -> some View {
        Button(chain.name) {
            guard slug != chain.slug else { return }
            notes = []
            loadedChain = nil
            selected = nil
            filter = .all
            stopComposing()
            slug = chain.slug
        }
    }

    private var filters: some View {
        HStack(spacing: 6) {
            ForEach(notes.isEmpty ? [.all] : Filter.allCases, id: \.self) { item in
                Button("\(item.rawValue)  \(notes.filter(item.includes).count)") { filter = item }
                    .buttonStyle(WorkspaceButtonStyle(role: filter == item ? .selected : .secondary))
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
            }
            Spacer()
            if !notes.isEmpty {
                Text("Newest first").font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.secondary)
            }
        }
        .padding(.leading, 16).padding(.trailing, 28).frame(height: 43)
    }

    // MARK: List

    private var list: some View {
        let rows = visible
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                if showsHeadlineCard, let headline = notes.first(where: \.isSummary) {
                    headlineCard(headline).padding(.horizontal, 12).padding(.top, 8)
                }
                if rows.isEmpty, !showsHeadlineCard {
                    Text(query.isEmpty ? "None in this chain" : "No matching notes")
                        .foregroundStyle(WorkspaceTheme.secondary).padding(16)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, note in
                    if index == 0 || NoteStyle.day(rows[index - 1]) != NoteStyle.day(note) {
                        Text(NoteStyle.day(note)).font(WorkspaceTheme.Typography.caption.weight(.semibold))
                            .foregroundStyle(WorkspaceTheme.secondary)
                            .padding(.horizontal, 16).padding(.top, 11).padding(.bottom, 5)
                    }
                    row(note)
                }
            }
            .padding(.bottom, 8)
        }
        .frame(maxHeight: .infinity)
    }

    private func headlineCard(_ note: ChainNote) -> some View {
        let earlier = notes.filter(\.isSummary).count - 1
        return VStack(alignment: .leading, spacing: 6) {
            Button { select(note) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: "flag").foregroundStyle(WorkspaceTheme.accent)
                        Text("Headline").fontWeight(.semibold).foregroundStyle(WorkspaceTheme.accent)
                        Text(model.noteWriter(note)).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(NoteStyle.time(note))
                    }
                    .font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.secondary)
                    Text(note.text).fontWeight(.medium).lineLimit(2).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            if earlier > 0 {
                Button { filter = .headlines } label: {
                    HStack(spacing: 6) {
                        Text("\(earlier) earlier headline\(earlier == 1 ? "" : "s")")
                        Image(systemName: "chevron.right")
                    }
                    .font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.secondary)
                    .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(selected == note.id ? WorkspaceTheme.selection : WorkspaceTheme.field,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.border).allowsHitTesting(false) }
    }

    private func row(_ note: ChainNote) -> some View {
        let kind = NoteStyle.kind(note), active = selected == note.id
        return Button { select(note) } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: kind.icon).foregroundStyle(kind.color).frame(width: 16)
                    .accessibilityLabel(kind.label)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(model.noteWriter(note)).fontWeight(.semibold).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(NoteStyle.time(note)).font(WorkspaceTheme.Typography.caption)
                            .foregroundStyle(WorkspaceTheme.secondary)
                    }
                    Text(NoteStyle.preview(note)).foregroundStyle(WorkspaceTheme.secondary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .padding(.leading, 16).padding(.trailing, 20).padding(.top, 9)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
            .background(active ? WorkspaceTheme.selection : .clear)
            .overlay(alignment: .leading) {
                if active { Rectangle().fill(WorkspaceTheme.accent).frame(width: 3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func empty(_ chain: Chain) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text").font(.system(size: 14)).foregroundStyle(WorkspaceTheme.secondary)
            Text("No notes yet").font(.system(size: 15, weight: .semibold))
            Text("Requests you add here, and notes your agents post, stay with the chain.")
                .foregroundStyle(WorkspaceTheme.secondary)
            AddNoteField(chain: chain, focusOnAppear: true, added: added).frame(width: 480).padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Removing the only note still leaves its undo.
        .overlay(alignment: .bottom) { undoToast(chain).padding(18) }
    }

    // MARK: Detail

    private func detail(_ chain: Chain) -> some View {
        VStack(spacing: 0) {
            if let note = notes.first(where: { $0.id == selected }) {
                let kind = NoteStyle.kind(note)
                HStack(spacing: 6) {
                    Image(systemName: kind.icon).foregroundStyle(kind.color).frame(width: 16)
                    Text(kind.label).fontWeight(.semibold).foregroundStyle(kind.color)
                    Text(NoteStyle.stamp(note)).foregroundStyle(WorkspaceTheme.secondary)
                    Spacer()
                    if !composing, let error {
                        Text(error).font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.error)
                            .lineLimit(2)
                    }
                    Button("Remove") { remove(note, chain: chain) }
                        .buttonStyle(WorkspaceButtonStyle(role: .secondary)).disabled(sending)
                        .help("Hide this note from you and the agents")
                }
                .padding(.leading, 24).padding(.trailing, 15).padding(.top, 10)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.noteWriter(note)).font(.system(size: 16, weight: .semibold))
                        Text(model.linkedNoteText(note.text)).font(WorkspaceTheme.Typography.body).lineSpacing(4)
                            .tint(WorkspaceTheme.accent).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 24).padding(.trailing, 34).padding(.vertical, 10)
                }
                .id(note.id)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .bottom) { undoToast(chain).padding(18) }
                if let attachments = note.attachments, !attachments.isEmpty { chips(attachments, note: note) }
                rule
                Group {
                    if composing { composer(note, chain: chain) } else { writer(note, chain: chain) }
                }
                .padding(.leading, 24).padding(.trailing, 23)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.field)
            } else {
                Text("Choose a note").foregroundStyle(WorkspaceTheme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { undoToast(chain).padding(18) }
            }
        }
    }

    private func chips(_ attachments: [ChainNoteAttachment], note: ChainNote) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { item in
                    let file = item.kind == "file" || item.kind == "image"
                    let icon = switch item.kind {
                    case "image": "photo"
                    case "ticket": "ticket"
                    case "pr": "arrow.triangle.pull"
                    case "url": "link"
                    default: "doc"
                    }
                    Button { open(item, note: note) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: icon).foregroundStyle(WorkspaceTheme.accent)
                            Text(file ? (item.ref as NSString).lastPathComponent : item.ref)
                                .fontWeight(.regular).lineLimit(1)
                        }
                    }
                    .buttonStyle(WorkspaceButtonStyle(role: .secondary)).help(item.ref)
                }
            }
            .padding(.horizontal, 24)
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder private func undoToast(_ chain: Chain) -> some View {
        if let removal = model.noteRemoval, removal.chainId == chain.id {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = Int(removal.until.timeIntervalSince(context.date).rounded(.up))
                HStack(spacing: 10) {
                    Image(systemName: "trash").foregroundStyle(WorkspaceTheme.secondary)
                    Text("Note by \(removal.writer) removed").fontWeight(.semibold).lineLimit(1)
                    Text("\(max(0, left)) s").foregroundStyle(WorkspaceTheme.secondary).monospacedDigit()
                    Spacer(minLength: 8)
                    Button("Undo") { undo(removal) }.buttonStyle(WorkspaceButtonStyle(role: .selected))
                }
            }
            .padding(.leading, 16).padding(.trailing, 10).frame(maxWidth: 480).frame(height: 46)
            .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspaceTheme.border).allowsHitTesting(false) }
            .task(id: removal) {
                await Nap.ms(max(0, Int(removal.until.timeIntervalSinceNow * 1000)))
                if !Task.isCancelled, model.noteRemoval == removal { model.noteRemoval = nil }
            }
        }
    }

    // MARK: Who to ask

    private func providerName(_ session: SessionMeta) -> String { Providers.spec(for: session.provider).label }

    private func state(_ id: String) -> (label: String, chat: String, to: String) {
        guard model.isLive(id) else {
            return ("ended, conversation saved", "Chat resumes it where it stopped.", "will resume")
        }
        return switch model.activity(id) {
        case .busy: ("working now", "Your message waits for its turn to end.", "working now")
        case .waitingInput: ("waiting at a terminal prompt", "Answer that prompt first.", "waiting at a prompt")
        default: ("idle", "It gets your message right away.", "idle")
        }
    }

    private func caption(_ text: String, color: Color = WorkspaceTheme.secondary) -> some View {
        Text(text).font(WorkspaceTheme.Typography.caption.weight(.semibold)).foregroundStyle(color)
    }

    private func person(_ session: SessionMeta?, name: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            icon(session).frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(WorkspaceTheme.Typography.body.weight(.semibold)).lineLimit(1)
                Text(detail).foregroundStyle(WorkspaceTheme.secondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
        }
    }

    @ViewBuilder private func icon(_ session: SessionMeta?) -> some View {
        if let session {
            ProviderIcon(provider: session.provider, size: 14, tint: WorkspaceTheme.secondary)
        } else {
            Image(systemName: "terminal").foregroundStyle(WorkspaceTheme.secondary)
        }
    }

    private func chatButton(_ title: String) -> some View {
        Button(title) {
            composing = true
            error = nil
            messageFocused = true
        }
        .buttonStyle(WorkspaceButtonStyle(role: .primary)).fixedSize()
    }

    private func writer(_ note: ChainNote, chain: Chain) -> some View {
        let to = model.noteTarget(note, chain: chain)
        let session = to.sessionId.flatMap(model.noteSession)
        let author = note.byYou ? nil : model.noteSession(note.author)
        let name = model.noteWriter(note)
        return VStack(alignment: .leading, spacing: 6) {
            caption("WRITTEN BY")
            switch to {
            case let .writer(id):
                HStack {
                    person(session, name: name,
                           detail: "\(session.map(providerName) ?? "Session") · \(state(id).label). \(state(id).chat)")
                    chatButton("Chat with writer")
                }
            case let .successor(id):
                HStack {
                    person(author, name: name, detail: author.map { "\(providerName($0)) · handed over" } ?? "Session deleted")
                    if author != nil {
                        Button { reveal(note.author) } label: {
                            HStack(spacing: 8) {
                                Text("Open original").fontWeight(.semibold)
                                Image(systemName: "chevron.right")
                            }
                            .foregroundStyle(WorkspaceTheme.accent).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).padding(.trailing, 12)
                    }
                }
                Rectangle().fill(WorkspaceTheme.border).frame(width: 1, height: 14).padding(.leading, 7)
                caption("HANDED OVER TO", color: WorkspaceTheme.accent)
                HStack {
                    person(session, name: session?.title ?? "",
                           detail: "\(session.map(providerName) ?? "Session") · \(state(id).label). It has the handover note.")
                    chatButton("Chat with successor")
                }
            case let .orchestrator(id):
                HStack {
                    person(session, name: "You wrote this",
                           detail: "Goes to the chain’s orchestrator, \(session?.title ?? ""): \(state(id).label).")
                    chatButton("Ask orchestrator")
                }
            case let .newestMember(id):
                HStack {
                    person(session, name: "You wrote this",
                           detail: "No orchestrator here, so it goes to the newest session, \(session?.title ?? ""): \(state(id).label).")
                    chatButton("Ask newest session")
                }
            case .newSession:
                HStack {
                    person(nil, name: note.byYou ? "You wrote this" : name,
                           detail: (note.byYou ? "This chain has no session left. " : "Session deleted, so it can’t be reopened. ")
                               + "A new session in this chain starts with this note and its attachments.")
                    chatButton("Ask in new session")
                }
            }
        }
        .padding(.top, 14).padding(.bottom, 16)
    }

    private func composer(_ note: ChainNote, chain: Chain) -> some View {
        let to = model.noteTarget(note, chain: chain)
        let session = to.sessionId.flatMap(model.noteSession)
        let kind = NoteStyle.kind(note)
        let draft = Binding(get: { drafts[note.id, default: ""] }, set: { drafts[note.id] = $0 })
        let project = (model.chainProject(chain.slug) as NSString).lastPathComponent
        return VStack(alignment: .leading, spacing: 9) {
            caption("CHAT ABOUT THIS NOTE", color: WorkspaceTheme.accent)
            HStack(spacing: 6) {
                Text("To").foregroundStyle(WorkspaceTheme.secondary)
                icon(session)
                Text(session?.title ?? "New session").fontWeight(.semibold).lineLimit(1)
                Text("· \(to.sessionId.map { state($0).to } ?? "starts in \(project), in this chain")")
                    .foregroundStyle(WorkspaceTheme.secondary)
            }
            HStack(spacing: 7) {
                Image(systemName: kind.icon)
                Text("Goes with it: \(kind.label), \(NoteStyle.stamp(note)), “\(note.text.split(whereSeparator: \.isWhitespace).joined(separator: " "))”")
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .font(WorkspaceTheme.Typography.caption).foregroundStyle(WorkspaceTheme.secondary)
            .padding(.horizontal, 9).frame(height: 28)
            .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
            TextField("Ask about this note", text: draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(3...6).focused($messageFocused)
                .multilineSubmit { send(note, chain: chain) }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .font(WorkspaceTheme.Typography.body)
                .workspaceField(isFocused: messageFocused)
                .disabled(sending)
            HStack(spacing: 8) {
                Text(error ?? "If the session is busy, it waits for the turn to end.")
                    .font(WorkspaceTheme.Typography.caption)
                    .foregroundStyle(error == nil ? WorkspaceTheme.secondary : WorkspaceTheme.error)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Cancel") { stopComposing() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(WorkspaceButtonStyle(role: .secondary)).disabled(sending)
                Button(sending ? "Sending…" : "Send, open session") { send(note, chain: chain) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(WorkspaceButtonStyle(role: .primary))
                    .disabled(sending || draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.top, 14).padding(.bottom, 12)
        .onAppear {
            messageFocused = true
            if to == .newSession { model.loadFolderGitState(model.chainProject(chain.slug)) }
        }
    }

    // MARK: Actions

    private func reload() {
        guard let chain = model.chains[slug] else { return }
        let next = Array(ChainNotes.read(chainId: chain.id).reversed())
        let first = loadedChain != chain.id
        if first || next != notes {
            notes = next
            loadedChain = chain.id
            model.loadNoteSessions(next, chain: chain)
        }
        if !next.contains(where: { $0.id == selected }), !composing {
            selected = (next.first { !$0.isSummary } ?? next.first)?.id
        }
    }

    private func select(_ note: ChainNote) {
        guard !sending, selected != note.id else { return }
        selected = note.id
        stopComposing()
    }

    private func stopComposing() {
        composing = false
        error = nil
    }

    private func added(_ note: ChainNote) {
        reload()
        select(note)
    }

    private func remove(_ note: ChainNote, chain: Chain) {
        let rows = visible
        do {
            try ChainNotes.setRemoved(true, note: note, chainId: chain.id)
        } catch {
            self.error = "The note was not removed: \(error.localizedDescription)"
            return
        }
        stopComposing()
        model.noteRemoval = NoteRemoval(chainId: chain.id, note: note, writer: model.noteWriter(note),
                                        until: Date().addingTimeInterval(NoteRemoval.window))
        // The next note down takes its place.
        let left = rows.filter { $0.id != note.id }
        if let index = rows.firstIndex(where: { $0.id == note.id }), !left.isEmpty {
            selected = left[min(index, left.count - 1)].id
        }
        reload()
    }

    private func undo(_ removal: NoteRemoval) {
        do {
            try ChainNotes.setRemoved(false, note: removal.note, chainId: removal.chainId)
            model.noteRemoval = nil
            reload()
            select(removal.note)
        } catch {
            // Keep the offer open: the note is still only hidden.
            model.noteRemoval?.until = Date().addingTimeInterval(NoteRemoval.window)
            self.error = "The note was not brought back: \(error.localizedDescription)"
        }
    }

    private func send(_ note: ChainNote, chain: Chain) {
        let question = drafts[note.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !sending else { return }
        let to = model.noteTarget(note, chain: chain)
        let text = NoteStyle.message(question, about: note, writer: model.noteWriter(note), chain: chain)
        sending = true
        error = nil
        Task {
            defer { sending = false }
            do {
                let id: String
                if let existing = to.sessionId {
                    try await model.sendAboutNote(existing, text: text)
                    id = existing
                } else {
                    id = try await model.askAboutNoteInNewSession(chain, text: text)
                }
                drafts[note.id] = nil
                reveal(id)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func reveal(_ id: String) {
        model.notesModal = nil
        model.revealSession(id)
    }

    private func openTicket(_ id: String) -> Bool {
        guard model.openTerminalRef(id) else { return false }
        model.notesModal = nil
        return true
    }

    private func open(_ item: ChainNoteAttachment, note: ChainNote) {
        let opened: Bool
        switch item.kind {
        case "file", "image":
            let base = model.noteSession(note.author).map { URL(fileURLWithPath: $0.effectiveCwd) }
            let url = URL(fileURLWithPath: (item.ref as NSString).expandingTildeInPath, relativeTo: base)
            opened = FileManager.default.fileExists(atPath: url.path) && NSWorkspace.shared.open(url)
        case "ticket":
            opened = openTicket(item.ref)
        default:
            opened = URL(string: item.ref).map { $0.scheme?.hasPrefix("http") == true && NSWorkspace.shared.open($0) } ?? false
        }
        error = opened ? nil : "Could not open \(item.ref)."
    }
}
