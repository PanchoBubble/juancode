// The PRs tab's "Session" on a PR (juancode-gxoe.17, redesigned in juancode-q876,
// docs/design/pr-actions frame 3): agent and model, Fix comments and Request new review,
// and an optional Instructions box. On a tracked PR it is "Ask agent": no picker, the
// box is the message to the watching session. The prompt is
// `PrAddressComments.sessionPrompt` / `agentMessage` (JuancodeCore); this is the view and
// the spawn.

import JuancodeClient
import JuancodeCore
import SwiftUI

extension AppModel {
    /// One agent on `pr`. `askAgent` sends to the tracked PR's watching session: one line
    /// per toggle, then `instructions`. Otherwise a new session starts on its own
    /// worktree, selected, seeded with the PR prompt and then `instructions`; with
    /// `reuseExisting`, a running fix-comments session on the PR gets the toggles and text instead.
    func startPrSession(_ pr: PullRequest, repo: String, cwd: String, provider: ProviderId,
                        model: String?, fixComments: Bool, requestReview: Bool,
                        instructions: String, askAgent: Bool, reuseExisting: Bool) {
        if askAgent, let t = trackedPr(cwd: cwd, number: pr.number), !isTrackPending(t), trackingSessionIsActive(t) {
            let message = PrAddressComments.agentMessage(
                pr: pr, fixComments: fixComments, requestReview: requestReview,
                reviewCommand: addressCommentsReviewCommand(forRepo: repo), instructions: instructions)
            guard !message.isEmpty else { return }
            Task { if await queuePrompt(sessionId: t.sessionId, text: message) { openTrackingSession(t) } }
            return
        }
        let siblings = PrStack.containing(pr, in: (prs(cwd)?.prs ?? []) + viewerPrs.rows.map(\.pr))?
            .numbers.filter { $0 != pr.number } ?? []
        let prompt = PrAddressComments.withInstructions(PrAddressComments.sessionPrompt(
            template: addressCommentsTemplate, pr: pr, repo: repo,
            fixComments: fixComments, requestReview: requestReview,
            reviewCommand: addressCommentsReviewCommand(forRepo: repo), stackSiblings: siblings), instructions)
        // Continue in the agent already on it: go there, and hand it the toggles and what was typed.
        if reuseExisting, let existing = addressingSession(repo: repo, number: pr.number) {
            unhideProject(existing.cwd)
            unhideProject(projectCwd(for: existing.cwd))
            revealSession(existing.id)
            focusTerminal()
            let message = PrAddressComments.agentMessage(
                pr: pr, fixComments: fixComments, requestReview: requestReview,
                reviewCommand: addressCommentsReviewCommand(forRepo: repo), instructions: instructions)
            if !message.isEmpty { Task { _ = await queuePrompt(sessionId: existing.id, text: message) } }
            return
        }
        let nonce = String(UUID().uuidString.prefix(8)).lowercased()
        Task {
            _ = await create(
                provider: provider, cwd: cwd, skipPermissions: true, isolateWorktree: true,
                initialInput: prompt, select: true, model: model,
                worktreeName: "pr-\(pr.number)-session-\(nonce.prefix(4))",
                // Address-comments' id, so its "already addressing" check sees this one too.
                dispatchId: fixComments ? PrAddressComments.dispatchId(repo: repo, number: pr.number, nonce: nonce) : nil)
        }
    }
}

struct PrSessionPopover: View {
    @Environment(AppModel.self) private var model
    let row: ViewerPr
    /// "New session on #…" from the context menu: a separate session even when the PR
    /// is tracked. Otherwise a tracked PR asks its watching agent.
    var newSession = false
    let dismiss: () -> Void

    @State private var choice: NewSessionChoice
    @State private var fixComments: Bool
    @State private var requestReview = false
    @State private var reuseExisting = true
    @State private var instructions = ""
    @FocusState private var boxFocused: Bool

    init(row: ViewerPr, newSession: Bool = false, cwd: String?, dismiss: @escaping () -> Void) {
        self.row = row
        self.newSession = newSession
        self.dismiss = dismiss
        _choice = State(initialValue: cwd.map { NewSessionChoice.load(project: $0) } ?? NewSessionChoice())
        _fixComments = State(initialValue: row.pr.unresolvedComments > 0)
    }

    private var pr: PullRequest { row.pr }
    /// Read live: the checkout can close while the popover is open (design 3·D).
    private var cwd: String? { model.folder(forRepo: row.repo) }
    private var tracked: TrackedPr? { cwd.flatMap { model.trackedPr(cwd: $0, number: pr.number) } }
    /// A tracked PR whose watching session was closed gets a new session, not a dead letter.
    private var askAgent: Bool { !newSession && tracked.map(model.trackingSessionIsActive) == true }
    private var watcher: SessionMeta? { tracked.flatMap { t in model.sessions.first { $0.id == t.sessionId } } }
    /// A running fix-comments session on this PR, which the popover can continue in.
    private var existing: SessionMeta? { askAgent ? nil : model.addressingSession(repo: row.repo, number: pr.number) }
    private var continuing: Bool { reuseExisting && existing != nil }
    private var models: [String] { AgentModelPicker.models(for: choice.provider) }
    private var reviewCommand: String { model.addressCommentsReviewCommand(forRepo: row.repo) }
    private var hasText: Bool { !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canStart: Bool {
        guard cwd != nil else { return false }
        if askAgent { return tracked.map(model.isTrackPending) == false && (hasText || fixComments || requestReview) }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if askAgent { watcherCard } else if !continuing { agentPicker }
            VStack(spacing: 0) {
                if let existing {
                    toggle("Continue in existing session", isOn: $reuseExisting, badge: nil,
                           subtitle: reuseExisting ? "Sends the toggles and instructions to \(existing.title)."
                               : "Starts a separate session on its own worktree.")
                    Divider().opacity(0.5)
                }
                toggle("Fix review comments", isOn: $fixComments,
                       badge: pr.unresolvedComments > 0 ? "\(pr.unresolvedComments) unresolved" : nil,
                       subtitle: pr.unresolvedComments == 0 ? "No unresolved review threads right now."
                           : askAgent ? "Tell the watching agent to fix each unresolved thread and push."
                           : "Reply to and fix each unresolved thread, push, resolve the ones it fixed.")
                    .disabled(pr.unresolvedComments == 0)
                Divider().opacity(0.5)
                toggle("Request new review after pushing", isOn: $requestReview, badge: nil,
                       subtitle: reviewCommand.isEmpty
                           ? "Re-requests review from earlier reviewers once the fix is pushed."
                           : "Comments \(reviewCommand) on the PR once the fix is pushed.")
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
            instructionsBox
            if cwd == nil {
                Label("No checkout of \(row.repo) is open in juancode, so there is nowhere to make the worktree.",
                      systemImage: "folder.badge.questionmark")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
            } else if !askAgent && !continuing {
                Label("With both off and no instructions it checks the PR out in a new worktree, sums up the diff, "
                      + "CI and review state, and waits for you.", systemImage: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(askAgent ? "Sent to the watching agent"
                     : continuing ? "Sent to \(existing?.title ?? "the existing session")"
                     : "New worktree · \(row.repo)")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction).clickCursor()
                    .fixedSize()
                // ⌘↩ is already in the hint under the instructions box; in the label it truncated.
                Button(askAgent || continuing ? "Send" : "Start session", action: start)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(!canStart)
                    .clickCursor()
            }
        }
        .padding(12)
        .frame(width: 340)
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onAppear { boxFocused = true }
        .fixesPopoverFirstClick()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(verbatim: "#\(pr.number) \(pr.title)")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            } icon: {
                Image(systemName: "arrow.triangle.pull").foregroundStyle(.green)
            }
            Text(verbatim: "\(row.repo) · \(pr.branch) → \(pr.baseBranch ?? "main")")
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private var agentPicker: some View {
        VStack(spacing: 8) {
            // A menu, not segmented: six providers overflow the 340pt popover and clip it.
            HStack {
                Text("Agent").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Picker("Agent", selection: $choice.provider) {
                    ForEach(ProviderId.allCases, id: \.self) { p in Text(Providers.spec(for: p).label).tag(p) }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize()
            }
            if !models.isEmpty {
                HStack {
                    Text("Model").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Menu(choice.models[choice.provider.rawValue] ?? "CLI default") {
                        Button("CLI default") { choice.models[choice.provider.rawValue] = nil }
                        ForEach(models, id: \.self) { m in
                            Button(m) { choice.models[choice.provider.rawValue] = m }
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
        }
    }

    private var watcherCard: some View {
        HStack(spacing: 8) {
            if let s = watcher { ProviderIcon(provider: s.provider, size: 14, tint: s.provider.brandColor) }
            VStack(alignment: .leading, spacing: 1) {
                Text(watcher?.title ?? "Tracking agent").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text("Watching this PR").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            if let t = tracked {
                Button { dismiss(); model.openTrackingSession(t) } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain).clickCursor().help("Reveal the watching session")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.appHairline(0.14)))
    }

    /// Return adds a line, ⌘↩ starts: an accidental Return would make a worktree (design 9).
    /// Stays editable without a checkout so nothing typed is lost (design 7).
    private var instructionsBox: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(askAgent ? "Message to \(watcher?.title ?? "the agent")" : "Instructions")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("optional").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            TextEditor(text: $instructions)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .focused($boxFocused)
                .frame(height: 64)
                .padding(4)
                .overlay(alignment: .topLeading) {
                    if instructions.isEmpty {
                        Text("Anything else the agent should know…")
                            .font(.system(size: 12)).foregroundStyle(.tertiary)
                            .padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(boxFocused ? Color.accentColor : Color.appHairline(0.14)))
            Text(cwd == nil ? "Still editable · kept until a checkout is open"
                 : askAgent ? "↩ new line · ⌘↩ send · one line per toggle goes above your text"
                 : "↩ new line · ⌘↩ start session · sent with the PR and the toggles")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    private func toggle(_ label: String, isOn: Binding<Bool>, badge: String?, subtitle: String) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(label).font(.system(size: 12, weight: .medium))
                    if let badge {
                        Label(badge, systemImage: "bubble.left").font(.system(size: 10)).foregroundStyle(.orange)
                    }
                }
                Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(label, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func start() {
        guard canStart, let cwd else { return }
        if !askAgent && !continuing { NewSessionChoice.save(choice, project: cwd) }
        model.startPrSession(pr, repo: row.repo, cwd: cwd, provider: choice.provider,
                             model: choice.models[choice.provider.rawValue],
                             fixComments: fixComments, requestReview: requestReview,
                             instructions: instructions, askAgent: askAgent, reuseExisting: continuing)
        dismiss()
    }
}
