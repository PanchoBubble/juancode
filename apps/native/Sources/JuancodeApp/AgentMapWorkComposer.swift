import JuancodeClient
import JuancodeCore
import JuancodeServices
import SwiftUI

// The map's one work composer (designs/agents-at-work-v3-fable.fig, 'Create Session & Add
// Task'): Flow A adds a task to a chain (queued to its lead by default), Flow B starts a
// session inside a chain beside a pebble, Flow C starts a chain or a solo session. The new
// session forms are the existing `NewSessionPopover`, pre-aimed; only Flow A's queue is new.

extension AppModel {
    func openMapComposer(_ target: MapComposerTarget) { mapComposer = target }

    /// A chain's lead, as the composer resolves it (orchestrator, else first reachable root).
    func chainLead(_ slug: String) -> SessionMeta? {
        guard let chain = chains.active.first(where: { $0.slug == slug }) else { return nil }
        let nav = mapStore.nav
        return AgentMapComposerModel.lead(of: chain, sessions: sessions, dispatcher: nav.dispatcher(of:))
    }

    /// The repo a chain works in: its first member session's, else the new-session default.
    func chainProject(_ slug: String) -> String {
        let members = chains.active.first { $0.slug == slug }?.members.filter { $0.kind == .session }
            .compactMap { m in self.sessions.first { $0.id == m.ref } } ?? []
        return composerProject(preferring: members.map(repoRoot(forSession:)))
    }

    /// Selects a just-created session on the open map, its terminal in the side panel, once
    /// its pebble is placed (the map rebuilds on the next refresh). Gives up after ~3s or when the map closes.
    func focusAgentMapWhenPlaced(_ sessionId: String) async {
        for _ in 0..<30 where showingAgentMap {
            if pickOnAgentMap(.session(sessionId)) { return }
            await Nap.ms(100)
        }
    }

    /// Where new map work starts: the first of `preferring`, the selection's repo, then the
    /// sessions' repos, else the default; never the Assistant's control dir.
    func composerProject(preferring: [String?] = []) -> String {
        AgentMapComposerModel.project(
            among: preferring + [newSessionTarget().map { projectCwd(for: $0.cwd) }] + sessions.map(repoRoot(forSession:)),
            fallback: Config.defaultCwd, controlDir: OraclePaths.controlDir)
    }
}

struct AgentMapWorkComposer: View {
    @Environment(AppModel.self) private var model
    let target: MapComposerTarget

    private func dismiss() { model.mapComposer = nil }

    var body: some View {
        Group {
            switch target {
            case let .addTask(chain, selected): AddTaskFlow(chain: chain, selected: selected, dismiss: dismiss)
            case let .startInChain(session, sibling): StartInChainFlow(session: session, sibling: sibling, dismiss: dismiss)
            case let .new(project): NewWorkFlow(project: project, dismiss: dismiss)
            }
        }
        // One width for every flow, wide enough for the segmented tabs and three provider tiles.
        .padding(16)
        .frame(width: 440)
        .onKeyPress(.escape) { dismiss(); return .handled }
    }
}

// MARK: Flow A: add a task to a chain

private struct AddTaskFlow: View {
    @Environment(AppModel.self) private var model
    let chain: String
    let selected: String?
    let dismiss: () -> Void

    @State private var prompt = ""
    @State private var routing: MapTaskRouting?
    @State private var sending = false
    @State private var error: String?
    /// The queued row, while Undo can still take it back.
    @State private var queued: (session: String, message: String?)?
    @FocusState private var focused: Bool

    private var lead: SessionMeta? { model.chainLead(chain) }
    private var chainName: String { model.chains.active.first { $0.slug == chain }?.name ?? "chain" }
    private var project: String { model.chainProject(chain) }
    private var route: MapTaskRouting { routing ?? AgentMapComposerModel.defaultRouting(lead: lead) }
    private var text: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add a task to \(chainName)").font(.system(size: 13, weight: .semibold))
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            Picker("Route", selection: Binding(get: { route }, set: { r in
                // The prompt typed so far becomes the session form's draft.
                if !text.isEmpty { model.newSessionDrafts[project] = prompt }
                routing = r
            })) {
                ForEach(AgentMapComposerModel.routings(lead: lead, selected: selected), id: \.self) { r in
                    Text(label(r)).tag(r)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            if route == .lead, let lead { leadForm(lead) } else { sessionForm }
        }
    }

    private func label(_ r: MapTaskRouting) -> String {
        switch r {
        // Short: a segmented control never shrinks below its labels, and the sheet is 408pt of content.
        case .lead: "Lead decides"
        case .newInChain: "New in chain"
        case .underSelected: "Under selected"
        }
    }

    /// The new-session form, aimed at the chain (loose) or under the selected session.
    private var sessionForm: some View {
        let parent = route == .underSelected ? selected : nil
        return NewSessionPopover(project: project, projectName: (project as NSString).lastPathComponent,
                                 inChain: NewSessionInChain(chainSlug: chain, parent: parent, project: project),
                                 embedded: true, dismiss: dismiss)
            .id(parent ?? "")
    }

    @ViewBuilder private func leadForm(_ lead: SessionMeta) -> some View {
        TextField("What should the chain do next?", text: $prompt, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(3...10)
            .focused($focused)
            .multilineSubmit { if !sending, !text.isEmpty { send(to: lead) } }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.appHairline(0.14)))
            .disabled(queued != nil)
        // Who receives it, said before ⌘⏎ (Astra's recipient strip).
        HStack(spacing: 6) {
            ProviderIcon(provider: lead.provider, size: 12, tint: .primary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Send to: \(Providers.spec(for: lead.provider).label) · \(lead.title)")
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(AgentMapComposerModel.recipientStatus(activity: model.activity(lead.id), dormant: lead.dormant,
                                                           queued: model.core.queuedMessages(lead.id).count))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
        if let error { Text(error).font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        HStack {
            if let queued {
                Text("Queued for \(lead.title)").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let message = queued.message {
                    Button("Undo") {
                        if model.core.dequeueMessage(queued.session, messageId: message) { self.queued = nil } else {
                            error = "Already delivered; it can't be taken back."
                        }
                    }
                    .clickCursor()
                }
                Button("Done", action: dismiss).keyboardShortcut(.defaultAction).clickCursor()
            } else {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction).clickCursor()
                Button("Queue for lead ⌘⏎") { send(to: lead) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(sending || text.isEmpty)
                    .clickCursor()
            }
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    /// Queued, never pasted: the lead gets it on its next idle edge, so a busy turn is not cut.
    private func send(to lead: SessionMeta) {
        sending = true
        error = nil
        let text = text
        Task {
            let ok = await model.queuePrompt(sessionId: lead.id, text: text)
            sending = false
            guard ok else {
                error = model.errorMessage ?? "Nothing was queued."
                return
            }
            queued = (lead.id, model.core.queuedMessages(lead.id).last { $0.text == text }?.id)
            prompt = ""
        }
    }
}

// MARK: Flow B: a session inside a chain, beside a pebble

private struct StartInChainFlow: View {
    @Environment(AppModel.self) private var model
    let session: String
    @State var sibling: Bool
    let dismiss: () -> Void

    var body: some View {
        let chain = model.chain(of: .session, ref: session)?.slug ?? ""
        let parent = AgentMapComposerModel.parent(of: session, sibling: sibling,
                                                  dispatcher: model.mapStore.nav.dispatcher(of:))
        let project = model.composerProject(preferring: [
            model.sessions.first { $0.id == session }.map(model.repoRoot(forSession:)), model.chainProject(chain),
        ])
        VStack(alignment: .leading, spacing: 10) {
            Picker("Place", selection: $sibling) {
                Text("Child").tag(false)
                Text("Sibling").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            NewSessionPopover(project: project, projectName: (project as NSString).lastPathComponent,
                              inChain: NewSessionInChain(chainSlug: chain, parent: parent, project: project),
                              embedded: true, dismiss: dismiss)
                .id(sibling)
        }
    }
}

// MARK: Flow C: a chain or a solo session

private struct NewWorkFlow: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @State var project: String
    let dismiss: () -> Void

    private enum Mode: Hashable { case chain, solo, assistant }
    @State private var mode: Mode = .solo
    @State private var prompt = ""
    @State private var watchingPr = false
    @State private var prUrl = ""
    @State private var prError: String?
    @State private var busy = false

    private var name: String { (project as NSString).lastPathComponent }
    private var projects: [String] {
        AgentMapComposerModel.projects(model.sessions.map(model.repoRoot(forSession:)), current: project,
                                       controlDir: OraclePaths.controlDir)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Mode", selection: $mode) {
                    Text("Chain with a lead").tag(Mode.chain)
                    Text("Solo session").tag(Mode.solo)
                    Text("Ask Assistant").tag(Mode.assistant)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            HStack {
                Text("Project").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Menu(name) {
                    ForEach(projects, id: \.self) { p in Button((p as NSString).lastPathComponent) { project = p } }
                }
                .menuStyle(.borderlessButton).fixedSize()
                Button("Watch GitHub PR…") { watchingPr.toggle() }.buttonStyle(.link).clickCursor()
            }
            if watchingPr { prForm }
            switch mode {
            case .solo:
                NewSessionPopover(project: project, projectName: name, embedded: true, dismiss: dismiss).id(project)
            case .chain:
                promptField("The goal; the lead plans it and dispatches the work", submit: continueChain)
                HStack {
                    Spacer()
                    Button("Cancel", action: dismiss).clickCursor()
                    Button("Continue… ⌘⏎", action: continueChain)
                        .keyboardShortcut(.return, modifiers: .command).clickCursor()
                }
            case .assistant:
                promptField("Ask the assistant about \(name)", submit: ask)
                HStack {
                    Spacer()
                    Button("Cancel", action: dismiss).clickCursor()
                    Button("Ask ⌘⏎", action: ask)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(promptIsEmpty)
                        .clickCursor()
                }
            }
        }
    }

    private var promptIsEmpty: Bool { prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // Start chain's sheet takes the goal; nothing is dispatched until it confirms.
    private func continueChain() {
        let goal = prompt, project = project
        dismiss()
        Task { @MainActor in
            await Nap.ms(250)
            model.startChain(fromPopoverGoal: goal, project: project)
        }
    }

    private func ask() {
        guard !promptIsEmpty else { return }
        oracle.assistant.draft = prompt
        model.agentMap(.showAssistant)
        Task { await oracle.assistant.send() }
        dismiss()
    }

    private func promptField(_ placeholder: String, submit: @escaping () -> Void) -> some View {
        TextField(placeholder, text: $prompt, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(3...10)
            .multilineSubmit(submit)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.appHairline(0.14)))
    }

    /// Neon's quick action: the PRs panel's Track path (`trackPr(at:)`).
    private var prForm: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("https://github.com/owner/repo/pull/123", text: $prUrl).textFieldStyle(.roundedBorder)
                Button("Watch") {
                    guard let address = PrAddress(parsing: prUrl) else {
                        prError = "Paste a GitHub PR URL: https://github.com/owner/repo/pull/123"
                        return
                    }
                    busy = true
                    Task {
                        prError = await model.trackPr(at: address)
                        busy = false
                        if prError == nil { dismiss() }
                    }
                }
                .disabled(busy || prUrl.isEmpty).clickCursor()
            }
            if let prError { Text(prError).font(.system(size: 11)).foregroundStyle(.red) }
        }
    }
}
