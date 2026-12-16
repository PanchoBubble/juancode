import JuancodeWire

/// Follow only actual handover links; a cycle cannot safely identify a recipient.
public enum DesignChatRecipient {
    public static func resolve(origin: String?, successor: (String) -> String?) -> String? {
        guard var id = origin else { return nil }
        var visited: Set<String> = [id]
        while let next = successor(id) {
            guard visited.insert(next).inserted else { return nil }
            id = next
        }
        return id
    }
}
