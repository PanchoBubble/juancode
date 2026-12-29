import JuancodeCore
import SwiftUI
import UniformTypeIdentifiers

/// ⌘⇧N's ask for a project header's popover, held until a header claims it or the
/// ask expires. Pure, so the claim/expire rules are testable without a window.
struct NewSessionPopoverSlot: Equatable {
    struct Request: Equatable {
        let project: String
        let id = UUID()
    }
    private(set) var pending: Request?

    /// Replaces any earlier ask; returns its id for `expire`.
    mutating func ask(project: String) -> UUID {
        let request = Request(project: project)
        pending = request
        return request.id
    }

    /// The header for `project` takes the ask; true means it should open its popover.
    mutating func claim(for project: String) -> Bool {
        guard pending?.project == project else { return false }
        pending = nil
        return true
    }

    /// True when ask `id` is still unclaimed (and is dropped): fall back to the sheet.
    mutating func expire(_ id: UUID) -> Bool {
        guard pending?.id == id else { return false }
        pending = nil
        return true
    }
}

/// What the popover remembers per project: the provider, the model last picked for
/// each provider, and the chain. Where (main checkout / new worktree) is the
/// project's worktree default, which ⌘⇧N and splits read too.
struct NewSessionChoice: Codable, Equatable {
    var provider: ProviderId = .claude
    /// Provider raw value → model ID. A missing entry is the CLI's default.
    var models: [String: String] = [:]
    var chain: String?

    private static let key = "newSessionChoiceByProject"

    static func load(project: String, defaults: UserDefaults = .standard) -> NewSessionChoice {
        all(defaults)[project] ?? NewSessionChoice()
    }

    static func save(_ choice: NewSessionChoice, project: String, defaults: UserDefaults = .standard) {
        var next = all(defaults)
        next[project] = choice
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: key) }
    }

    private static func all(_ defaults: UserDefaults) -> [String: NewSessionChoice] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: NewSessionChoice].self, from: data)) ?? [:]
    }

    private static let lastProviderKey = "newSessionLastProvider"

    /// The provider last used to create a session, in any project; Claude when none
    /// is remembered or it can no longer be picked.
    static func lastProvider(among pickable: [ProviderId] = ProviderId.pickable,
                             defaults: UserDefaults = .standard) -> ProviderId {
        defaults.string(forKey: lastProviderKey).flatMap(ProviderId.init(rawValue:))
            .flatMap { pickable.contains($0) ? $0 : nil } ?? .claude
    }

    static func rememberProvider(_ provider: ProviderId, defaults: UserDefaults = .standard) {
        defaults.set(provider.rawValue, forKey: lastProviderKey)
    }

    /// The remembered chain, only while it is still active.
    func chain(among active: [Chain]) -> String? {
        chain.flatMap { slug in active.contains { $0.slug == slug } ? slug : nil }
    }
}

/// What the quick form hands the full form on "More options…" (juancode-npx3.3): every
/// choice made so far, so expanding never resets the provider, prompt or checkout.
struct NewSessionDraft: Equatable {
    var provider: ProviderId
    /// Where the session runs: the project root for a new worktree, else the checkout.
    var cwd: String
    var model: String?
    var prompt = ""
    var attachments: [URL] = []
    var worktree: Bool
    var skipPermissions = true

    var orchestrator = true

    static let orchestratorInstruction = "Use orchestrator mode"

    /// The opening prompt: the text, then the attachment paths (Claude Code and Codex
    /// read an image from a path in the prompt). Nil when both are empty.
    static func initialInput(prompt: String, attachments: [URL], orchestrator: Bool = false) -> String? {
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !attachments.isEmpty {
            let paths = attachments.map { shellQuote($0.path) }.joined(separator: " ")
            text = text.isEmpty ? paths : text + "\n\n" + paths
        }
        if orchestrator, !text.isEmpty { return orchestratorInstruction + "\n\n" + text }
        return text.isEmpty ? nil : text
    }
}

/// A new session opened from a chain: Chain is preset (and not remembered for the
/// project) and the session joins the chain, under `parent` when one is given.
struct NewSessionInChain: Identifiable, Equatable {
    let chainSlug: String
    let parent: String?
    /// The repo the session starts in.
    let project: String
    var id: String { chainSlug + "/" + (parent ?? "") }
}

/// The `<chain>` block a chain session's first prompt starts with: the brief inline,
/// and a pointer to the shared context, which the agent reads only if it needs it.
func chainPromptBlock(name: String, parent: String?, brief: String?) -> String {
    var lines = ["<chain>", "name: \(name)"]
    if let parent { lines.append("parent: \(parent)") }
    if let brief = brief?.trimmingCharacters(in: .whitespacesAndNewlines), !brief.isEmpty {
        lines.append("brief:\n\(brief)")
    }
    lines.append("context: shared notes for this chain; read them with chain_notes kind=context if you need them.")
    lines.append("</chain>")
    return lines.joined(separator: "\n")
}

/// Hosts `NewSessionPopover` for `AppModel.newSessionInChain` (a sheet: the caller's
/// button is not the popover's anchor).
struct NewSessionInChainSheet: View {
    @Environment(AppModel.self) private var model
    let target: NewSessionInChain

    var body: some View {
        NewSessionPopover(project: target.project, projectName: (target.project as NSString).lastPathComponent,
                          inChain: target) { model.newSessionInChain = nil }
    }
}

/// "New session in <project>" (designs/new-session-popover.fig): one-line provider tiles
/// (⌘1…n), Model / Worktree / Chain rows, a prompt that takes images, Start ⌘⏎. Opened by
/// the project header's "+" and by ⌘⇧N for the selected session's project.
struct NewSessionPopover: View {
    @Environment(AppModel.self) private var model
    let project: String
    let projectName: String
    let inChain: NewSessionInChain?
    /// Where the session runs without a worktree; nil is the project's main checkout.
    /// ⌘⇧N passes the selected session's checkout, which may be a worktree.
    let checkout: String?
    /// Set in the New Session sheet: "More options…" swaps in the full form with these choices.
    let moreOptions: ((NewSessionDraft) -> Void)?
    /// Inside a container that pads and sizes it (the map's work composer): fill its width.
    let embedded: Bool
    let dismiss: () -> Void

    @State private var choice: NewSessionChoice
    @State private var orchestrator = true
    @State private var worktree = false
    @State private var skipPermissions = true
    @State private var prompt = ""
    @State private var attachments: [URL] = []
    @State private var pickingFiles = false
    @State private var dropTargeted = false
    @State private var promptMonitor: Any?
    @State private var started = false
    @State private var showPreview = false
    /// "Create chain “…”" was picked: the chain is made on Start, not before.
    @State private var newChainName: String?
    @State private var chainLookup = false
    @State private var chainQuery = ""
    @State private var chainHighlight = 0
    /// The project's remembered chain, kept as it was when this one is a preset.
    private let rememberedChain: String?
    private enum Field { case prompt, chain }
    @FocusState private var focus: Field?

    private var providers: [ProviderId] { model.pickableProviders }

    init(project: String, projectName: String, inChain: NewSessionInChain? = nil,
         checkout: String? = nil, moreOptions: ((NewSessionDraft) -> Void)? = nil,
         embedded: Bool = false, dismiss: @escaping () -> Void) {
        self.project = project
        self.projectName = projectName
        self.inChain = inChain
        self.checkout = checkout
        self.moreOptions = moreOptions
        self.embedded = embedded
        self.dismiss = dismiss
        var initial = NewSessionChoice.load(project: project)
        rememberedChain = initial.chain
        _orchestrator = State(initialValue: inChain == nil)
        if let inChain { initial.chain = inChain.chainSlug }
        _choice = State(initialValue: initial)
    }

    private var chainBlock: String? {
        guard let inChain, let chain = model.chains.active.first(where: { $0.slug == inChain.chainSlug }) else { return nil }
        let parent = inChain.parent.flatMap { p in model.sessions.first { $0.id == p } }
        return chainPromptBlock(name: chain.name, parent: parent.map { "\($0.title) (\($0.id))" }, brief: chain.brief)
    }

    private var isGit: Bool { model.folderGitState(project)?.git != false }
    private var models: [String] { AgentModelPicker.models(for: choice.provider) }
    private var selectedModel: String? { choice.models[choice.provider.rawValue] }
    private var effectiveWorktree: Bool { isGit && worktree }
    private var cwd: String { effectiveWorktree ? project : checkout ?? project }

    private var draft: NewSessionDraft {
        NewSessionDraft(provider: choice.provider, cwd: cwd, model: selectedModel, prompt: prompt,
                        attachments: attachments, worktree: effectiveWorktree, skipPermissions: skipPermissions, orchestrator: orchestrator)
    }

    /// The effective checkout, said before Start: "Codex in a new luma-core worktree".
    private var whereLabel: String {
        let agent = Providers.spec(for: choice.provider).label
        if effectiveWorktree { return "\(agent) in a new \(projectName) worktree" }
        if cwd == project { return "\(agent) in the \(projectName) checkout" }
        return "\(agent) in \((cwd as NSString).lastPathComponent)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New session in \(projectName)")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(Array(providers.enumerated()), id: \.element) { i, p in tile(p, key: i + 1) }
            }
            VStack(spacing: 0) {
                if !models.isEmpty {
                    row("Model") {
                        Menu(selectedModel ?? "CLI default") {
                            Button("CLI default") { choice.models[choice.provider.rawValue] = nil }
                            ForEach(models, id: \.self) { m in
                                Button(m) { choice.models[choice.provider.rawValue] = m }
                            }
                        }
                    }
                }
                row("Orchestrator") {
                    Toggle("Orchestrator", isOn: $orchestrator).toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .help("Use /o to plan and delegate project work to other agents.")
                }
                if isGit {
                    row("Worktree") {
                        Toggle("Worktree", isOn: $worktree).toggleStyle(.switch).controlSize(.small).labelsHidden()
                            .help("On: the session gets a new worktree. Off: it runs in the main checkout.")
                    }
                }
                row("Permissions") {
                    Menu(skipPermissions ? "Accept all" : "Ask") {
                        Button("Accept all") { skipPermissions = true }
                        Button("Ask") { skipPermissions = false }
                    }
                    .help("Accept all skips the CLI's permission prompts; Ask keeps them.")
                }
                if model.supportsChains { row("Join chain") { chainField } }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
            if chainLookup { chainList }
            promptBox
            if let inChain, let block = chainBlock {
                HStack(spacing: 4) {
                    let title = model.sessions.first { $0.id == inChain.parent }?.title ?? "parent"
                    Text("Under \(title) · starts with the brief")
                        .lineLimit(1).truncationMode(.middle)
                    Button(showPreview ? "Hide" : "Preview") { showPreview.toggle() }
                        .buttonStyle(.link).clickCursor()
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                if showPreview {
                    ScrollView { Text(block).font(.system(size: 10, design: .monospaced)).textSelection(.enabled) }
                        .frame(maxHeight: 120)
                }
            }
            if let moreOptions {
                Button("More options…") { moreOptions(draft) }
                    .buttonStyle(.link)
                    .keyboardShortcut("o", modifiers: .command)
                    .help("Folder, fan-out and resumable conversations, keeping these choices (⌘O)")
                    .clickCursor()
            }
            HStack {
                Text(whereLabel)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help("⌘1–\(providers.count) picks the provider; choices are remembered per project")
                Spacer()
                if moreOptions != nil {
                    Button("Cancel", action: dismiss).clickCursor()
                }
                Button("Start ⌘⏎", action: start)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(started)
                    .clickCursor()
            }
            if model.supportsChains && inChain == nil { startChainButton }
        }
        .padding(embedded ? 0 : 12)
        .frame(width: embedded ? nil : 320)
        .frame(maxWidth: embedded ? .infinity : nil, alignment: .leading)
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onAppear {
            worktree = model.worktreeDefault(forProject: project)
            if !providers.contains(choice.provider) { choice.provider = .claude }
            if inChain == nil { choice.chain = choice.chain(among: model.chains.active) }
            if let draft = model.newSessionDrafts.removeValue(forKey: project) { prompt = draft }
            DispatchQueue.main.async { focus = .prompt }
            installPromptMonitor()
        }
        .onDisappear {
            if let promptMonitor { NSEvent.removeMonitor(promptMonitor) }
            promptMonitor = nil
        }
        .fixesPopoverFirstClick(survivesAppSwitch: true)
    }

    private func tile(_ p: ProviderId, key: Int) -> some View {
        let selected = p == choice.provider
        return Button { choice.provider = p } label: {
            HStack(spacing: 6) {
                ProviderIcon(provider: p, size: 13, tint: selected ? .orange : .primary)
                Text(Providers.spec(for: p).label).font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.orange.opacity(0.12) : .clear))
            .background(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? Color.orange : Color.appHairline(0.14), lineWidth: selected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        // ⌘digit only: a bare digit is text in the prompt.
        .keyboardShortcut(KeyEquivalent(Character(String(key))), modifiers: .command)
        .clickCursor()
    }

    private func row(_ label: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            control().menuStyle(.borderlessButton).fixedSize()
        }
        .frame(minHeight: 22)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: Prompt

    private var promptBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty { AttachmentChips(urls: $attachments) }
            TextField("What should it work on? (optional)", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(2...8)
                .focused($focus, equals: .prompt)
                .multilineSubmit(onReturn: false, start)
            HStack {
                Button { pickingFiles = true } label: { Image(systemName: "paperclip") }
                    .buttonStyle(.borderless)
                    .help("Attach images (or paste / drop them)")
                    .accessibilityLabel("Attach images")
                    .clickCursor()
                    .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image],
                                  allowsMultipleSelection: true) { result in
                        if case let .success(urls) = result { _ = attach(urls) }
                    }
                Spacer()
                Text("⏎ new line").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(dropTargeted ? Color.accentColor : Color.appHairline(0.14)))
        .dropDestination(for: URL.self) { urls, _ in attach(urls) } isTargeted: { dropTargeted = $0 }
    }

    /// Adds the image files among `urls`; true when any was new.
    private func attach(_ urls: [URL]) -> Bool {
        let images = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
        let before = attachments.count
        attachments = AssistantChatView.adding(images, to: attachments)
        return attachments.count > before
    }

    /// ⌘V in the prompt: image data (saved to a temp PNG) or copied image files become
    /// chips; text falls through to the field.
    private func installPromptMonitor() {
        guard promptMonitor == nil else { return }
        promptMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard focus == .prompt, let window = event.window, window.isKeyWindow else { return event }
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            return attach(AssistantChatView.pastedFiles(from: .general)) ? nil : event
        }
    }

    // MARK: Chain lookup

    private enum ChainPick: Hashable { case chain(String), create(String), none }

    private var chainLabel: String {
        if let newChainName { return "\(newChainName) (new)" }
        return model.chains.active.first { $0.slug == choice.chain }?.name ?? "None"
    }

    @ViewBuilder private var chainField: some View {
        if chainLookup {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find or create", text: $chainQuery)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .chain)
                    .onSubmit { if chainPicks.indices.contains(chainHighlight) { pick(chainPicks[chainHighlight]) } }
                    .onKeyPress(.downArrow) { chainHighlight = min(chainHighlight + 1, chainPicks.count - 1); return .handled }
                    .onKeyPress(.upArrow) { chainHighlight = max(chainHighlight - 1, 0); return .handled }
                    .onKeyPress(.escape) { closeChainLookup(); return .handled }
                    .onChange(of: chainQuery) { _, _ in chainHighlight = 0 }
            }
            .font(.system(size: 12))
            .frame(width: 160)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor))
        } else {
            Button {
                chainLookup = true
                DispatchQueue.main.async { focus = .chain }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    Text(chainLabel).lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 12))
                .frame(maxWidth: 160)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.appHairline(0.06)))
            }
            .buttonStyle(.plain)
            .clickCursor()
        }
    }

    /// Active chains whose name contains the query, then "Create chain" for a name no
    /// chain has, then None.
    private var chainPicks: [ChainPick] {
        let q = chainQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let active = model.chains.active
        var picks = (q.isEmpty ? active : active.filter { $0.name.localizedCaseInsensitiveContains(q) })
            .map { ChainPick.chain($0.slug) }
        if !q.isEmpty, !active.contains(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) {
            picks.append(.create(q))
        }
        picks.append(.none)
        return picks
    }

    private var chainList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(chainPicks.enumerated()), id: \.element) { i, p in
                Button { pick(p) } label: {
                    pickLabel(p)
                        .font(.system(size: 12))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(i == chainHighlight ? Color.accentColor.opacity(0.25) : .clear))
                }
                .buttonStyle(.plain)
                .clickCursor()
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
    }

    @ViewBuilder private func pickLabel(_ p: ChainPick) -> some View {
        switch p {
        case .chain(let slug):
            Label(model.chains.active.first { $0.slug == slug }?.name ?? slug, systemImage: "link")
        case .create(let name):
            Label("Create chain “\(name)”", systemImage: "plus").foregroundStyle(.green)
        case .none:
            Label("None", systemImage: "xmark").foregroundStyle(.secondary)
        }
    }

    private func pick(_ p: ChainPick) {
        switch p {
        case .chain(let slug): choice.chain = slug; newChainName = nil
        case .create(let name): choice.chain = nil; newChainName = name
        case .none: choice.chain = nil; newChainName = nil
        }
        closeChainLookup()
    }

    private func closeChainLookup() {
        chainLookup = false
        chainQuery = ""
        chainHighlight = 0
        focus = .prompt
    }

    // MARK: Start

    /// juancode-hd99.7: hand the project and draft to Start chain; it dispatches nothing here.
    private var startChainButton: some View {
        Button {
            model.startChain(fromPopoverGoal: prompt, project: project)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(prompt.isEmpty ? "Start a chain…" : "Start a chain from this goal…")
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(SidebarStyle.chainBlue)
                Text("An orchestrator plans and assigns tickets.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(SidebarStyle.chainFill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(started)
        .help("Open Start chain with this project and goal; nothing starts until you confirm")
        .clickCursor()
    }

    private func start() {
        guard !started else { return }
        started = true
        let choice = choice, worktree = effectiveWorktree, project = project, newChainName = newChainName
        let inChain = inChain, cwd = cwd, skipPermissions = skipPermissions
        var text = NewSessionDraft.initialInput(prompt: prompt, attachments: attachments) ?? ""
        if let block = chainBlock, !orchestrator || !text.isEmpty {
            text = text.isEmpty ? block : block + "\n\n" + text
        }
        var remembered = choice
        if inChain != nil { remembered.chain = rememberedChain }
        NewSessionChoice.save(remembered, project: project)
        NewSessionChoice.rememberProvider(choice.provider)
        if isGit { model.setWorktreeDefault(worktree, forProject: project) }
        Task {
            var chain = choice.chain
            if let newChainName {
                // On failure the session still starts, outside any chain (the error shows).
                chain = await model.createChain(named: newChainName)
                if let chain, inChain == nil {
                    remembered.chain = chain
                    NewSessionChoice.save(remembered, project: project)
                }
            }
            guard let session = await model.create(
                provider: choice.provider, cwd: cwd, skipPermissions: skipPermissions,
                isolateWorktree: worktree, initialInput: text.isEmpty ? nil : text, select: true,
                model: choice.models[choice.provider.rawValue], orchestrator: orchestrator,
                // The daemon records the parent and puts the session in the parent's chain.
                fromSessionId: inChain?.parent) else { return }
            if let chain { await model.setChain(chain, for: .session, ref: session.id) }
        }
        dismiss()
    }
}
