/// Prose fallback shares chain_ask ownership. Broken ancestry holds the question
/// for routing repair; it must never silently escalate a worker to the human.
public enum ProseQuestionRouting {
    public static func requiresOrchestrator(_ session: String, chains: ChainBook, sessions: [SessionMeta] = []) -> Bool {
        var chain = chains.chain(forSession: session)
        var seen: Set<String> = []
        while let at = chain {
            guard seen.insert(at.slug).inserted else { return true }
            let owners = at.members.filter { $0.kind == .session && $0.role == "orchestrator" }
            if owners.count > 1 || owners.contains(where: { $0.ref != session }) { return true }
            guard let parent = at.parent else { break }
            guard let next = chains[parent] else { return true }
            chain = next
        }
        // Fallback for legacy / unroled orchestrator chains (e.g. a /o session created
        // before role promotion): a child whose dispatcher is a session member of its
        // chain (or an ancestor chain) still reports to that dispatcher, not the human.
        if let meta = sessions.first(where: { $0.id == session }),
           let parentId = meta.parentSessionId, parentId != session {
            var cur = chains.chain(forSession: session)
            var visited: Set<String> = []
            while let at = cur, visited.insert(at.slug).inserted {
                if at.members.contains(where: { $0.kind == .session && $0.ref == parentId }) {
                    return true
                }
                cur = at.parent.flatMap { chains[$0] }
            }
        }
        return false
    }

    public static func covered(_ session: String, questions: [String], since: Int?, handoffs: [ChainHandoff]) -> Bool {
        handoffs.contains { h in
            guard h.source.sessionId == session, (h.isQuestion || h.summary.hasPrefix("❓ ")) else { return false }
            if h.state != .closed { return true }
            if let since { return h.createdAt >= since }
            return questions.allSatisfy { h.summary.contains($0) }
        }
    }
}
