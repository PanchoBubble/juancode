import AppKit
import SwiftUI
import JuancodeCore
import JuancodeDesktop
import JuancodeServices

@MainActor @Observable
final class WorkspaceEntryModel {
    enum Surface { case launcher, quick }
    var surface: Surface?
    private let worktreeDefault: (String) -> Bool
    init(worktreeDefault: @escaping (String) -> Bool = { _ in true }) {
        self.worktreeDefault = worktreeDefault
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
        guard !term.isEmpty else { return paths }
        let byPath = term.contains("/")
        return paths.compactMap { path -> (Int, Int, String)? in
            let name = (byPath ? path : (path as NSString).lastPathComponent).lowercased()
            guard name.contains(term) else { return nil }
            return (name.hasPrefix(term) ? 0 : 1, name.count, path)
        }.sorted(by: <).map(\.2)
    }
    var query = ""
    var text = ""
    var provider: ProviderId = .codex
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
        if self.surface == nil { previousResponder = NSApp.keyWindow?.firstResponder }
        if self.project == project && self.surface == nil && text.isEmpty { resetCheckout() }
        self.project = project
        started = false
        query = ""
        self.surface = surface
        focusToken &+= 1
    }
}

/// Shell-owned so a project header disappearing cannot discard an in-flight draft.
struct WorkspaceEntryHost: View {
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    private var entry: WorkspaceEntryModel { model.workspaceEntry }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if entry.surface == .launcher {
                WorkspaceTheme.canvas.opacity(0.65).ignoresSafeArea()
                    .onTapGesture { close() }
                WorkspaceLauncherView(close: close, start: entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? start : submit)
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
        guard !entry.creating, !entry.started, entry.requests.pending == nil else { return }
        guard let project = entry.project else {
            entry.started = true
            close()
            oracle.newAssistantChat(provider: entry.provider)
            return
        }
        entry.started = true
        entry.creating = true
        let cwd = project
        let checkout = entry.checkout
        let provider = entry.provider, agentModel = entry.agentModel
        let isolate = checkout.mode == .new
        Task {
            let session = await model.create(provider: provider, cwd: cwd,
                skipPermissions: true, isolateWorktree: isolate, select: true,
                model: agentModel, worktreeName: checkout.branch, checkout: checkout)
            entry.creating = false
            entry.started = false
            if session != nil { entry.surface = nil; model.focusTerminal() }
        }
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
    @State private var focused = false
    @State private var showOptions = false
    private var entry: WorkspaceEntryModel { model.workspaceEntry }
    private var projects: [String] {
        entry.matches(model.trackableFolders + model.projectOrder + model.designProjects)
    }

    private var typedProject: String? {
        var directory: ObjCBool = false
        guard entry.query.hasPrefix("/"), FileManager.default.fileExists(atPath: entry.query, isDirectory: &directory), directory.boolValue else { return nil }
        return entry.query
    }

    var body: some View {
        @Bindable var entry = entry
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("New session").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("⇧⌘N").foregroundStyle(WorkspaceTheme.secondary)
                WorkspaceIconButton(label: "Close new session", systemImage: "xmark", action: close)
            }
            PickerPromptField(text: $entry.query, placeholder: "Search projects…", focusToken: entry.focusToken,
                              onSubmit: selectFirstOrStart, onCancel: close, onMove: moveProject,
                              projectSearchFocus: $focused)
                .frame(height: 17).padding(10).workspaceField(isFocused: focused)
            if entry.query.isEmpty {
                if let project = entry.project {
                    projectRow(project, title: (project as NSString).lastPathComponent, subtitle: project)
                } else {
                    projectRow(nil, title: "Oracle", subtitle: "Route a request to existing or new work")
                    HStack {
                        Text("Recent").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                        ForEach(Array(projects.prefix(3)), id: \.self) { path in
                            Button((path as NSString).lastPathComponent) { entry.project = path }
                                .buttonStyle(WorkspaceButtonStyle(role: .quiet))
                        }
                    }
                }
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(projects, id: \.self) { path in
                            projectRow(path, title: (path as NSString).lastPathComponent, subtitle: path)
                        }
                        if let path = typedProject, !projects.contains(path) {
                            projectRow(path, title: (path as NSString).lastPathComponent, subtitle: path)
                        }
                    }
                }.frame(maxHeight: 150)
            }
            if entry.project != nil || showOptions {
                HStack(alignment: .top, spacing: 12) {
                    Picker("Provider", selection: $entry.provider) {
                        ForEach(ProviderId.pickable, id: \.self) { Text(Providers.spec(for: $0).label).tag($0) }
                    }
                    if entry.project != nil { AgentModelPicker(provider: entry.provider, selection: $entry.agentModel) }
                }
                .onChange(of: entry.provider) { _, _ in entry.agentModel = nil }
                if let project = entry.project {
                    Toggle("New worktree", isOn: Binding(
                        get: { entry.checkoutMode == .new },
                        set: { on in
                            model.setWorktreeDefault(on, forProject: project)
                            entry.checkoutMode = on ? .new : .current
                            entry.existingCheckout = nil
                        }
                    )).toggleStyle(.switch).controlSize(.small)
                    let trees = model.worktreeGroups.filter { $0.main.path == project }.flatMap(\.children)
                    if entry.checkoutMode != .new && !trees.isEmpty {
                        Picker("Checkout", selection: Binding(
                            get: { entry.existingCheckout },
                            set: { path in
                                entry.existingCheckout = path
                                entry.checkoutMode = path == nil ? .current : .existing
                            }
                        )) {
                            Text("Current · \(project)").tag(String?.none)
                            ForEach(trees, id: \.path) { tree in
                                Text(tree.path).tag(Optional(tree.path))
                            }
                        }
                    }
                    if entry.checkoutMode == .new {
                        TextField("Branch · automatic", text: $entry.branch)
                            .textFieldStyle(.plain).padding(8).workspaceField(isFocused: false)
                            .help("Exact name of the new branch")
                        TextField("Base · repository default", text: $entry.base)
                            .textFieldStyle(.plain).padding(8).workspaceField(isFocused: false)
                    } else if entry.checkoutMode == .current {
                        Text(model.folderGitState(project)?.branch ?? "Current checkout")
                            .font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                    }
                }
            }
            WorkspaceRequestReceipt()
            Divider()
            HStack {
                if entry.project == nil, !showOptions {
                    Button("Provider and worktree ›") { showOptions = true }
                        .buttonStyle(WorkspaceButtonStyle(role: .quiet))
                } else {
                    Button("Reset defaults") {
                        entry.provider = .codex; entry.agentModel = nil
                        if let project = entry.project { model.setWorktreeDefault(model.worktreeDefaultAll, forProject: project) }
                        entry.resetCheckout()
                    }.buttonStyle(WorkspaceButtonStyle(role: .quiet))
                }
                Spacer()
                Button("Cancel", action: close).buttonStyle(WorkspaceButtonStyle())
                Button(entry.project == nil ? "Start Oracle" : "Start session", action: start)
                    .buttonStyle(WorkspaceButtonStyle(role: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry.creating || entry.requests.pending != nil || entry.requests.busy || (entry.checkoutMode == .existing && entry.existingCheckout == nil))
            }
        }
        .padding(22).frame(width: 480)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(WorkspaceTheme.border) }
        .onExitCommand(perform: close)
        .onAppear { model.loadWorktrees() }
        .onChange(of: entry.project, initial: true) { _, project in
            if let project { model.loadFolderGitState(project) }
        }
        .onKeyPress(.downArrow) { moveProject(1); return .handled }
        .onKeyPress(.upArrow) { moveProject(-1); return .handled }
    }

    private func projectRow(_ path: String?, title: String, subtitle: String) -> some View {
        Button {
            entry.project = path
            entry.query = ""
        } label: {
            HStack(spacing: 12) {
                Image(systemName: path == nil ? "sparkle" : "folder").foregroundStyle(WorkspaceTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.semibold)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary).lineLimit(1)
                }
                Spacer()
                if entry.project == path { Image(systemName: "checkmark").foregroundStyle(WorkspaceTheme.accent) }
            }.padding(10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(entry.project == path ? WorkspaceTheme.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func moveProject(_ delta: Int) {
        let paths: [String?] = (entry.query.isEmpty ? [nil] : []) + projects.map(Optional.some)
        guard !paths.isEmpty else { return }
        let current = paths.firstIndex(of: entry.project) ?? -1
        entry.project = paths[max(0, min(paths.count - 1, current + delta))]
    }

    private func selectFirstOrStart() {
        if !entry.query.isEmpty {
            if let project = typedProject ?? projects.first { entry.project = project; entry.query = "" }
        } else { start() }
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
            Button("Provider and worktree…") { entry.surface = .launcher }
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
