import AppKit
import SwiftUI
import JuancodeCore
import JuancodeClient
import JuancodeDesktop

// The Chain tab beside a followed session (A v2, docs/design/chains/CONTEXT-PANEL.md,
// juancode-lrb3.3): head, Brief, Tickets, Sessions and the notes as cards, every
// section foldable with a one-line digest; the note field and actions stay pinned
// under the scroll. Fold state and "notes seen" are per chain, in UserDefaults.

enum ChainPanelPrefs {
    static func foldKey(_ chainId: String) -> String { "chainPanel.fold.\(chainId)" }
    static func seenKey(_ chainId: String) -> String { "chainPanel.notesSeen.\(chainId)" }
}

struct ChainContextPanel: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    let meta: SessionMeta
    /// Shown after Sessions (the followed session's PR card).
    var extra: AnyView = AnyView(EmptyView())

    @AppStorage private var foldRaw: String
    @AppStorage private var seenAt: Int
    /// The rail stays mounted while collapsed to the strip; notes are only seen when it shows.
    @AppStorage(RightRailPrefs.panelCollapsedKey) private var panelCollapsed = false
    @State private var notes: [ChainNote] = []
    @State private var epicTickets: [BeadsIssue]?
    @State private var briefDraft: String?
    @State private var renameDraft: String?
    @State private var showAbove = false
    @State private var showDone = false
    @State private var kindFilter: String?
    @State private var expanded: Set<String> = []
    @State private var draft = ""
    @State private var attachments: [ChainNoteAttachment] = []
    @State private var error: String?

    init(chain: Chain, meta: SessionMeta, extra: AnyView = AnyView(EmptyView())) {
        self.chain = chain
        self.meta = meta
        self.extra = extra
        _foldRaw = AppStorage(wrappedValue: "", ChainPanelPrefs.foldKey(chain.id))
        _seenAt = AppStorage(wrappedValue: 0, ChainPanelPrefs.seenKey(chain.id))
    }

    private var fold: ChainPanelFold { ChainPanelFold(raw: foldRaw) }

    var body: some View {
        let place = chainSessionPlace(chain, session: meta.id, parents: parents)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    head
                    if fold.isFolded(.head) {
                        headDigest(place)
                    } else {
                        brief
                        tickets
                        sessions(place)
                        extra
                    }
                    notesSection
                }
                .padding(10)
            }
            Divider()
            footer
        }
        .task(id: chain.id) {
            while !Task.isCancelled {
                let loaded = ChainNotes.read(chainId: chain.id)
                if loaded != notes { notes = loaded }
                if !panelCollapsed, !fold.isFolded(.notes), let last = loaded.last?.at, last > seenAt { seenAt = last }
                await Nap.duration(.seconds(2))
            }
        }
        .task(id: "\(chain.id)\u{0}\(chain.epic ?? "")") {
            epicTickets = nil
            while !Task.isCancelled, let epic = chain.epic, let cwd = model.beadsCwd(for: chain) {
                let kids = await getEpicTickets(cwd, epic: epic)
                guard !Task.isCancelled else { return }
                epicTickets = kids
                await Nap.duration(.seconds(30))
            }
        }
        .alert("Rename chain", isPresented: Binding(get: { renameDraft != nil }, set: { if !$0 { renameDraft = nil } })) {
            TextField("Name", text: Binding(get: { renameDraft ?? "" }, set: { renameDraft = $0 }))
            Button("Rename") { rename() }
            Button("Cancel", role: .cancel) { renameDraft = nil }
        }
    }

    private var parents: [String: String] {
        Dictionary(model.sessions.compactMap { s in s.parentSessionId.map { (s.id, $0) } },
                   uniquingKeysWith: { a, _ in a })
    }

    // MARK: Head

    private var head: some View {
        HStack(spacing: 6) {
            chevron(.head)
            Image(systemName: "link").font(.system(size: 11)).foregroundStyle(ChainBadge.color(for: chain.slug))
            Text(chain.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 4)
            if let epic = chain.epic {
                Text(shortEpic(epic)).font(.system(size: 10).monospacedDigit())
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                    .foregroundStyle(.secondary).help(epic)
            }
            Button { setPinned(chain.pinnedAt == nil) } label: {
                Image(systemName: chain.pinnedAt == nil ? "pin" : "pin.fill").font(.system(size: 11))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).clickCursor()
            .help(chain.pinnedAt == nil ? "Pin this chain" : "Unpin this chain")
            Menu {
                Button("Rename…") { renameDraft = chain.name }
                Button("Edit Brief…") { briefDraft = chain.brief ?? "" }
                Button("Connections") { model.openChain(slug: chain.slug, mode: .graph) }
                Button("Show Details…") { model.showChainDetail(slug: chain.slug) }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().clickCursor()
        }
        .contentShape(Rectangle())
        .onTapGesture { toggle(.head) }
    }

    /// The whole chain folded: ticket counts and ↑↓ in one line.
    private func headDigest(_ place: ChainSessionPlace) -> some View {
        HStack(spacing: 8) {
            Text(ticketDigest).lineLimit(1)
            Spacer(minLength: 4)
            Text("↑\(place.above.count) ↓\(place.below.count)").monospacedDigit()
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    // MARK: Brief

    @ViewBuilder private var brief: some View {
        let text = chain.brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        sectionHead(.brief, "Brief", digest: text.isEmpty ? "none" : text) {
            if briefDraft == nil { link("Edit") { briefDraft = chain.brief ?? "" } }
        }
        if !fold.isFolded(.brief) {
            if let draft = briefDraft {
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: Binding(get: { draft }, set: { briefDraft = String($0.prefix(1200)) }))
                        .font(.system(size: 12)).frame(minHeight: 70, maxHeight: 160)
                        .scrollContentBackground(.hidden)
                    HStack {
                        Text("\(draft.count)/1200 · every new member starts with this")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { briefDraft = nil }.controlSize(.small)
                        Button("Save") { saveBrief(draft) }.controlSize(.small).keyboardShortcut(.defaultAction)
                    }
                }
                .padding(8).background(cardBackground)
            } else if !text.isEmpty {
                Text(text).font(.system(size: 12)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(cardBackground)
            } else {
                Text("No brief yet. Every new member would start with it.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Tickets

    private var ticketSections: [(EpicSection, [EpicTicket])] {
        if let epic = chain.epic, let kids = epicTickets { return EpicTickets.sections(epic: epic, children: kids) }
        return []
    }

    /// Ticket counts by state: "2 in progress · 1 ready · 1 blocked · 3 done".
    private var ticketDigest: String {
        let names: [EpicSection: String] = [.inProgress: "in progress", .ready: "ready", .blocked: "blocked", .done: "done"]
        let parts = ticketSections.map { "\($0.1.count) \(names[$0.0] ?? "")" }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        let beads = chain.members.filter { $0.kind == .beads }
        return beads.isEmpty ? "no tickets" : "\(beads.count) ticket\(beads.count == 1 ? "" : "s")"
    }

    @ViewBuilder private var tickets: some View {
        let mine = ticket(in: chain)?.ref
        let sections = ticketSections
        let epic = chain.epic ?? ""
        let epicIds = Set(sections.flatMap { $0.1.map(\.issue.id) })
        let loose = chain.members.filter { $0.kind == .beads && !epicIds.contains($0.ref) && $0.ref != chain.epic }
        if !sections.isEmpty || !loose.isEmpty {
            sectionHead(.tickets, "Tickets", digest: ticketDigest) {
                if let e = chain.epic {
                    link("Open in Tickets") {
                        RightRailPrefs.setScope(.epic(e), for: RightRailPanel.tickets.rawValue)
                        UserDefaults.standard.set(false, forKey: RightRailPrefs.followKey)
                        model.setRailPanelShown(.tickets, true)
                    }
                }
            }
            if !fold.isFolded(.tickets) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(sections.filter { $0.0 != .done }, id: \.0) { section, items in
                        ForEach(items, id: \.issue.id) { t in
                            ticketRow(icon: icon(section), id: short(t.issue.id, epic), title: t.issue.title,
                                      trailing: section == .blocked && !t.blockers.isEmpty
                                          ? "after " + t.blockers.joined(separator: " ") : nil,
                                      section: section, mine: t.issue.id == mine)
                        }
                    }
                    ForEach(loose.filter { $0.done != true }, id: \.ref) { m in
                        ticketRow(icon: icon(nil), id: m.ref, title: m.title ?? m.ref, trailing: nil,
                                  section: nil, mine: m.ref == mine)
                    }
                    let done = (sections.first { $0.0 == .done }?.1 ?? []).map { (short($0.issue.id, epic), $0.issue.title, $0.issue.id) }
                        + loose.filter { $0.done == true }.map { ($0.ref, $0.title ?? $0.ref, $0.ref) }
                    if !done.isEmpty {
                        HStack {
                            Image(systemName: "checkmark.circle").font(.system(size: 11))
                            Text("\(done.count) done")
                            Spacer()
                            link(showDone ? "Hide" : "Show") { showDone.toggle() }
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 6)
                        if showDone {
                            ForEach(done, id: \.2) { d in
                                ticketRow(icon: "checkmark.circle", id: d.0, title: d.1, trailing: nil,
                                          section: .done, mine: d.2 == mine)
                            }
                        }
                    }
                }
            }
        }
    }

    private func ticketRow(icon: String, id: String, title: String, trailing: String?,
                           section: EpicSection?, mine: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11))
                .foregroundStyle(section == .inProgress ? .yellow : section == .blocked ? .orange : .secondary)
            Text(id).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            Text(title).font(.system(size: 12, weight: mine ? .semibold : .regular)).lineLimit(1)
            Spacer(minLength: 4)
            if mine {
                Text("this session").font(.system(size: 10)).foregroundStyle(.tint)
            } else if let trailing {
                Text(trailing).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(mine ? Color.accentColor.opacity(0.12) : .clear))
    }

    /// The chain's beads member this session works: one whose id its title or checkout
    /// names. shortcut: else the latest open one for a worker session; exact needs the
    /// dispatch's ticket on the member.
    private func ticket(in chain: Chain) -> ChainMember? {
        let beads = chain.members.filter { $0.kind == .beads }
        let haystack = (meta.title + " " + meta.cwd).lowercased()
        if let named = beads.first(where: { haystack.contains($0.ref.lowercased()) }) { return named }
        let role = role(meta.id)
        guard role != "orchestrator", role != "planner" else { return nil }
        return beads.filter { $0.done != true }.max { $0.addedAt < $1.addedAt }
    }

    private func icon(_ section: EpicSection?) -> String {
        switch section {
        case .inProgress: "circle.dotted.circle"
        case .blocked: "pause.circle"
        case .done: "checkmark.circle"
        case .ready, nil: "circle"
        }
    }

    /// "juancode-gxoe.3" → ".3" under epic juancode-gxoe.
    private func short(_ id: String, _ epic: String) -> String {
        !epic.isEmpty && id.hasPrefix(epic) ? String(id.dropFirst(epic.count)) : id
    }

    private func shortEpic(_ epic: String) -> String {
        epic.split(separator: "-").last.map(String.init) ?? epic
    }

    // MARK: Sessions

    @ViewBuilder private func sessions(_ place: ChainSessionPlace) -> some View {
        let working = place.more.filter { model.activity($0) == .busy }.count
        sectionHead(.sessions, "Sessions",
                    digest: "↑\(place.above.count) ↓\(place.below.count) · \(place.more.count) more") { EmptyView() }
        if !fold.isFolded(.sessions) {
            VStack(alignment: .leading, spacing: 2) {
                if !place.above.isEmpty {
                    Button { showAbove.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up").font(.system(size: 10))
                            Text("\(place.above.count) above").foregroundStyle(.primary)
                            Text(place.above.map(title).joined(separator: " › ")).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).clickCursor().padding(.horizontal, 6).padding(.vertical, 3)
                    if showAbove { ForEach(place.above, id: \.self) { sessionRow($0, current: false) } }
                }
                sessionRow(meta.id, current: true)
                if !place.below.isEmpty {
                    Label("\(place.below.count) below", systemImage: "arrow.down")
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 6)
                    ForEach(place.below, id: \.self) { sessionRow($0, current: false) }
                }
                HStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 10))
                    Text("\(place.more.count) more in the chain" + (working > 0 ? " · \(working) working" : ""))
                    Spacer(minLength: 0)
                    link("Connections") { model.openChain(slug: chain.slug, mode: .graph) }
                }
                .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 3)
            }
        }
    }

    /// Open `chain_ask` questions or a session waiting on input: the "needs you" pill.
    private var needsYou: Set<String> {
        let live = model.rightPanelLive
        let asking = chainPanelRow(chain, live: live).questions.compactMap(\.source.sessionId)
        let waiting = live.activity.filter { $0.value == .waitingInput }.map(\.key)
        return Set(asking + waiting)
    }

    private func sessionRow(_ id: String, current: Bool) -> some View {
        let s = session(id)
        return Button { model.revealSession(id) } label: {
            HStack(spacing: 6) {
                if let s { ProviderIcon(provider: s.provider, size: 11) }
                Text(title(id)).font(.system(size: 12, weight: current ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                if needsYou.contains(id) {
                    Text("needs you").font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.2))).foregroundStyle(.orange)
                }
                if let role = role(id) { Text(role).font(.system(size: 10)).foregroundStyle(.secondary) }
                if model.activity(id) == .busy {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(current ? Color.primary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help(id)
    }

    // MARK: Notes

    @ViewBuilder private var notesSection: some View {
        let shown = notes.reversed().filter { kindFilter == nil || $0.kind == kindFilter }
        sectionHead(.notes, "Notes", digest: "\(notes.count)") {
            Menu(kindFilter ?? "Filter") {
                Button("All") { kindFilter = nil }
                ForEach(["note", "handoff", "context", "summary"], id: \.self) { k in Button(k) { kindFilter = k } }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().font(.system(size: 11))
        }
        if !fold.isFolded(.notes) {
            if shown.isEmpty {
                Text("Nothing yet. Notes you add here, and notes agents post with chain_note, stay with the chain.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(shown) { noteCard($0) }
        }
    }

    private func noteCard(_ note: ChainNote) -> some View {
        let open = expanded.contains(note.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: note.byYou ? "person.fill" : "terminal").font(.system(size: 9))
                Text(author(note)).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                if !note.byYou, let r = role(note.author) { Text(r).font(.system(size: 10)).foregroundStyle(.secondary) }
                Text(Date(timeIntervalSince1970: Double(note.at) / 1000).formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(note.kind.uppercased()).font(.system(size: 9, weight: .bold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(kindColor(note.kind).opacity(0.18)))
                    .foregroundStyle(kindColor(note.kind))
            }
            Text(note.text).font(.system(size: 12)).textSelection(.enabled)
                .lineLimit(open ? nil : 5).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 4) {
                ForEach(note.attachments ?? [], id: \.self) { chip($0) }
                Spacer(minLength: 0)
                if note.text.count > 240 || note.text.split(separator: "\n").count > 5 {
                    link(open ? "Show less" : "Show all") {
                        if open { expanded.remove(note.id) } else { expanded.insert(note.id) }
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(note.byYou ? Color.orange.opacity(0.5) : Color.primary.opacity(0.1)))
    }

    private func kindColor(_ kind: String) -> Color {
        switch kind {
        case "handoff": .blue
        case "context": .purple
        case "summary": .green
        default: .orange
        }
    }

    private func chip(_ a: ChainNoteAttachment, remove: (() -> Void)? = nil) -> some View {
        let icon = switch a.kind {
        case "ticket": "list.bullet"
        case "pr": "arrow.triangle.pull"
        case "url": "link"
        case "image": "photo"
        default: "doc"
        }
        return HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(a.kind == "file" || a.kind == "image" ? URL(fileURLWithPath: a.ref).lastPathComponent : a.ref)
                .lineLimit(1).truncationMode(.middle)
            if let remove { Button(action: remove) { Image(systemName: "xmark").font(.system(size: 8)) }.buttonStyle(.plain) }
        }
        .font(.system(size: 10)).foregroundStyle(.secondary)
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
        .help(a.ref)
        .onTapGesture { if remove == nil { openAttachment(a) } }
    }

    private func openAttachment(_ a: ChainNoteAttachment) {
        switch a.kind {
        case "file", "image": NSWorkspace.shared.open(URL(fileURLWithPath: a.ref))
        case "url": if let u = URL(string: a.ref) { NSWorkspace.shared.open(u) }
        default: NSPasteboard.general.clearContents(); NSPasteboard.general.setString(a.ref, forType: .string)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                HStack(spacing: 4) {
                    ForEach(attachments, id: \.self) { a in chip(a) { attachments.removeAll { $0 == a } } }
                }
            }
            HStack(spacing: 6) {
                Button(action: attachFiles) { Image(systemName: "paperclip") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).clickCursor().help("Attach files")
                TextField("Note for the chain…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(1...5).onSubmit(addNote)
                Button(action: addNote) { Image(systemName: "return") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).clickCursor()
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12)))
            if let error { Text(error).font(.system(size: 10)).foregroundStyle(.red) }
            HStack(spacing: 6) {
                Button { model.openNewSessionInChain(chain: chain, parent: meta.id) } label: {
                    Label("New session in chain", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.regular).clickCursor()
                .disabled(!chain.isActive)
                .help("Start a session under this one; it starts with the chain's brief")
                Button { model.handOffSession(meta.id) } label: {
                    Label("Hand off", systemImage: "arrow.uturn.right")
                }
                .controlSize(.regular).clickCursor()
                .disabled(model.handoffsInFlight.contains(meta.id))
                .help("Hand this session off to a fresh one")
            }
        }
        .padding(10)
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let images: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp"]
        attachments += panel.urls.map {
            ChainNoteAttachment(kind: images.contains($0.pathExtension.lowercased()) ? "image" : "file", ref: $0.path)
        }
    }

    private func addNote() {
        do {
            try ChainNotes.append(chainId: chain.id, text: draft, attachments: attachments)
            draft = ""
            attachments = []
            error = nil
            notes = ChainNotes.read(chainId: chain.id)
        } catch {
            self.error = "Could not save the note"
        }
    }

    // MARK: Chain writes

    private func setPinned(_ pin: Bool) {
        let at: Int? = pin ? Int(Date().timeIntervalSince1970 * 1000) : nil
        write { try await $0.setChainPinned(chain.slug, pinnedAt: at) }
    }

    private func saveBrief(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        write { try await $0.setChainBrief(chain.slug, brief: trimmed.isEmpty ? nil : trimmed) }
        briefDraft = nil
    }

    private func rename() {
        let name = (renameDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        renameDraft = nil
        guard !name.isEmpty, name != chain.name else { return }
        write { try await $0.renameChain(chain.slug, name: name) }
    }

    private func write(_ op: @escaping (any CoreClient) async throws -> Void) {
        let core = model.core
        Task { @MainActor in
            do { try await op(core); error = nil } catch { self.error = "Could not update the chain" }
        }
    }

    // MARK: Pieces

    private func toggle(_ s: ChainPanelSection) {
        var f = fold
        f.toggle(s, all: NSEvent.modifierFlags.contains(.option))
        foldRaw = f.raw
    }

    private func chevron(_ s: ChainPanelSection) -> some View {
        Image(systemName: fold.isFolded(s) ? "chevron.right" : "chevron.down")
            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
    }

    /// A section head: chevron, title, then its digest when folded, else its action.
    private func sectionHead<Action: View>(_ s: ChainPanelSection, _ title: String, digest: String,
                                           @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 6) {
            chevron(s)
            Text(title).font(.system(size: 10, weight: .semibold)).textCase(.uppercase).tracking(0.5)
                .foregroundStyle(.secondary)
            if fold.isFolded(s) {
                Text(digest).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                action()
            }
        }
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onTapGesture { toggle(s) }
        .help("Click to fold; ⌥-click folds or opens every section")
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.tint).clickCursor()
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04))
    }

    private func session(_ id: String) -> SessionMeta? { model.sessions.first { $0.id == id } }
    private func role(_ id: String) -> String? {
        chain.members.first { $0.kind == .session && $0.ref == id }?.role
    }
    private func title(_ id: String) -> String {
        session(id).map { $0.title.isEmpty ? "Session" : $0.title } ?? String(id.prefix(8))
    }

    private func author(_ note: ChainNote) -> String {
        if note.byYou { return "you" }
        return session(note.author)?.title ?? note.authorName ?? "agent"
    }
}

/// The collapsed strip's chain icon while following a session in a chain, with a badge
/// for agents' notes posted since the Chain tab last showed them.
struct ChainStripButton: View {
    let chain: Chain
    let open: () -> Void
    @AppStorage private var seenAt: Int
    @State private var unseen = 0

    init(chain: Chain, open: @escaping () -> Void) {
        self.chain = chain
        self.open = open
        _seenAt = AppStorage(wrappedValue: 0, ChainPanelPrefs.seenKey(chain.id))
    }

    var body: some View {
        Button(action: open) {
            Image(systemName: "link").font(.system(size: 13)).foregroundStyle(.secondary)
                .frame(width: 28, height: 28).contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if unseen > 0 {
                        Text("\(unseen)").font(.system(size: 9, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.22))).foregroundStyle(.orange)
                            .scaleEffect(0.9).offset(x: 3, y: -4)
                    }
                }
        }
        .buttonStyle(.plain).clickCursor()
        .help("\(chain.name)" + (unseen > 0 ? " · \(unseen) new note\(unseen == 1 ? "" : "s")" : ""))
        .task(id: "\(chain.id)\u{0}\(seenAt)") {
            while !Task.isCancelled {
                unseen = unseenChainNotes(ChainNotes.read(chainId: chain.id), seenAt: seenAt)
                await Nap.duration(.seconds(5))
            }
        }
    }
}
