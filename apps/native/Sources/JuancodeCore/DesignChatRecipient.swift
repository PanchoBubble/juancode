import JuancodeWire

/// The design chat's default recipient when the owner has not picked one (juancode-rqks):
/// the author session while it runs, else its chain's orchestrator, else nobody, so the
/// owner picks. Never another member of the chain or project.
public enum DesignChatRecipient {
    public static func fallback(author: String?, chain: Chain?, isRunning: (String) -> Bool) -> String? {
        if let author, isRunning(author) { return author }
        let orchestrator = chain?.members.first { $0.kind == .session && $0.role == "orchestrator" }?.ref
        return orchestrator.flatMap { isRunning($0) ? $0 : nil }
    }
}
