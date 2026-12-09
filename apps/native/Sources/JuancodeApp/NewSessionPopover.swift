import JuancodeCore
import SwiftUI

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

    /// The remembered chain, only while it is still active.
    func chain(among active: [Chain]) -> String? {
        chain.flatMap { slug in active.contains { $0.slug == slug } ? slug : nil }
    }
}

/// A new session opened from a chain: Chain is preset (and not remembered for the
/// project) and the session joins the chain under `parent`.
struct NewSessionInChain: Identifiable, Equatable {
    let chainSlug: String
    let parent: String
    var id: String { chainSlug + "/" + parent }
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
        if let parent = model.sessions.first(where: { $0.id == target.parent }) {
            let project = model.repoRoot(forSession: parent)
            NewSessionPopover(project: project, projectName: (project as NSString).lastPathComponent,
                              inChain: target) { model.newSessionInChain = nil }
        }
    }
}

/// "New session in <project>" (sidebar design, state E): provider tiles (keys 1…n),
/// Model / Where / Chain rows, an optional prompt, Start ⏎. Opened by the project
/// header's "+" and by ⌘⇧N for the selected session's project.
struct NewSessionPopover: View {
    @Environment(AppModel.self) private var model
    let project: String
    let projectName: String
    let inChain: NewSessionInChain?
    let dismiss: () -> Void

    @State private var choice: NewSessionChoice
    @State private var worktree = false
    @State private var prompt = ""
    @State private var started = false
    @State private var showPreview = false
    /// The project's remembered chain, kept as it was when this one is a preset.
    private let rememberedChain: String?
    @FocusState private var keysFocused: Bool

    private let providers = ProviderId.allCases

    init(project: String, projectName: String, inChain: NewSessionInChain? = nil,
         dismiss: @escaping () -> Void) {
        self.project = project
        self.projectName = projectName
        self.inChain = inChain
        self.dismiss = dismiss
        var initial = NewSessionChoice.load(project: project)
        rememberedChain = initial.chain
        if let inChain { initial.chain = inChain.chainSlug }
        _choice = State(initialValue: initial)
    }

    private var chainBlock: String? {
        guard let inChain, let chain = model.chains.active.first(where: { $0.slug == inChain.chainSlug }) else { return nil }
        let parent = model.sessions.first { $0.id == inChain.parent }
        return chainPromptBlock(name: chain.name, parent: parent.map { "\($0.title) (\($0.id))" }, brief: chain.brief)
    }

    private var isGit: Bool { model.folderGitState(project)?.git != false }
    private var models: [String] { AgentModelPicker.models(for: choice.provider) }
    private var selectedModel: String? { choice.models[choice.provider.rawValue] }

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
                if isGit {
                    row("Where") {
                        Menu(worktree ? "New worktree" : "Main checkout") {
                            Button("Main checkout") { worktree = false }
                            Button("New worktree") { worktree = true }
                        }
                    }
                }
                if model.supportsChains {
                    row("Chain") {
                        Menu(model.chains.active.first { $0.slug == choice.chain }?.name ?? "None") {
                            Button("None") { choice.chain = nil }
                            ForEach(model.chains.active) { c in Button(c.name) { choice.chain = c.slug } }
                        }
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
            TextField("What should it work on? (optional)", text: $prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
                .onSubmit(start)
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
            HStack {
                Text("1–\(providers.count) switch · remembers last per project")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button("Start ⏎", action: start)
                    .keyboardShortcut(.defaultAction)
                    .disabled(started)
                    .clickCursor()
            }
        }
        .padding(12)
        .frame(width: 300)
        // Keys land here until the prompt field takes focus; there digits are text.
        .focusable()
        .focused($keysFocused)
        .focusEffectDisabled()
        .onKeyPress(characters: .decimalDigits) { press in
            guard let n = Int(press.characters), (1...providers.count).contains(n) else { return .ignored }
            choice.provider = providers[n - 1]
            return .handled
        }
        .onKeyPress(.return) { start(); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onAppear {
            worktree = model.worktreeDefault(forProject: project)
            if inChain == nil { choice.chain = choice.chain(among: model.chains.active) }
            keysFocused = true
        }
        .fixesPopoverFirstClick()
    }

    private func tile(_ p: ProviderId, key: Int) -> some View {
        let selected = p == choice.provider
        return Button { choice.provider = p } label: {
            VStack(spacing: 4) {
                ProviderIcon(provider: p, size: 16, tint: selected ? .orange : .primary)
                Text(Providers.spec(for: p).label).font(.system(size: 11, weight: .medium)).lineLimit(1)
                Text("\(key)").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? Color.orange : Color.appHairline(0.14), lineWidth: selected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private func row(_ label: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            control().menuStyle(.borderlessButton).fixedSize()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func start() {
        guard !started else { return }
        started = true
        let choice = choice, worktree = isGit && worktree, project = project
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if let block = chainBlock { text = text.isEmpty ? block : block + "\n\n" + text }
        var remembered = choice
        if inChain != nil { remembered.chain = rememberedChain }
        NewSessionChoice.save(remembered, project: project)
        if isGit { model.setWorktreeDefault(worktree, forProject: project) }
        Task {
            guard let session = await model.create(
                provider: choice.provider, cwd: project, skipPermissions: true,
                isolateWorktree: worktree, initialInput: text.isEmpty ? nil : text, select: true,
                model: choice.models[choice.provider.rawValue],
                // The daemon records the parent and puts the session in the parent's chain.
                fromSessionId: inChain?.parent) else { return }
            if let slug = choice.chain { await model.setChain(slug, for: .session, ref: session.id) }
        }
        dismiss()
    }
}
