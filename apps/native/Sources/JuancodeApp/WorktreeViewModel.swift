import Foundation
import Observation
import JuancodeCore
import JuancodeClient
import JuancodeDesktop

/// Observable face of `WorktreeViewStore`: the Worktree viewer's navigation per
/// checkout (section, File/Diff, comparison, open file, scroll line), persisted across
/// relaunches. Sessions in the same checkout share it; review comments do not live
/// here (they stay per session in `DiffReviewModel`).
@MainActor
@Observable
final class WorktreeViewModel {
    @ObservationIgnored private let store: WorktreeViewStore
    /// Bumped on every write so views reading `state(_:)` re-render.
    private(set) var revision = 0

    init(store: WorktreeViewStore = WorktreeViewStore()) {
        self.store = store
    }

    func state(_ worktree: String) -> WorktreeViewState {
        _ = revision
        return store.state(worktree)
    }

    func update(_ worktree: String, _ change: (inout WorktreeViewState) -> Void) {
        let before = store.state(worktree)
        store.update(worktree, change)
        if store.state(worktree) != before { revision &+= 1 }
    }
}

/// What the Worktree viewer is looking at: one session (the agent its feedback goes
/// to) in one checkout (whose files and navigation it shows).
struct WorktreeContext: Equatable {
    /// The session review feedback is sent to. Always the selected session, never
    /// "whichever session shares this checkout".
    var sessionId: String
    /// Canonical path of the checkout the session works in.
    var checkout: String
}

extension AppModel {
    /// The session and the checkout it really works in: an agent-cut worktree first,
    /// then where its pty runs, then its recorded worktree — never the repo's main
    /// checkout unless the session is actually there.
    func worktreeContext(for meta: SessionMeta) -> WorktreeContext? {
        let live = liveSession(meta.id)?.meta.cwd
        guard let checkout = WorktreeIdentity.checkout(agentWorktree: agentWorktree(meta.id),
                                                        liveCwd: live ?? meta.cwd,
                                                        recorded: meta.effectiveCwd) else { return nil }
        return WorktreeContext(sessionId: meta.id, checkout: checkout)
    }
}
