import MarkdownUI
import SwiftUI
import JuancodeCore
import JuancodeClient

// The design chat beside the frame (juancode-r9e3.7, designs/design-chat.fig): the owner's
// pinned messages to the session working on the doc, its replies and its live edits. The
// log lives in the sidecar (`apps/oracle-mcp/src/design-chat.ts`); drafts too, so they
// survive a relaunch and never reach the .fig before Send.

/// The owner's unsent message on one doc: pins dropped on frames plus free text.
struct DesignDraft: Equatable {
    var id: String?
    var text = ""
    var pins: [DesignChatPin] = []
    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pins.isEmpty }
}

extension AppModel {
    /// Explicit recipients stay separate from the original author attribution.
    func designSessionId(_ path: String) -> String? {
        let origin = designs.recipients[path] ?? designs.doc(path)?.recipientId ?? designs.doc(path)?.sessionId
        return DesignChatRecipient.resolve(origin: origin) { self.handoffSuccessor(of: $0) }
    }

    func designChatTarget(_ path: String) -> (any LiveSession)? {
        guard let id = designSessionId(path), let session = liveSession(id), session.isRunning else { return nil }
        return session
    }

}

extension DesignsStore {
    func loadChat(_ path: String) async {
        do {
            let entries: [DesignChatEntry] = try await get(DesignRoutes.chat(base, path: path))
            chats[path] = entries
            // Only a load error clears on a good load: a send error must outlive the reloads
            // an agent's edits trigger, or Send looks like it did nothing.
            if chatErrors[path]?.hasPrefix("Chat unavailable") == true { chatErrors[path] = nil }
            // A local draft being typed wins over the stored copy.
            if drafts[path] == nil, let d = entries.last(where: { $0.kind == "owner" && $0.state == "draft" }) {
                drafts[path] = DesignDraft(id: d.id, text: d.text, pins: d.pins)
            }
        } catch {
            if !Task.isCancelled { chatErrors[path] = "Chat unavailable: \(error.localizedDescription)" }
        }
    }

    /// Changes the draft and saves it to the sidecar shortly after the last change.
    func editDraft(_ path: String, _ change: (inout DesignDraft) -> Void) {
        var d = drafts[path] ?? DesignDraft()
        change(&d)
        drafts[path] = d
        draftSaves[path]?.cancel()
        draftSaves[path] = Task {
            await Nap.duration(.milliseconds(500))
            if !Task.isCancelled { _ = try? await saveDraft(path) }
        }
    }

    /// Saves the draft now; its id, which Send needs.
    @discardableResult
    func saveDraft(_ path: String, to: String? = nil) async throws -> String {
        let d = drafts[path] ?? DesignDraft()
        var body: [String: Any] = [
            "path": path, "text": d.text,
            "pins": d.pins.map { p -> [String: Any] in
                var pin: [String: Any] = ["key": p.key, "frameId": p.frameId, "text": p.text,
                                          "region": ["x": p.region.x, "y": p.region.y,
                                                     "width": p.region.width, "height": p.region.height]]
                pin["commentId"] = p.commentId
                // Only a pin made from a selection has its own; the sidecar finds the rest.
                if !p.nodeIds.isEmpty { pin["nodeIds"] = p.nodeIds }
                return pin
            },
        ]
        body["id"] = d.id
        body["to"] = to
        let saved = try JSONDecoder().decode(DesignChatEntry.self, from: try await post(DesignRoutes.chatAction(base, "draft"), body))
        if drafts[path] != nil { drafts[path]?.id = saved.id }
        return saved.id
    }

    /// Sends the draft as one turn to `session`: the sidecar makes its pins comments and
    /// returns the prompt, the pty gets it, and the outcome is reported back.
    func sendDraft(_ path: String, to session: any LiveSession) async {
        guard session.isRunning else {
            chatErrors[path] = "Not sent: recipient is stopped."
            return
        }
        draftSaves[path]?.cancel()
        chatErrors[path] = nil
        do {
            let id = try await saveDraft(path, to: session.id)
            let sent = try JSONDecoder().decode(DesignChatSent.self, from: try await post(
                DesignRoutes.chatAction(base, "send"), ["path": path, "draftId": id, "to": session.id]))
            drafts[path] = DesignDraft()
            await deliver(path, sent, to: session)
        } catch {
            chatErrors[path] = "Not sent: \(error.localizedDescription)"
        }
    }

    /// Sends a sent message's same prompt again: no new comments.
    func retry(_ path: String, _ entry: DesignChatEntry, to session: any LiveSession) async {
        chatErrors[path] = nil
        do {
            let sent = try JSONDecoder().decode(DesignChatSent.self, from: try await post(
                DesignRoutes.chatAction(base, "send"), ["path": path, "draftId": entry.id, "to": session.id]))
            await deliver(path, sent, to: session)
        } catch {
            chatErrors[path] = "Not sent: \(error.localizedDescription)"
        }
    }

    private func deliver(_ path: String, _ sent: DesignChatSent, to session: any LiveSession) async {
        guard sent.entry.to == session.id else {
            chatErrors[path] = "Not sent: recipient changed. Reload the chat before retrying."
            return
        }
        let outcome = await withCheckedContinuation { c in session.submit(sent.prompt) { c.resume(returning: $0) } }
        var body: [String: Any] = ["path": path, "turn": sent.entry.turn ?? 0, "ok": true]
        switch outcome {
        case .delivered: break
        case .rejected(let reason), .aborted(let reason): body["ok"] = false; body["reason"] = reason
        }
        do { try await post(DesignRoutes.chatAction(base, "delivery"), body) } catch {
            chatErrors[path] = "Delivery not recorded: \(error.localizedDescription)"
        }
        await loadChat(path)
    }
}

/// A pin's marker, on the canvas and in the chat: dashed while a draft, accent while open,
/// dimmed with a check once addressed, amber with "?" while the agent asks.
struct DesignPinBadge: View {
    let number: Int
    let state: String
    var selected = false
    var quote = false

    var body: some View {
        let fill: Color = switch state {
        case "addressed": .gray.opacity(0.6)
        case "question": .orange
        case "draft": .clear
        default: WorkspaceTheme.accent
        }
        Text(quote ? "↩\(number)" : "\(number)")
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(state == "draft" ? WorkspaceTheme.accent : .white)
            .frame(minWidth: 18, minHeight: 18)
            .background(Circle().fill(fill))
            .overlay {
                if state == "draft" {
                    Circle().stroke(WorkspaceTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                } else {
                    Circle().stroke(.white, lineWidth: 1.5)
                }
            }
            .overlay { if selected { Circle().stroke(WorkspaceTheme.accent, lineWidth: 2).padding(-4) } }
            .overlay(alignment: .topTrailing) {
                if state == "addressed" {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 9)).foregroundStyle(WorkspaceTheme.ready)
                        .background(Circle().fill(WorkspaceTheme.panel)).offset(x: 5, y: -5)
                } else if state == "question" {
                    Image(systemName: "questionmark.circle.fill").font(.system(size: 9)).foregroundStyle(.orange)
                        .background(Circle().fill(WorkspaceTheme.panel)).offset(x: 5, y: -5)
                }
            }
            .accessibilityLabel("Pin \(number), \(state)")
    }
}

/// A pin as the canvas and the chat both address it: `id` is "<message id>|<key>", or
/// "draft|<key>" for the draft's.
struct DesignPinRef: Identifiable {
    var id: String
    var entryId: String?
    var number: Int
    var pin: DesignChatPin
    var state: String
}

enum DesignChatPins {
    /// Every sent pin by its comment id, numbered within its message.
    static func sent(_ entries: [DesignChatEntry]) -> [String: DesignPinRef] {
        var out: [String: DesignPinRef] = [:]
        for e in entries where e.kind == "owner" && e.state != "draft" {
            for (i, p) in e.pins.enumerated() where p.quote != true {
                if let c = p.commentId {
                    out[c] = DesignPinRef(id: e.id + "|" + p.key, entryId: e.id, number: i + 1, pin: p, state: p.state ?? "open")
                }
            }
        }
        return out
    }

    /// What the canvas marks on `frame`: the draft's pins, the latest turn's, and any older
    /// pin still open or asked about.
    /// `selected` is drawn whatever its state, so a pin clicked in the chat shows where it is.
    static func onCanvas(_ entries: [DesignChatEntry], draft: DesignDraft?, frame: String, selected: String? = nil) -> [DesignPinRef] {
        let latest = entries.last { $0.kind == "owner" && $0.state != "draft" }?.id
        var out: [DesignPinRef] = []
        for e in entries where e.kind == "owner" && e.state != "draft" {
            for (i, p) in e.pins.enumerated() where p.frameId == frame && p.quote != true {
                let state = p.state ?? "open"
                if e.id == latest || state != "addressed" || selected == e.id + "|" + p.key {
                    out.append(DesignPinRef(id: e.id + "|" + p.key, entryId: e.id, number: i + 1, pin: p, state: state))
                }
            }
        }
        for (i, p) in (draft?.pins ?? []).enumerated() where p.frameId == frame && p.commentId == nil {
            out.append(DesignPinRef(id: "draft|" + p.key, entryId: nil, number: i + 1, pin: p, state: "draft"))
        }
        return out
    }
}

struct DesignChatPanel: View {
    @Environment(AppModel.self) private var model
    let shown: ShownDesignFrame
    @Binding var selected: String?
    /// The agents map's Designs tab (juancode-l4im.56, frame 'Designs open'): the owner's turn
    /// as a bubble, pins as chips with their state, a plain message box. Elsewhere unchanged.
    var mapStyle = false
    @Binding var showingComments: Bool
    let threads: DesignThreads
    @State private var linking: String?
    @State private var pickingHandoff = false
    @FocusState private var focus: String?

    private var store: DesignsStore { model.designs }
    private var path: String { shown.path }
    /// An architecture topic's chat: messages only, no pins or comment threads.
    private var architecture: Bool { path.hasSuffix(".c4") }
    private var noun: String { architecture ? "diagram" : "design" }
    private var entries: [DesignChatEntry] { store.chats[path] ?? [] }
    private var draft: DesignDraft { store.drafts[path] ?? DesignDraft() }
    private var refs: [String: DesignPinRef] { DesignChatPins.sent(entries) }

    /// The resolved design recipient, including stopped sessions.
    private var docSession: SessionMeta? {
        model.designSessionId(path).flatMap { id in model.sessions.first { $0.id == id } }
    }
    private var target: (any LiveSession)? { model.designChatTarget(path) }
    /// Who the To menu offers: the design's session, then the project's other running ones.
    private var candidates: [SessionMeta] {
        let running = { (id: String) in model.liveSession(id)?.isRunning == true }
        let own = docSession.map { [$0] }?.filter { running($0.id) } ?? []
        return own + model.liveSessions(inProject: shown.project).filter { s in running(s.id) && !own.contains { $0.id == s.id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mapStyle, let session = docSession {
                HStack {
                    Text(architecture ? "ARCHITECTURE CHAT" : "DESIGN CHAT").fontWeight(.semibold)
                    Text("with \(session.title)").lineLimit(1)
                }.font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 10)
            }
            HStack(spacing: 6) {
                WorkspaceButton(role: showingComments ? .quiet : .selected, action: { showingComments = false }) { Text("Chat") }
                if !architecture {
                    WorkspaceButton(role: showingComments ? .selected : .quiet, action: { showingComments = true }) { Text("Comments") }
                }
                if let id = store.selectedComment, let pin = refs[id] {
                    Text("Pin #\(pin.number) \(pin.state)").font(.caption).foregroundStyle(WorkspaceTheme.accent)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 10).frame(height: 46)
            Divider()
            if showingComments {
                DesignCommentsPanel(shown: shown, selected: $selected, threads: threads).id(path)
            } else if let session = target {
                if !mapStyle {
                    header(session.meta)
                    Divider()
                }
                messages(session.meta)
                composer(session.meta).padding(10)
            } else {
                linkSession
            }
        }
        .tint(WorkspaceTheme.accent)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel)
        .task(id: path + "|" + (model.designSessionId(path) ?? "")) {
            await store.loadChat(path)
            if let id = model.designSessionId(path) { _ = await model.reactivate(id) }
        }
    }

    // MARK: Header

    private func status(_ id: String) -> (String, Color) {
        switch model.activity(id) {
        case .busy?: ("Busy", WorkspaceTheme.inProgress)
        case .waitingInput?: ("Needs you", .orange)
        default: ("Idle", .secondary)
        }
    }

    private func header(_ s: SessionMeta) -> some View {
        let (label, color) = status(s.id)
        let editing = store.editing[path].flatMap { e in e.sessionId == s.id ? e : nil }
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "terminal").font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    Text(s.provider.rawValue.capitalized).foregroundStyle(.secondary)
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(editing.map { "\(label) · editing \(frameLabel($0))" } ?? label).foregroundStyle(color)
                }
                .font(.system(size: 10.5)).lineLimit(1)
            }
            Spacer(minLength: 0)
            // Selecting it leaves the viewer (any navigation does), landing on the session.
            Button("Open session") { model.selectSidebarSession(s.id) }
                .buttonStyle(.link).font(.system(size: 10.5)).clickCursor()
                .help("Open the session this chat talks to")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private func frameLabel(_ e: DesignEvent) -> String {
        e.frames.first.flatMap { store.frameName(path, $0) } ?? "the doc"
    }

    // MARK: Link a session

    private var linkSession: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Link a session").font(.system(size: 13, weight: .semibold))
            Text(architecture ? "Choose who gets your messages. Their replies will appear here."
                              : "Choose who gets your messages and pins. Their replies and edits will appear here.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("RUNNING SESSIONS").font(.system(size: 10, weight: .semibold)).kerning(0.6).foregroundStyle(.secondary)
            if candidates.isEmpty {
                Text("No running session in this project.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(candidates, id: \.id) { s in
                Button { linking = s.id } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                            Text("\(s.provider.rawValue.capitalized) · \(status(s.id).0)")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if linking == s.id { Image(systemName: "checkmark").foregroundStyle(WorkspaceTheme.accent) }
                    }
                    .padding(8).contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 6).fill(linking == s.id ? WorkspaceTheme.selection : .clear))
                }
                .buttonStyle(.plain).clickCursor()
                .accessibilityAddTraits(linking == s.id ? .isSelected : [])
            }
            Menu("New session for this \(noun)") {
                ForEach(ProviderId.allCases, id: \.self) { provider in
                    Button(provider.rawValue) { startSession(provider: provider) }
                }
            }
                .buttonStyle(.borderless).font(.system(size: 11.5)).clickCursor()
                .help("Start a session in this project and link it to this \(noun)")
            if let id = linking, let s = candidates.first(where: { $0.id == id }) {
                Button { Task { await store.link(path, to: s.id) } } label: {
                    Text("Link \(s.title)").lineLimit(1).frame(maxWidth: .infinity)
                }
                .buttonStyle(WorkspaceButtonStyle(role: .primary)).controlSize(.large)
            }
            Text("Author session unavailable or could not be resumed. Choose a recipient or create a session explicitly.").font(.caption).foregroundStyle(.secondary)
            if let error = store.chatErrors[path] {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    /// An explicit provider choice creates a recipient without changing the author.
    private func startSession(provider: ProviderId) {
        let project = shown.project, path = path
        Task {
            if let s = await model.create(provider: provider, cwd: project, skipPermissions: true,
                                          isolateWorktree: model.worktreeDefault(forProject: project)) {
                await store.link(path, to: s.id)
            }
        }
    }

    // MARK: Messages

    private func messages(_ s: SessionMeta) -> some View {
        let shownEntries = entries.filter { $0.kind != "owner" || $0.state != "draft" }
        let picked = selected?.split(separator: "|").first.map(String.init)
        let pin = shownEntries.firstIndex { $0.id == picked }
        let sent = shownEntries.last { $0.kind == "owner" }?.id
        return Conversation(count: shownEntries.count, sent: sent, pin: pin, picked: picked) { $hidden in
            handoffArrival(s)
            if hidden > 0 {
                Button { hidden = 0 } label: { Label("Earlier messages", systemImage: "chevron.right") }
                    .buttonStyle(.borderless).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            if shownEntries.isEmpty {
                Text(architecture ? "Your message goes to \(s.title)."
                                      : "Click the frame to drop a pin, or drag to mark a region. Pins and your message go to \(s.title) as one turn.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(shownEntries.dropFirst(hidden)) { e in entry(e, s).id(e.id) }
            if let note = silentNote(s) {
                HStack(spacing: 4) {
                    Text(note).foregroundStyle(.secondary)
                    Button("Open session") { model.selectSidebarSession(s.id) }.buttonStyle(.link).clickCursor()
                }
                .font(.system(size: 10.5))
            } else if let turn = pendingTurn(s) {
                workingRow(turn, s).id("working")
            } else if store.editing[path]?.sessionId == s.id {
                HStack(spacing: 6) {
                    Circle().fill(WorkspaceTheme.inProgress).frame(width: 6, height: 6)
                    Text("\(s.title) is editing…").foregroundStyle(WorkspaceTheme.inProgress)
                }
                .font(.system(size: 11)).id("editing")
            }
            if let error = store.chatErrors[path] {
                Text(error).font(.system(size: 10.5)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(path + "|" + s.id)
    }

    private struct Conversation<Rows: View>: View {
        let count: Int
        let sent: String?
        let pin: Int?
        let picked: String?
        @ViewBuilder let rows: (Binding<Int>) -> Rows
        @State private var hidden: Int?
        @State private var previous: Layout?

        private struct Layout: Equatable {
            let height: CGFloat
            let viewport: CGFloat
            let atEnd: Bool
        }

        var body: some View {
            // Keep the first visible row stable when new messages arrive.
            let limit = max(0, count - 20)
            let start = min(hidden ?? limit, limit)
            let offset = (pin ?? start) < start ? 0 : start
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        rows(Binding(get: { offset }, set: { hidden = $0 }))
                    }
                    .padding(10)
                    .id("conversation")
                    .onGeometryChange(for: Layout.self) { geo in
                        let bounds = geo.bounds(of: .scrollView) ?? .zero
                        return Layout(height: geo.size.height, viewport: bounds.height,
                                      atEnd: geo.size.height <= bounds.maxY + 1)
                    } action: { layout in
                        // Check the old bottom before a growing reply or status row moves it.
                        defer { previous = layout }
                        if previous?.height != layout.height || previous?.viewport != layout.viewport,
                           previous?.atEnd ?? true {
                            proxy.scrollTo("conversation", anchor: .bottom)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                .onChange(of: count, initial: true) {
                    if count > 0 { hidden = offset }
                }
                .onChange(of: sent) {
                    if sent != nil { proxy.scrollTo("conversation", anchor: .bottom) }
                }
                // A retained selection is not a request to jump when the chat opens.
                .onChange(of: picked) {
                    guard pin != nil, let picked else { return }
                    hidden = offset
                    proxy.scrollTo(picked, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder private func handoffArrival(_ s: SessionMeta) -> some View {
        let previous = s.successorOf.flatMap { id in model.sessions.first { $0.id == id } }
        if let line = SessionHandoff.arrivedLine(s, from: previous) {
            VStack(alignment: .leading, spacing: 2) {
                Text(line).foregroundStyle(.secondary)
                if let id = s.successorOf, case let .succeeded(_, warnings) = model.handoffOutcomes[id], !warnings.isEmpty {
                    Text("But " + warnings.joined(separator: "; ") + ".").foregroundStyle(.orange)
                }
            }
            .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Step 7 of the data flow: a delivered turn, the session idle, and no reply through the
    /// tool. shortcut: a note, no transcript scraping.
    private func silentNote(_ s: SessionMeta) -> String? {
        guard let last = pendingTurn(s),
              model.activity(s.id) != .busy, model.activity(s.id) != .waitingInput, store.editing[path] == nil,
              Date().timeIntervalSince1970 * 1000 - last.at > 10_000 else { return nil }
        return "\(s.title) answered in its session."
    }

    /// The delivered turn to `s` it has not answered yet: from Send to the reply the chat shows
    /// Sending…, this turn's working/needs-you row, or the silent note; never nothing.
    private func pendingTurn(_ s: SessionMeta) -> DesignChatEntry? {
        guard let last = entries.last(where: { $0.kind == "owner" && $0.state != "draft" }),
              last.state == "delivered", last.to == s.id,
              !entries.contains(where: { $0.kind == "agent" && $0.turn == last.turn }) else { return nil }
        return last
    }

    /// "<session> is working · 0:42" plus the last design tool it ran on this doc, or
    /// "Needs you" while the session waits on the owner (juancode-jx9m.10).
    @ViewBuilder private func workingRow(_ turn: DesignChatEntry, _ s: SessionMeta) -> some View {
        if model.activity(s.id) == .waitingInput {
            HStack(spacing: 6) {
                Circle().fill(WorkspaceTheme.attention).frame(width: 6, height: 6)
                Text("\(s.title) needs you").fontWeight(.semibold).foregroundStyle(WorkspaceTheme.attention)
                Button("Open session") { model.selectSidebarSession(s.id) }.buttonStyle(.link).clickCursor()
            }
            .font(.system(size: 11))
        } else {
            let tool = store.lastActivity[path].flatMap { $0.sessionId == s.id && $0.at >= turn.at ? $0 : nil }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let now = ctx.date.timeIntervalSince1970 * 1000
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(WorkspaceTheme.inProgress).frame(width: 6, height: 6)
                        Text("\(s.title) is working · \(Self.clock(now - turn.at))")
                            .foregroundStyle(WorkspaceTheme.inProgress).monospacedDigit()
                    }
                    .font(.system(size: 11))
                    if let tool {
                        Text("\(tool.summary ?? tool.tool ?? "design tool"), \(Int(max(0, now - tool.at) / 1000)) s ago")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 12)
                    }
                }
            }
        }
    }

    private static func clock(_ ms: Double) -> String {
        let s = Int(max(0, ms) / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func time(_ ms: Double) -> some View {
        Text(Date(timeIntervalSince1970: ms / 1000), format: .dateTime.hour().minute())
            .font(.system(size: 10)).foregroundStyle(.tertiary)
    }

    @ViewBuilder private func entry(_ e: DesignChatEntry, _ s: SessionMeta) -> some View {
        switch e.kind {
        case "owner" where mapStyle:
            ownerEntry(e, s).padding(10)
                .background(RoundedRectangle(cornerRadius: 12).fill(WorkspaceTheme.accent.opacity(0.16)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WorkspaceTheme.accent.opacity(0.3)))
                .padding(.leading, 36)
        case "owner": ownerEntry(e, s)
        case "agent": agentEntry(e)
        default: editEntry(e)
        }
    }

    private func sessionTitle(_ id: String?) -> String {
        id.flatMap { id in model.sessions.first { $0.id == id }?.title } ?? "Agent"
    }

    private func ownerEntry(_ e: DesignChatEntry, _ s: SessionMeta) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !mapStyle {
                HStack {
                    Text("You").font(.system(size: 11.5, weight: .semibold))
                    if let to = e.to, to != s.id {
                        Text("to \(sessionTitle(to))").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    time(e.at)
                }
            } else if let to = e.to, to != s.id {
                Text("to \(sessionTitle(to))").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !e.text.isEmpty && !mapStyle {
                Text(e.text).font(.system(size: 11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(e.pins.enumerated()), id: \.element.key) { i, p in
                let original = p.quote == true ? p.commentId.flatMap { refs[$0] } : nil
                let id = original?.id ?? e.id + "|" + p.key
                pinRow(id: id, number: original?.number ?? i + 1, state: original?.state ?? p.state ?? "open",
                       text: p.text, quote: p.quote == true, frameId: p.frameId)
            }
            if !e.text.isEmpty && mapStyle {
                Text(e.text).font(.system(size: 11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            switch e.state {
            case "failed": retryBox(e, reason: e.reason)
            case "sending" where Date().timeIntervalSince1970 * 1000 - e.at > 20_000: retryBox(e, reason: "No delivery report")
            case "sending": Text("Sending…").font(.system(size: 10.5)).foregroundStyle(.secondary)
            case "delivered": Label("Delivered", systemImage: "checkmark").font(.system(size: 10.5)).foregroundStyle(.secondary)
            default: EmptyView()
            }
        }
    }

    private func retryBox(_ e: DesignChatEntry, reason: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Not delivered").font(.system(size: 11, weight: .semibold)).foregroundStyle(.red)
                Spacer()
                Button("Retry") {
                    guard let session = target, !model.handoffsInFlight.contains(session.id) else { return }
                    Task { await store.retry(path, e, to: session) }
                }
                .buttonStyle(.link).clickCursor()
                .help("Send the same message and pins again; no pin is duplicated")
            }
            if let reason { Text(reason).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2) }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.12)))
    }

    private func pinRow(id: String, number: Int, state: String, text: String, quote: Bool = false, chip: Bool = false,
                        frameId: String, trailing: AnyView? = nil) -> some View {
        Button { select(id, frameId) } label: {
            if mapStyle || chip {
                pinChip(number: number, state: state, text: text, quote: quote, frameId: frameId, trailing: trailing)
                    .background(RoundedRectangle(cornerRadius: 6).fill(selected == id ? WorkspaceTheme.selection : .clear))
            } else {
                HStack(alignment: .top, spacing: 8) {
                    DesignPinBadge(number: number, state: state, quote: quote)
                    Text(text.isEmpty ? "(no note)" : text).font(.system(size: 11.5))
                        .foregroundStyle(state == "question" ? Color.orange : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    if let trailing { trailing }
                }
                .padding(.horizontal, 6).padding(.vertical, 4).contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 6).fill(selected == id ? WorkspaceTheme.selection : .clear))
            }
        }
        .buttonStyle(.plain).clickCursor()
        .help(frameId == shown.frame.id ? "Show this pin" : "Show this pin on \(store.frameName(path, frameId) ?? "its frame")")
    }

    /// A pin as the frame draws it: its number and frame in a capsule, the state tag, then the note.
    private func pinChip(number: Int, state: String, text: String, quote: Bool, frameId: String,
                         trailing: AnyView?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    DesignPinBadge(number: number, state: state, quote: quote)
                    Text(store.frameName(path, frameId) ?? "Frame").font(.system(size: 11)).lineLimit(1)
                        .padding(.trailing, 4)
                }
                .padding(3).background(Capsule().fill(Color.black.opacity(0.2)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
                if state == "addressed" || state == "question" {
                    Text(state).font(.system(size: 10.5)).foregroundStyle(state == "addressed" ? Color.green : .orange)
                }
                Spacer(minLength: 0)
                if let trailing { trailing }
            }
            if !text.isEmpty {
                Text(text).font(.system(size: 11.5)).foregroundStyle(state == "question" ? Color.orange : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func select(_ id: String, _ frameId: String) {
        selected = id
        store.selectedComment = refs.first { $0.value.id == id }?.key
        if frameId != shown.frame.id { store.show(path: path, frameId: frameId) }
    }

    private func agentEntry(_ e: DesignChatEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(sessionTitle(e.sessionId)).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(WorkspaceTheme.accent)
                Spacer()
                time(e.at)
            }
            Markdown(e.text).markdownTheme(.assistantChat)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            ForEach(e.replies, id: \.commentId) { r in
                if let ref = refs[r.commentId], r.status == "question" || r.note != nil {
                    let question = r.status == "question" && ref.state == "question"
                    pinRow(id: ref.id, number: ref.number, state: question ? "question" : ref.state,
                           text: r.note ?? "", frameId: ref.pin.frameId,
                           trailing: question ? AnyView(Button("Reply") { reply(to: ref) }
                               .buttonStyle(.link).font(.system(size: 10.5)).clickCursor()) : nil)
                        .background(RoundedRectangle(cornerRadius: 6).fill(question ? Color.orange.opacity(0.1) : .clear))
                }
            }
        }
    }

    private func editEntry(_ e: DesignChatEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle").font(.system(size: 11)).foregroundStyle(.secondary)
                Text("\(e.count) edit\(e.count == 1 ? "" : "s")").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ForEach(e.frames.prefix(2), id: \.self) { f in
                Button(store.frameName(path, f) ?? "Frame") { store.show(path: path, frameId: f) }
                    .buttonStyle(.link).font(.system(size: 11, weight: .medium))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).clickCursor()
            }
            if let summary = e.summary {
                Text("\(sessionTitle(e.sessionId)): \(summary)").font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
            }
            ForEach(e.edited, id: \.self) { c in
                if let ref = refs[c] {
                    pinRow(id: ref.id, number: ref.number, state: ref.state,
                           text: "", chip: true, frameId: ref.pin.frameId,
                           trailing: e.likely ? AnyView(Text("likely").font(.caption).foregroundStyle(.secondary)) : nil)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    // MARK: Composer

    /// Answering the agent's question quotes its pin into the draft: Send replies on that thread.
    private func reply(to ref: DesignPinRef) {
        let key = "q" + UUID().uuidString.prefix(6)
        store.editDraft(path) { d in
            if !d.pins.contains(where: { $0.commentId == ref.pin.commentId }) {
                d.pins.append(DesignChatPin(key: key, frameId: ref.pin.frameId, region: ref.pin.region,
                                            text: "", commentId: ref.pin.commentId, quote: true))
            }
        }
        focus = draft.pins.first { $0.commentId == ref.pin.commentId }?.key ?? key
    }

    private func composer(_ s: SessionMeta) -> some View {
        let d = draft
        let n = d.pins.count
        // A message now would reach a session about to sleep: the draft waits for its successor.
        let handingOff = model.handoffsInFlight.contains(s.id)
        let send = {
            guard let session = target, !draft.isEmpty, !model.handoffsInFlight.contains(session.id) else { return }
            Task { await store.sendDraft(path, to: session) }
        }
        return VStack(alignment: .leading, spacing: 6) {
            handoffState(s)
            if n > 0 {
                HStack {
                    Text("Draft").foregroundStyle(WorkspaceTheme.accent)
                    Text("·").foregroundStyle(.tertiary)
                    Text(Set(d.pins.map(\.frameId)).compactMap { store.frameName(path, $0) }.sorted().joined(separator: ", "))
                        .foregroundStyle(WorkspaceTheme.accent).lineLimit(1)
                    Spacer()
                    Text(d.id == nil ? "Not saved" : "Saved").foregroundStyle(.secondary)
                }
                .font(.system(size: 10.5, weight: .medium))
                ForEach(Array(d.pins.enumerated()), id: \.element.key) { i, p in draftPinRow(p, number: i + 1) }
            }
            TextField(n > 0 ? "Add a message…" : mapStyle && !architecture ? "Message \(s.title), or click the canvas to drop a pin"
                          : "Message \(s.title)…", text: Binding(
                get: { draft.text }, set: { v in store.editDraft(path) { $0.text = v } }), axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(2...6)
                .focused($focus, equals: "text")
                .multilineSubmit(send)
            Divider()
            Text("To \(s.title) · \(Providers.spec(for: s.provider).label)")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                .help("To \(s.title) · \(Providers.spec(for: s.provider).label)")
            HStack(spacing: 6) {
                WorkspaceButton(role: .selected, action: { pickingHandoff = true }) {
                    HStack(spacing: 4) {
                        Text("Hand off")
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    }
                }
                .disabled(handingOff)
                .help("Continue this \(noun) in a new session, on the provider and model you pick")
                .popover(isPresented: $pickingHandoff, arrowEdge: .top) {
                    HandoffPicker(current: s.provider, providers: model.pickableProviders,
                                  cancel: { pickingHandoff = false }) { choice in
                        pickingHandoff = false
                        model.handOffSession(s.id, as: choice)
                    }
                }
                Spacer(minLength: 4)
                Button(action: send) {
                    Label(sendLabel(d), systemImage: "arrow.up").labelStyle(.titleAndIcon).lineLimit(1)
                }
                .buttonStyle(WorkspaceButtonStyle(role: .primary))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(d.isEmpty || target == nil || handingOff)
                .help(architecture ? "Send the message (Return)" : "Send the pins and message as one turn (Return)")
            }
        }
        .padding(10)
        .workspaceField(isFocused: focus != nil)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(n > 0 ? WorkspaceTheme.accent.opacity(0.6)
                                                         : mapStyle ? Color.white.opacity(0.12) : Color.secondary.opacity(0.3)))
    }

    /// A handoff of the recipient that is running, was refused or has no answer yet.
    @ViewBuilder private func handoffState(_ s: SessionMeta) -> some View {
        switch model.handoffOutcomes[s.id] {
        case .pending:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Handing off: \(s.title) is writing its note. Your draft stays; send it once the new session starts.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.inProgress)
        case .refused(let why):
            DesignHandoffProblem(text: "Handoff refused: \(why)", color: .red, action: "Dismiss") { model.handoffOutcomes[s.id] = nil }
        case .unknown(let why):
            DesignHandoffProblem(text: why, color: .orange, action: "Check again") { model.reconcileHandoff(s.id) }
        case .succeeded, nil:
            EmptyView()
        }
    }

    private func sendLabel(_ d: DesignDraft) -> String {
        let fresh = d.pins.filter { $0.quote != true }.count
        if fresh == 0 { return d.pins.isEmpty ? "Send" : "Send reply" }
        return "Send \(fresh) pin\(fresh == 1 ? "" : "s")"
    }

    private func draftPinRow(_ p: DesignChatPin, number: Int) -> some View {
        let original = p.commentId.flatMap { refs[$0] }
        let id = original?.id ?? "draft|" + p.key
        return HStack(spacing: 8) {
            Button { select(id, p.frameId) } label: {
                DesignPinBadge(number: original?.number ?? number, state: original == nil ? "draft" : original!.state,
                               selected: selected == id, quote: original != nil)
            }
            .buttonStyle(.plain).clickCursor()
            TextField(original.map { "Reply on pin \($0.number)…" } ?? "Note for pin \(number)…", text: Binding(
                get: { draft.pins.first { $0.key == p.key }?.text ?? "" },
                set: { v in store.editDraft(path) { d in
                    if let i = d.pins.firstIndex(where: { $0.key == p.key }) { d.pins[i].text = v }
                } }))
                .textFieldStyle(.plain).font(.system(size: 11.5))
                .focused($focus, equals: p.key)
            Button {
                store.editDraft(path) { $0.pins.removeAll { $0.key == p.key } }
            } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary).clickCursor()
                .help("Remove this pin").accessibilityLabel("Remove pin \(number)")
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected == id ? WorkspaceTheme.selection : Color.primary.opacity(0.04)))
    }
}

/// A handoff that was refused or has no answer: what happened and the one thing to do about it.
struct DesignHandoffProblem: View {
    let text: String
    let color: Color
    let action: String
    let run: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // A refusal can carry the whole note after a blank line: scroll it, never cut it off.
            if text.contains("\n\n") {
                ScrollView { message.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 140)
            } else {
                message.lineLimit(5).help(text)
            }
            Button(action, action: run).buttonStyle(.link).clickCursor()
        }
        .font(.system(size: 11))
    }

    private var message: some View {
        Text(text).foregroundStyle(color).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}
