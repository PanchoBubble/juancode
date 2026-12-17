/// Prose fallback shares chain_ask ownership. Broken ancestry holds the question
/// for routing repair; it must never silently escalate a worker to the human.
public enum ProseQuestionRouting {
    public static func requiresOrchestrator(_ session: String, chains: ChainBook) -> Bool {
        var chain = chains.chain(forSession: session)
        var seen: Set<String> = []
        while let at = chain {
            guard seen.insert(at.slug).inserted else { return true }
            let owners = at.members.filter { $0.kind == .session && $0.role == "orchestrator" }
            if owners.count > 1 || owners.contains(where: { $0.ref != session }) { return true }
            guard let parent = at.parent else { return false }
            guard let next = chains[parent] else { return true }
            chain = next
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
