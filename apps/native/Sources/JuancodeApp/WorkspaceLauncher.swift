import AppKit
import SwiftUI
import UniformTypeIdentifiers
import JuancodeClient
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

@MainActor @Observable
final class WorkspaceEntryModel {
    enum Surface { case launcher, quick, quickOptions }
    var surface: Surface?
    private let worktreeDefault: (String) -> Bool
    private let rememberedProvider: () -> ProviderId
    init(worktreeDefault: @escaping (String) -> Bool = { _ in true },
         rememberedProvider: @escaping () -> ProviderId = { .claude }) {
        self.worktreeDefault = worktreeDefault
        self.rememberedProvider = rememberedProvider
    }

    var project: String? {
        didSet { if project != oldValue { resetCheckout() } }
    }

    func resetCheckout() {
        existingCheckout = nil
        branch = ""
        base = ""
        checkoutMode = project.map(worktreeDefault) == false ? .current : .new
    }

    func matches(_ candidates: [String]) -> [String] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let paths = Set(candidates).sorted()
        guard !term.isEmpty else {
            var seen = Set<String>()
            return candidates.filter { seen.insert($0).inserted }
        }
        let byPath = term.contains("/")
        return paths.compactMap { path -> (Int, Int, String)? in
            let name = (byPath ? path : (path as NSString).lastPathComponent).lowercased()
            guard name.contains(term) else { return nil }
            return (name.hasPrefix(term) ? 0 : 1, name.count, path)
        }.sorted(by: <).map(\.2)
    }
    var query = ""
    var configuringProject: Bool { surface == .launcher && project != nil }
    var firstMessage = ""
    var attachments: [URL] = []
    var chain: String?
    var searchingChains = false

    func chooseProject(_ path: String?) {
        project = path
        chain = nil
        searchingChains = false
        focusToken &+= 1
    }

    func chooseCheckout(_ path: String?, for project: String, choices: [String]) {
        // A picker from the previous project can still deliver a selection update.
        guard self.project == project, path.map(choices.contains) ?? true else { return }
        existingCheckout = path
        checkoutMode = path == nil ? .current : .existing
    }

    func searchChains(_ searching: Bool) {
        searchingChains = searching
        focusToken &+= 1
    }

    func selectProvider(_ provider: ProviderId) {
        guard self.provider != provider else { return }
        self.provider = provider
        agentModel = nil
    }

    func setWorktree(_ enabled: Bool) {
        checkoutMode = enabled ? .new : .current
        existingCheckout = nil
    }

    var text = ""
    var provider: ProviderId = .claude
    var agentModel: String?
    var branch = ""
    var base = ""
    var checkoutMode: WorkspaceCheckout.Mode = .new
    var checkout: WorkspaceCheckout {
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkspaceCheckout(mode: checkoutMode, path: checkoutMode == .existing ? existingCheckout : nil,
            branch: checkoutMode == .new && !branch.isEmpty ? branch : nil,
            base: checkoutMode == .new && !base.isEmpty ? base : nil)
    }
    var routing = false
    var creating = false
    var started = false
    var existingCheckout: String?
    @ObservationIgnored weak var previousResponder: NSResponder?
    var focusToken = 0
    let requests = WorkspaceRequestModel()

    func open(_ surface: Surface, project: String? = nil) {
        guard !creating else { return }
        LocalAnalytics.track("launcher.open.\(surface)")
        if self.surface == nil { previousResponder = NSApp?.keyWindow?.firstResponder }
        if self.project == project && self.surface == nil && text.isEmpty { resetCheckout() }
        // A kept draft keeps its provider; otherwise start on the last one used.
        if self.surface == nil && text.isEmpty && firstMessage.isEmpty && attachments.isEmpty {
            selectProvider(rememberedProvider())
        }
        self.project = project
        started = false
        searchingChains = false
        chain = nil
        query = ""
        self.surface = surface
        focusToken &+= 1
    }
}

extension AppModel {
    /// Launcher choices follow the sidebar's session universe, not Linear's workspace filter.
    var launcherProjects: [String] {
        // A paired Mac's projects are its sessions' folders and its home; this Mac's
        // saved order and design folders are paths on this disk (juancode-5gf0.6).
        let paths = coreSelection.remoteHost == nil
            ? sidebarUniverse.map(\.cwd) + projectOrder + designProjects
            : sidebarUniverse.map(\.cwd) + (remoteHostInfo?.home.map { [$0] } ?? [])
        func canonical(_ cwd: String) -> String {
            var path = cwd
            while path.count > 1 {
                if let root = worktreeRepoRoots[path] { return root }
                let folded = projectCwd(for: path)
                if folded != path { return folded }
                path = (path as NSString).deletingLastPathComponent
            }
            return cwd
        }
        var latest: [String: Int] = [:]
        for session in sidebarUniverse {
            let project = canonical(session.cwd)
            latest[project] = max(latest[project] ?? 0, session.updatedAt)
        }
        return Set(paths.map(canonical)).filter { $0 != OraclePaths.controlDir }.sorted {
            let lhs = latest[$0] ?? 0, rhs = latest[$1] ?? 0
            return lhs == rhs ? $0 < $1 : lhs > rhs
        }
    }
}

/// Shell-owned so a project header disappearing cannot discard an in-flight draft.
struct WorkspaceEntryHost: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    private var entry: WorkspaceEntryModel { model.workspaceEntry }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if entry.surface == .launcher || entry.surface == .quickOptions {
                WorkspaceTheme.canvas.opacity(0.65).ignoresSafeArea()
                    .onTapGesture { close() }
                WorkspaceLauncherView(close: close, start: entry.surface == .quickOptions ? submit : start)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entry.surface == .quick {
                WorkspaceQuickInput(close: close, submit: submit)
                    .padding(20)
            }
        }
        .onChange(of: model.showingJumpPalette) { _, showing in
            if !showing, entry.surface != nil { entry.focusToken &+= 1 }
        }
    }

    private func close() {
        guard !entry.creating else { return }
        entry.surface = nil
        if let responder = entry.previousResponder, NSApp.keyWindow?.makeFirstResponder(responder) == true { return }
        model.focusTerminal()
    }

    private func start() {
        guard !entry.creating, !entry.started, !entry.searchingChains else { return }
        guard let project = entry.project else {
            entry.started = true
            close()
            oracle.newAssistantChat(provider: entry.provider)
            return
        }
        guard let input = NewSessionDraft.initialInput(prompt: entry.firstMessage, attachments: entry.attachments) else { return }
        entry.started = true
        entry.creating = true
        let checkout = model.folderGitState(project)?.git == false
            ? WorkspaceCheckout(mode: .current) : entry.checkout
        let chain = model.supportsChains ? entry.chain : nil
        let provider = entry.provider, agentModel = entry.agentModel
        let isolate = checkout.mode == .new
        Task {
            await model.create(provider: provider, cwd: project,
                skipPermissions: true, isolateWorktree: isolate, initialInput: input, select: true,
                model: agentModel, orchestrator: true, worktreeName: checkout.branch,
                checkout: checkout, chain: chain) {
                NewSessionChoice.rememberProvider(provider)
                entry.firstMessage = ""
                entry.attachments = []
                entry.surface = nil
            }
            finishCreate()
            if let pending = model.pendingReclaim {
                model.pendingReclaim = AppModel.PendingReclaim(confirm: pending.confirm) {
                    entry.creating = true
                    await pending.retry()
                    finishCreate()
                }
            }
        }
    }

    private func finishCreate() {
        entry.creating = false
        entry.started = false
        if entry.surface == nil { model.focusTerminal() }
        else { entry.focusToken &+= 1 }
    }

    private func submit() {
        guard !entry.creating, !entry.routing, !entry.requests.busy, !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entry.routing = true
        let input = WorkspaceRequestInput(project: entry.project ?? OraclePaths.controlDir,
            text: entry.text, provider: entry.provider, model: entry.agentModel, worktree: entry.checkoutMode == .new, checkout: entry.checkout)
        Task {
            defer { entry.routing = false }
            if entry.requests.pending != nil { await entry.requests.checkReceipt() }
            else { await entry.requests.submit(input) }
            if let result = entry.requests.takeResult(), let sessionId = result.sessionId {
                NewSessionChoice.rememberProvider(input.provider)
                entry.text = ""
                entry.surface = nil
                model.selectSidebarSession(sessionId)
                model.focusTerminal()
            }
        }
    }
}

private struct WorkspaceLauncherView: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    let start: () -> Void
    @State private var searchFocused = false
    @State private var projectHighlight = 0
    @State private var choosingRoutingProject = false
    @State private var showOptions = false
    @FocusState private var promptFocused: Bool
    @State private var pickingFiles = false
    @State private var dropTargeted = false
    private var entry: WorkspaceEntryModel { model.workspaceEntry }
    private var routing: Bool { entry.surface == .quickOptions }
    private var isGit: Bool { entry.project.flatMap { model.folderGitState($0)?.git } != false }
    private var projects: [String] {
        let matches = entry.matches(model.launcherProjects)
        var directory: ObjCBool = false
        if entry.query.hasPrefix("/"), !matches.contains(entry.query),
           FileManager.default.fileExists(atPath: entry.query, isDirectory: &directory), directory.boolValue {
            return [entry.query] + matches
        }
        return matches
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if entry.configuringProject || (routing && !choosingRoutingProject) {
                    WorkspaceIconButton(label: "Back to project search", systemImage: "chevron.left") {
                        if routing { choosingRoutingProject = true }
                        else { entry.chooseProject(nil) }
                    }
                    .disabled(entry.creating)
                }
                Text(entry.project.map { ($0 as NSString).lastPathComponent } ?? "New session")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                WorkspaceIconButton(label: "Close new session", systemImage: "xmark", action: close)
            }
            if entry.configuringProject || (routing && !choosingRoutingProject) { configuration }
            else { projectSearch }
        }
        .padding(22).frame(width: 480)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(WorkspaceTheme.border) }
        .onExitCommand { entry.searchingChains ? entry.searchChains(false) : close() }
        .onAppear { model.loadWorktrees() }
        .onChange(of: entry.project, initial: true) { _, project in
            if let project { model.loadFolderGitState(project) }
        }
    }

    private var projectSearch: some View {
        @Bindable var entry = entry
        let results = projects
        return VStack(alignment: .leading, spacing: 8) {
            PickerPromptField(text: $entry.query, placeholder: "Search projects…", focusToken: entry.focusToken,
                              onSubmit: {
                                  if results.indices.contains(projectHighlight) {
                                      chooseProject(results[projectHighlight])
                                  } else if entry.query.isEmpty { start() }
                              }, onCancel: close, onMove: {
                                  projectHighlight = max(0, min(results.count - 1, projectHighlight + $0))
                              }, projectSearchFocus: $searchFocused)
                .frame(height: 17).padding(10).workspaceField(isFocused: searchFocused)
                .onChange(of: entry.query) { _, _ in projectHighlight = 0 }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(results.enumerated()), id: \.element) { index, path in
                            Button { chooseProject(path) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder").foregroundStyle(WorkspaceTheme.accent)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text((path as NSString).lastPathComponent).fontWeight(.semibold)
                                        Text(path).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                                    }
                                    .lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                }
                                .padding(10).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(projectHighlight == index ? WorkspaceTheme.selection : .clear,
                                        in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }
                .frame(maxHeight: 150)
                // Scroll by the ForEach's own path id: a second `.id(index)` on the row made the
                // LazyVStack keep drawing old rows for reused indices (juancode-r2uf).
                .onChange(of: projectHighlight) { _, index in
                    if results.indices.contains(index) { proxy.scrollTo(results[index]) }
                }
            }
            if entry.query.isEmpty {
                if routing {
                    Button("Use Oracle") { chooseProject(nil) }.buttonStyle(WorkspaceButtonStyle(role: .quiet))
                } else {
                    HStack {
                        Button("Start Oracle", action: start).buttonStyle(WorkspaceButtonStyle(role: .quiet))
                        Menu("Provider") {
                            ForEach(model.pickableProviders, id: \.self) { provider in
                                Button(Providers.spec(for: provider).label) { entry.selectProvider(provider) }
                            }
                        }
                        .fixedSize()
                    }
                }
            }
        }
        .onAppear { projectHighlight = 0 }
    }

    private func chooseProject(_ path: String?) {
        entry.chooseProject(path)
        choosingRoutingProject = false
    }

    private var configuration: some View {
        @Bindable var entry = entry
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                ForEach(Array(model.pickableProviders.enumerated()), id: \.element) { index, provider in
                    WorkspaceButton(role: entry.provider == provider ? .selected : .secondary) {
                        entry.selectProvider(provider)
                    } label: {
                        HStack(spacing: 4) {
                            ProviderIcon(provider: provider, size: 14, tint: .primary)
                            Text("\(promptFocused || entry.searchingChains ? "⌘" : "")\(index + 1)")
                                .monospacedDigit()
                        }
                    }
                    .accessibilityLabel(Providers.spec(for: provider).label)
                    .accessibilityAddTraits(entry.provider == provider ? .isSelected : [])
                    .help("\(Providers.spec(for: provider).label) (\(index + 1) or ⌘\(index + 1))")
                }
            }
            HStack {
                if let project = entry.project, isGit {
                    Toggle(isOn: Binding(
                        get: { entry.checkoutMode == .new },
                        set: {
                            entry.setWorktree($0)
                            model.setWorktreeDefault($0, forProject: project)
                        }
                    )) {
                        Text(promptFocused || entry.searchingChains ? "New worktree · ⌘W" : "New worktree · W")
                    }
                    .toggleStyle(.switch).controlSize(.small)
                        .help("Toggle new worktree (W or ⌘W)")
                }
                Spacer()
                if !routing, model.supportsChains {
                    WorkspaceButton(role: .quiet) { entry.searchChains(!entry.searchingChains) } label: {
                        Label(entry.chain.flatMap { model.chains[$0]?.name } ?? "Attach to chain",
                              systemImage: "link")
                            .lineLimit(1)
                    }
                    .help("Find a chain (⌘F)")
                }
            }
            if entry.searchingChains {
                WorkspaceChainPicker()
            } else if !routing {
                VStack(alignment: .leading, spacing: 6) {
                    if !entry.attachments.isEmpty { AttachmentChips(urls: $entry.attachments) }
                    TextField("First message…", text: $entry.firstMessage, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(3...8)
                        .focused($promptFocused)
                        .multilineSubmit(onReturn: false, start)
                        .onAppear { promptFocused = true }
                        .onChange(of: entry.focusToken) { _, _ in promptFocused = true }
                    HStack {
                        Button { pickingFiles = true } label: { Image(systemName: "paperclip") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Attach files")
                            .help("Attach local files (or drop them here)")
                            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item],
                                          allowsMultipleSelection: true) { result in
                                if case let .success(urls) = result { _ = attach(urls) }
                            }
                        Spacer()
                        Text("↵ new line · ⌘↵ send").font(.system(size: 10))
                            .foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
                .padding(10).workspaceField(isFocused: promptFocused || dropTargeted)
                .dropDestination(for: URL.self) { urls, _ in attach(urls) }
                    isTargeted: { dropTargeted = $0 }
            }
            DisclosureGroup("More options", isExpanded: $showOptions) { options }
            if routing { WorkspaceRequestReceipt() }
            HStack {
                Spacer()
                Button(routing ? "Send request" : "Send ⌘↵", action: start)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(WorkspaceButtonStyle(role: .primary))
                    .disabled(routing
                        ? entry.requests.busy || entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        : entry.searchingChains || NewSessionDraft.initialInput(prompt: entry.firstMessage, attachments: entry.attachments) == nil)
            }
        }
        .disabled(entry.creating)
    }

    private func attach(_ urls: [URL]) -> Bool {
        let before = entry.attachments.count
        entry.attachments = AssistantChatView.adding(urls, to: entry.attachments)
        return entry.attachments.count > before
    }

    private var options: some View {
        @Bindable var entry = entry
        return VStack(alignment: .leading, spacing: 8) {
            AgentModelPicker(provider: entry.provider, selection: $entry.agentModel)
                .id(entry.provider)
            if let project = entry.project, isGit {
                let trees = model.worktreeGroups.filter { $0.main.path == project }.flatMap(\.children)
                if entry.checkoutMode != .new && !trees.isEmpty {
                    Picker("Checkout", selection: Binding(
                        get: { entry.existingCheckout },
                        set: {
                            entry.chooseCheckout($0, for: project, choices: trees.map(\.path))
                        }
                    )) {
                        Text("Current · \(project)").tag(String?.none)
                        ForEach(trees, id: \.path) { Text($0.path).tag(Optional($0.path)) }
                    }
                }
                if entry.checkoutMode == .new {
                    TextField("Branch · automatic", text: $entry.branch)
                        .textFieldStyle(.plain).padding(8).workspaceField(isFocused: false)
                    TextField("Base · repository default", text: $entry.base)
                        .textFieldStyle(.plain).padding(8).workspaceField(isFocused: false)
                }
                Button("Reset defaults") {
                    entry.selectProvider(NewSessionChoice.lastProvider(among: model.pickableProviders))
                    entry.agentModel = nil
                    model.setWorktreeDefault(model.worktreeDefaultAll, forProject: project)
                    entry.resetCheckout()
                }
                .buttonStyle(WorkspaceButtonStyle(role: .quiet))
            }
        }
        .padding(.top, 8)
    }
}

private struct WorkspaceChainPicker: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var highlight = 0
    private var entry: WorkspaceEntryModel { model.workspaceEntry }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = model.chains.chains.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) }
        let choices: [Chain?] = matches.filter(\.isActive).map(Optional.some)
            + matches.filter { !$0.isActive }.map(Optional.some) + (term.isEmpty ? [nil] : [])
        return VStack(alignment: .leading, spacing: 6) {
            PickerPromptField(text: $query, placeholder: "Search chains…", focusToken: entry.focusToken,
                              onSubmit: { if choices.indices.contains(highlight) { pick(choices[highlight]) } },
                              onCancel: { entry.searchChains(false) },
                              onMove: { highlight = max(0, min(choices.count - 1, highlight + $0)) })
                .frame(height: 17).padding(8).workspaceField(isFocused: true)
                .onChange(of: query) { _, _ in highlight = 0 }
            if choices.isEmpty {
                Text("No matching chains").foregroundStyle(WorkspaceTheme.secondary)
            } else {
                chainResults(choices)
            }
        }
    }

    private func chainResults(_ choices: [Chain?]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(choices.indices, id: \.self) { index in
                        let chain = choices[index]
                        Button { pick(chain) } label: {
                            HStack {
                                Text(chain?.name ?? "No chain").lineLimit(1)
                                Spacer()
                                if chain?.isActive == false {
                                    Text("Closed").foregroundStyle(WorkspaceTheme.secondary)
                                }
                            }
                            .padding(6).contentShape(Rectangle())
                            .background(highlight == index ? WorkspaceTheme.selection : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
            }
            .frame(maxHeight: 128)
            .onChange(of: highlight) { _, index in proxy.scrollTo(index) }
        }
    }

    private func pick(_ chain: Chain?) {
        entry.chain = chain?.slug
        entry.searchChains(false)
    }
}

private struct WorkspaceQuickInput: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    let submit: () -> Void
    @FocusState private var focused: Bool
    var body: some View {
        @Bindable var entry = model.workspaceEntry
        VStack(alignment: .leading, spacing: 6) {
            TextField("What needs doing?", text: $entry.text)
                .textFieldStyle(.plain).padding(10).workspaceField(isFocused: focused)
                .focused($focused).onSubmit(submit)
                .disabled(entry.requests.pending != nil || entry.requests.busy)
            Button("Provider and worktree…") { entry.surface = .quickOptions }
                .buttonStyle(WorkspaceButtonStyle(role: .quiet))
            WorkspaceRequestReceipt()
        }
        .padding(4).frame(width: 370)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 8))
        .onExitCommand(perform: close)
        .onAppear { focused = true }
        .onChange(of: entry.focusToken) { _, _ in focused = true }
        .onChange(of: model.showingJumpPalette) { _, showing in if showing { focused = false } }
    }
}

private struct WorkspaceRequestReceipt: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let requests = model.workspaceEntry.requests
        if let message = requests.message { Text(message).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.attention) }
        if let pending = requests.pending {
            Text("\(pending.project) · \(pending.requestId)").font(.system(size: 10)).textSelection(.enabled)
            Button("Check request receipt") {
                Task {
                    await requests.checkReceipt()
                    if let result = requests.takeResult(), let sessionId = result.sessionId {
                        model.workspaceEntry.text = ""
                        model.workspaceEntry.surface = nil
                        model.selectSidebarSession(sessionId)
                        model.focusTerminal()
                    }
                }
            }.buttonStyle(WorkspaceButtonStyle()).disabled(requests.busy)
        }
    }
}
