import JuancodeCore
import JuancodeDesktop
import SwiftUI

/// What the toolbar "+" presents (and ⌘⇧N when no popover can open). With a session
/// selected it is `NewSessionPopover` for that session's project and checkout, and
/// "More options…" swaps in the full `NewSessionView` with every choice made so far
/// (juancode-npx3.3). With nothing selected there is no project, so the full form opens directly.
struct NewSessionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Fixed when the sheet opens: the selection moving underneath it (a spawn
    /// finishing elsewhere) must not retarget or reset what the user is choosing.
    @State private var seed: NewSessionTarget?
    @State private var project: String?
    @State private var resolved = false
    @State private var draft: NewSessionDraft?

    var body: some View {
        Group {
            if !resolved {
                Color.clear.frame(width: 1, height: 1)
            } else if let draft {
                NewSessionView(draft: draft)
            } else if let seed, let project {
                NewSessionPopover(project: project, projectName: (project as NSString).lastPathComponent,
                                  checkout: seed.isolateWorktree ? nil : seed.cwd,
                                  moreOptions: { draft = $0 }, dismiss: { dismiss() })
                    .frame(width: 360)
                    .padding(4)
            } else {
                NewSessionView()
            }
        }
        .onAppear {
            guard !resolved else { return }
            seed = model.newSessionTarget()
            project = model.currentSessionId
                .flatMap { sel in (model.sessions + model.externalSessions).first { $0.id == sel } }
                .map { model.repoRoot(forSession: $0) }
            resolved = true
        }
    }
}

/// The compact half of `NewSessionSheet`: one row per registered provider, starting
/// on the selected session's agent. ⏎ creates exactly one session through
/// `createInFolder` — the same spawn path, permission default and per-project
/// worktree default as ⌘N — and ⎋ closes without spawning.
struct ProviderChooserView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var title = "New Session"
    let caption: String
    /// Nil hides the "More options…" button (the Oracle chooser has no full form).
    let moreOptions: (() -> Void)?
    /// Runs once with the chosen provider; the chooser dismisses itself afterwards.
    let onStart: (ProviderId) -> Void

    @State private var provider: ProviderId
    @State private var warningText: String?
    /// The Assistant's chooser says when the highlighted CLI would send without asking.
    private let warning: ((ProviderId) async -> String?)?
    /// Latched on the first ⏎ so a repeat before the sheet is gone can't spawn twice.
    @State private var started = false
    @FocusState private var focused: Bool

    private let providers: [ProviderId]

    init(title: String = "New Session", caption: String, initial: ProviderId,
         providers: [ProviderId] = ProviderId.pickable,
         moreOptions: (() -> Void)? = nil, warning: ((ProviderId) async -> String?)? = nil,
         onStart: @escaping (ProviderId) -> Void) {
        self.warning = warning
        self.title = title
        self.providers = providers
        self.caption = caption
        self.moreOptions = moreOptions
        self.onStart = onStart
        _provider = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3).bold()
                Text(caption)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            VStack(spacing: 2) {
                ForEach(providers, id: \.self) { p in row(p) }
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            if let warningText { AssistantGateWarning(reason: warningText) }
            HStack {
                if let moreOptions {
                    Button("More options…", action: moreOptions)
                        .keyboardShortcut("o", modifiers: .command)
                        .help("Opening prompt, folder, worktree and permission settings (⌘O)")
                        .clickCursor()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).clickCursor()
                Button("Start") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(started)
                    .clickCursor()
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear { focused = true }
        .task(id: provider) {
            warningText = nil
            let next = await warning?(provider)
            if !Task.isCancelled { warningText = next }
        }
    }

    private func row(_ p: ProviderId) -> some View {
        let selected = p == provider
        return Button {
            provider = p
            start()
        } label: {
            HStack(spacing: 8) {
                ProviderIcon(provider: p, size: 14, tint: selected ? .white : .secondary)
                Text(Providers.spec(for: p).label)
                Spacer()
                if let note = unavailableNote(p) {
                    Text(note).font(.system(size: 11))
                        .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                }
            }
            .foregroundStyle(selected ? .white : .primary)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.accentColor : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    /// Only from a status check already run elsewhere — checking here would shell
    /// into every CLI just to open the chooser.
    private func unavailableNote(_ p: ProviderId) -> String? {
        guard let status = model.providerStatus?.first(where: { $0.id == p }),
              !status.available else { return nil }
        return "not found"
    }

    static func folderCaption(_ seed: NewSessionTarget) -> String {
        let name = (seed.cwd as NSString).lastPathComponent
        return seed.isolateWorktree ? "\(name) · new worktree" : name
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        provider = ProviderChoice.step(provider, by: delta, in: providers)
        return .handled
    }

    private func start() {
        guard !started else { return }
        started = true
        onStart(provider)
        dismiss()
    }
}
