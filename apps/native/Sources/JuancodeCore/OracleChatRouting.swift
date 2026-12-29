import Foundation

/// What the chat's start/resume CTA should do to the Oracle chat.
public enum OracleChatAction: Equatable, Sendable {
    /// Point the chat at an exited Oracle and resume its CLI conversation.
    case revive(String)
    /// Nothing was selected worth reviving, but another Oracle is already up — use it.
    case adopt(String)
    /// No Oracle to continue: spawn a new one.
    case spawnFresh
}

/// Where the Oracle chat should point after a start/resume click. Pure so it can be
/// tested without an app; `OracleModel` is the thin executor.
public enum OracleChatRouting {
    /// The chat's start/resume CTA, which is only offered when the chat has no live
    /// pty. Reviving the Oracle the user is actually looking at wins over adopting a
    /// different live one — otherwise the button silently swaps the conversation out
    /// from under them.
    ///
    /// - `activeIsResumable`: the active id still has a persisted Oracle row to resume.
    /// - `otherLive`: any other already-running Oracle.
    /// - `mostRecent`: the newest persisted Oracle, as the last resort before a spawn.
    public static func start(active: String?, activeIsResumable: Bool,
                             otherLive: String?, mostRecent: String?) -> OracleChatAction {
        if let active, activeIsResumable { return .revive(active) }
        if let otherLive { return .adopt(otherLive) }
        if let mostRecent { return .revive(mostRecent) }
        return .spawnFresh
    }
}
