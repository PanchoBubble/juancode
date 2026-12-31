import Foundation

/// Whether one session-activity transition should raise an OS notification, and of
/// which kind (juancode-bao). Pure so the edge rules are unit-testable apart from
/// `UNUserNotificationCenter`; the app layer owns authorization + delivery + the
/// click-through selection. Mirrors the style of `unseenCompletionEffect` — the
/// sidebar's green-check derivation runs on the very same edges (see
/// [[UnseenCompletion.swift]]), so this does not re-derive the edge, it classifies it.
public enum AgentNotificationKind: Sendable, Equatable {
    /// The agent finished a turn (busy → idle) — informational, one-shot.
    case turnFinished
    /// The agent is now blocked on you (a settled input/permission prompt) —
    /// louder; the turn cannot continue until you answer.
    case waitingForInput
}

/// Classify an activity transition for a background-session OS notification.
///
/// - Only *notified* edges qualify: the detector's teardown `reset()` re-emits
///   busy → idle with `notify == false`, which must never ding a killed session.
/// - The one session you are actively watching (app frontmost **and** that session
///   selected) is never a surprise, so it is suppressed — matching the Dock-bounce
///   rule in `AppModel.notifyTurnEnd`. A hidden/background session notifies even
///   while the app is frontmost (you are looking at a *different* pane), and any
///   session notifies while the app is inactive.
/// - `waitingForInput` fires on *any* settle into the waiting state (busy → waiting
///   at turn end, or idle → waiting for a resumed pending prompt). Under an
///   accept-all (skip-permissions) session the detector's auto-approved prompts
///   never settle into `waitingInput`, so no waiting notification is produced for
///   them — nothing extra to suppress here.
/// - `turnFinished` fires only on the busy → idle boundary (a real turn end).
public func agentNotificationEffect(
    prev: SessionActivity?, next: SessionActivity, notify: Bool,
    isSelected: Bool, appActive: Bool, hasOrchestrator: Bool = false
) -> AgentNotificationKind? {
    guard notify else { return nil }
    if isSelected, appActive { return nil }
    if next == .waitingInput { return .waitingForInput }
    if prev == .busy, next == .idle, !hasOrchestrator { return .turnFinished }
    return nil
}

/// One open Needs-you ask (juancode-needs-you-notify): a chain_ask question or a prose
/// question. `key` names the ask itself, so a session asking again is a new ask.
public struct NeedsYouAsk: Sendable, Equatable {
    public var sessionId: String
    public var key: String
    public var text: String
    /// Already open before this launch: recorded, never announced.
    public var preexisting: Bool

    public init(sessionId: String, key: String, text: String, preexisting: Bool = false) {
        self.sessionId = sessionId
        self.key = key
        self.text = text
        self.preexisting = preexisting
    }
}

/// Which Needs-you asks have been seen, so each one banners once and its banner goes
/// when it is answered. Pure; the app feeds it every open ask on each change.
public struct NeedsYouNotices: Sendable, Equatable {
    /// Ask key → its session, for every ask seen and still open.
    public private(set) var seen: [String: String] = [:]

    public init() {}

    /// `post`: new asks to banner. `clear`: sessions whose asks all closed.
    /// A new ask in the session you are watching is recorded silently.
    public mutating func reconcile(
        _ asks: [NeedsYouAsk], isWatched: (String) -> Bool
    ) -> (post: [NeedsYouAsk], clear: [String]) {
        let open = Set(asks.map(\.key))
        let asking = Set(asks.map(\.sessionId))
        var clear: Set<String> = []
        for (key, session) in seen where !open.contains(key) {
            seen[key] = nil
            if !asking.contains(session) { clear.insert(session) }
        }
        var post: [NeedsYouAsk] = []
        for ask in asks where seen[ask.key] == nil {
            seen[ask.key] = ask.sessionId
            if !ask.preexisting, !isWatched(ask.sessionId) { post.append(ask) }
        }
        return (post, clear.sorted())
    }
}

/// Whether the app is in front of the owner: active, with a window mostly on a screen.
/// Active alone is not enough: a tiling manager (OmniWM) hides a workspace by parking its
/// windows off-screen, a sliver still showing, and the app can stay active (juancode-q5kn.4).
public func isAppInView(appActive: Bool, windows: [CGRect], screens: [CGRect]) -> Bool {
    appActive && windows.contains { window in
        let shown = screens.reduce(0) { sum, screen in
            let part = window.intersection(screen)
            return part.isNull ? sum : sum + part.width * part.height
        }
        return shown > window.width * window.height / 2
    }
}

/// Whether the owner is looking at `id` right now: it is the session open and uncovered on
/// Agents at work.
public func isWatchingSession(_ id: String, appActive: Bool, openSession: String?) -> Bool {
    guard appActive else { return false }
    return openSession == id
}
