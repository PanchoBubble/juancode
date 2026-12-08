// The PRs tab's "Start session" on a PR (juancode-gxoe.17): a small popover in the
// new-session popover's style with two toggles, Fix comments and Request new review.
// The prompt is `PrAddressComments.sessionPrompt` (JuancodeCore); this is the view and
// the spawn.

import JuancodeClient
import JuancodeCore
import SwiftUI

extension AppModel {
    /// One agent on `pr`. A tracked PR already has an agent owning its branch, so the
    /// instructions go to that session's queue instead of a second writer; otherwise a
    /// new session starts on its own worktree, selected, seeded with the prompt.
    func startPrSession(_ pr: PullRequest, repo: String, cwd: String, provider: ProviderId,
                        model: String?, fixComments: Bool, requestReview: Bool) {
        let siblings = PrStack.containing(pr, in: (prs(cwd)?.prs ?? []) + viewerPrs.rows.map(\.pr))?
            .numbers.filter { $0 != pr.number } ?? []
        let prompt = PrAddressComments.sessionPrompt(
            template: addressCommentsTemplate, pr: pr, repo: repo,
            fixComments: fixComments, requestReview: requestReview,
            reviewCommand: addressCommentsReviewCommand(forRepo: repo), stackSiblings: siblings)
        if let t = trackedPr(cwd: cwd, number: pr.number), !isTrackPending(t) {
            Task { if await queuePrompt(sessionId: t.sessionId, text: prompt) { openTrackingSession(t) } }
            return
        }
        if fixComments && isAddressingComments(repo: repo, number: pr.number) {
            errorMessage = "An agent is already addressing PR #\(pr.number)'s comments."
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
    let cwd: String
    let dismiss: () -> Void

    @State private var choice: NewSessionChoice
    @State private var fixComments: Bool
    @State private var requestReview = false

    init(row: ViewerPr, cwd: String, dismiss: @escaping () -> Void) {
        self.row = row
        self.cwd = cwd
        self.dismiss = dismiss
        _choice = State(initialValue: NewSessionChoice.load(project: cwd))
        _fixComments = State(initialValue: row.pr.unresolvedComments > 0)
    }

    private var pr: PullRequest { row.pr }
    private var tracked: TrackedPr? { model.trackedPr(cwd: cwd, number: pr.number) }
    private var models: [String] { AgentModelPicker.models(for: choice.provider) }
    private var reviewCommand: String { model.addressCommentsReviewCommand(forRepo: row.repo) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "Session on #\(pr.number) \(pr.title)")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
            VStack(spacing: 0) {
                if tracked == nil {
                    row("Agent") {
                        Menu(Providers.spec(for: choice.provider).label) {
                            ForEach(ProviderId.allCases, id: \.self) { p in
                                Button(Providers.spec(for: p).label) { choice.provider = p }
                            }
                        }
                    }
                    if !models.isEmpty {
                        row("Model") {
                            Menu(choice.models[choice.provider.rawValue] ?? "CLI default") {
                                Button("CLI default") { choice.models[choice.provider.rawValue] = nil }
                                ForEach(models, id: \.self) { m in
                                    Button(m) { choice.models[choice.provider.rawValue] = m }
                                }
                            }
                        }
                    }
                }
                toggle("Fix comments", isOn: $fixComments,
                       help: pr.unresolvedComments > 0
                           ? "Address the \(pr.unresolvedComments) unresolved review thread\(pr.unresolvedComments == 1 ? "" : "s")"
                           : "No unresolved review threads right now")
                toggle("Request new review", isOn: $requestReview,
                       help: reviewCommand.isEmpty
                           ? "After pushing, re-request review from earlier reviewers (gh pr edit --add-reviewer)"
                           : "After pushing, comment \(reviewCommand) on the PR")
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.appHairline(0.05)))
            HStack {
                Text(tracked == nil ? "New worktree · \(row.repo)" : "Sent to the tracking agent")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Start ⏎", action: start)
                    .keyboardShortcut(.defaultAction)
                    .disabled(tracked.map(model.isTrackPending) == true)
                    .clickCursor()
            }
        }
        .padding(12)
        .frame(width: 280)
        .onKeyPress(.escape) { dismiss(); return .handled }
        .fixesPopoverFirstClick()
    }

    private func row(_ label: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            control().menuStyle(.borderlessButton).fixedSize()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func toggle(_ label: String, isOn: Binding<Bool>, help: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12))
            Spacer()
            Toggle(label, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .help(help)
    }

    private func start() {
        NewSessionChoice.save(choice, project: cwd)
        model.startPrSession(pr, repo: row.repo, cwd: cwd, provider: choice.provider,
                             model: choice.models[choice.provider.rawValue],
                             fixComments: fixComments, requestReview: requestReview)
        dismiss()
    }
}
