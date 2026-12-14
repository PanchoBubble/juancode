import SwiftUI
import JuancodeCore

extension AppModel {
    /// What the right panel's attention model reads from live state (juancode-gxoe.4).
    /// Only the open questions are handed over: the panel never reads another handoff, and
    /// narrowing here avoids re-scanning the whole history per caller (juancode-m3mt.39).
    var rightPanelLive: RightPanelLive {
        RightPanelLive(
            handoffs: chainHandoffs.openQuestions,
            sessions: Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            activity: activities,
            prChecks: tracked.mapValues(\.snapshot.checks))
    }

    /// What in `chain`, or any chain nested under it, is waiting on you: sessions at a
    /// prompt, tracked PRs with an open decision.
    func chainAttention(_ chain: Chain) -> ChainAttention {
        ChainAttention(chains.subtree(of: chain.slug, surfaced: false),
                       waiting: { activity($0) == .waitingInput },
                       deciding: { tracked[$0].map { !$0.notifications.isEmpty } ?? false })
    }

    /// Where bd runs for `chain`: the orchestrator's checkout, else its first session's.
    func beadsCwd(for chain: Chain) -> String? {
        let sessions = chain.members.filter { $0.kind == .session }
        let ref = (sessions.first { $0.role == "orchestrator" } ?? sessions.first)?.ref
        return self.sessions.first { $0.id == ref }?.cwd
    }
}
