import Foundation

/// A named capability from the `serverInfo` handshake, as the UI needs to reason
/// about it: what it is called on the wire, what part of the app it powers, and
/// what the app does instead when the connected core does not advertise it.
///
/// The point of the enum is that "this core cannot do X" has exactly one spelling.
/// A gated affordance reads its reason from here, so a greyed-out button and the
/// Settings capability list can never disagree, and neither can drift from the
/// capability string the core actually sent.
public enum CoreCapability: String, Sendable, CaseIterable {
    case queue
    case programStatus
    case trackedPrs
    case trackPrInSession
    case prWebhook
    case editor
    case terminal
    case adoptExternal
    case inputAck
    case resizeAck
    case screen
    case sessionMeta
    case gridOwner
    case restartFresh
    case spawnModel
    case spawnPreset
    case isolateWorktree
    case heavyQueue
    case changes
    case github
    case attention
    case chains
    case notes
    case chainHandoffs
    case chainWorkspace

    /// What the user calls this.
    public var title: String {
        switch self {
        case .programStatus: return "Program status"
        case .queue: return "Message queue"
        case .trackedPrs: return "Tracked PRs"
        case .trackPrInSession: return "Track a PR in an existing session"
        case .prWebhook: return "GitHub webhook fast path"
        case .editor: return "Editor sessions"
        case .terminal: return "Terminal panel"
        case .adoptExternal: return "Adopt external session"
        case .inputAck: return "Input acks"
        case .resizeAck: return "Resize acks"
        case .screen: return "Rendered-screen stream"
        case .sessionMeta: return "Live meta updates"
        case .gridOwner: return "Grid ownership"
        case .restartFresh: return "Restart as a fresh conversation"
        case .spawnModel: return "Pinned model"
        case .spawnPreset: return "Named instruction set"
        case .isolateWorktree: return "Isolate in a fresh worktree"
        case .heavyQueue: return "Heavy command queue"
        case .changes: return "Working-tree changes"
        case .github: return "GitHub data layer"
        case .attention: return "Attention inbox"
        case .chains: return "Chains"
        case .notes: return "Notes"
        case .chainHandoffs: return "Chain handoffs"
        case .chainWorkspace: return "Chain pin, brief and rename"
        }
    }

    /// What the app does instead on a core that lacks it. Written as the sentence
    /// the UI shows, so it names the consequence rather than the missing frame.
    public var degradation: String {
        switch self {
        case .programStatus:
            return "Program-reported progress and status are unavailable."
        case .queue:
            return "Send-to-agent and review feedback are unavailable: nothing holds a message until the agent is idle, so the action is disabled rather than pasted mid-turn."
        case .trackedPrs:
            return "PRs cannot be tracked: Track and Track & send are disabled, and the tracked-PR list stays empty."
        case .trackPrInSession:
            return "A PR can only be watched by an agent spawned for it: Track PR in This Session is disabled, because a core that ignores the session would put a second agent on the same branch rather than handing the watch to the conversation that opened it."
        case .prWebhook:
            return "A GitHub webhook has nowhere to land, so POST /api/pr-webhook answers 501 and a tracked PR only notices a review comment or a CI result on its next poll, up to a minute later."
        case .editor:
            return "Open-in-editor is unavailable: no editor pty can be opened for a session."
        case .terminal:
            return "The bottom terminal panel is unavailable: no shell pty can be opened."
        case .adoptExternal:
            return "An existing CLI conversation started outside juancode cannot be adopted."
        case .inputAck:
            return "Keystrokes are sent unacknowledged, so a dropped write is not retried."
        case .resizeAck:
            return "A resize is not confirmed, so a grid that never reached the pty is not re-asserted."
        case .screen:
            return "Panes seed from raw scrollback replay instead of the core's parsed screen."
        case .sessionMeta:
            return "A session row is frozen at the meta it was created or attached with: a title the CLI derives for itself, or an edit made elsewhere, does not surface until relaunch."
        case .gridOwner:
            return "The app cannot tell who holds a session's pty grid, so a pane cannot render itself read-only when another client is driving."
        case .restartFresh:
            return "An exited session with nothing to resume cannot be restarted in place: it stays a replay-only pane, and starting over means a new session with a new id."
        case .spawnModel:
            return "The model pin is dropped: every session, including a dispatched one that asked for a specific model, runs on the CLI's own default."
        case .spawnPreset:
            return "A session cannot be started under a named instruction set: the preset picker is disabled, and a dispatch that names one is refused rather than started without the instructions it asked for."
        case .isolateWorktree:
            return "A session cannot be given a worktree of its own: the isolate toggle is disabled, and a dispatch that asks for isolation is refused rather than run in the shared checkout."
        case .changes:
            return "Diff review is unavailable: this core does not read the session's git working tree, so there is no diff and no branch state. The worktree rail and the at-risk badges go with them \u{2014} they are the same read. Nothing about the repository changes; it just cannot be seen or acted on from here."
        case .github:
            return "The GitHub panel reads nothing from this core: the failing-CI log arrives unparsed rather than folded into steps with the errors up front, and Review with Claude is disabled along with the inline comments that steer it. The data layer lives in the daemon so a Mac you have walked away from can still be asked why CI went red \u{2014} and so a phone, which cannot shell out to `gh`, has some way to ask at all."
        case .attention: return "The connected daemon does not support the attention inbox."
        case .chains:
            return "Chains are unavailable: this core keeps no book of them, so nothing can be tagged into one, no chain badge is drawn, and the Chains panel stays empty. The sessions, PRs and tickets themselves are untouched."
        case .notes:
            return "Notes are unavailable: this core has no shared note store, so the Notes board and agent note tools are disabled."
        case .chainHandoffs:
            return "Handoff history is unavailable: this core records no handoffs, so a chain's graph draws only the links its tracked PRs and tickets name, and says it cannot show handoffs rather than showing none."
        case .chainWorkspace:
            return "Chains cannot be pinned, renamed or given a brief: this core does not store them, so those controls are disabled."
        case .heavyQueue:
            return "The Heavy Queue panel is unavailable: this core does not read the shared slot registry, so there is nothing to show what is holding a slot and no way to reorder the line or widen it. Heavy commands still queue \u{2014} the `heavy` wrapper is what serializes them \u{2014} they just cannot be watched from here."
        }
    }
}

/// Raised when the app asks a core for something its capability list does not
/// cover. Thrown rather than silently no-oped: a caller that reached a gated
/// operation anyway is a UI bug, and a thrown error surfaces it.
public extension CoreCapability {
    /// What reads files on the core's Mac over REST that does not carry the pairing token
    /// yet: off while the app drives a remote host. juancode-5gf0.5 brings them back.
    static let readsHostDisk: Set<CoreCapability> = [.changes, .github, .editor]

    static func remoteHostReason(_ host: String) -> String {
        "Not available on a remote host: this reads files on \(host), which this Mac "
            + "cannot reach yet. Switch to This Mac in Settings → Hosts to use it there."
    }
}

public struct CoreCapabilityError: LocalizedError {
    public let capability: CoreCapability
    public let backend: String

    public init(_ capability: CoreCapability, backend: String) {
        self.capability = capability
        self.backend = backend
    }

    public var errorDescription: String? {
        "\(capability.title) is not available on the \(backend) core. \(capability.degradation)"
    }
}

/// Raised for an operation no core-to-core wire frame exists for at all, so it is
/// not a capability a core could advertise its way out of.
public struct CoreOperationUnsupported: LocalizedError {
    public let operation: String
    public let backend: String
    public let detail: String

    public init(operation: String, backend: String, detail: String) {
        self.operation = operation
        self.backend = backend
        self.detail = detail
    }

    public var errorDescription: String? {
        "\(operation) is not supported by the \(backend) core: \(detail)"
    }
}

public extension CoreClient {
    /// Whether the connected core advertises `capability`.
    func supports(_ capability: CoreCapability) -> Bool { info.has(capability.rawValue) }

    /// Every capability the app knows about that this core does not advertise, in
    /// declaration order, for the Settings list and for bug reports.
    var missingCapabilities: [CoreCapability] {
        CoreCapability.allCases.filter { !supports($0) }
    }

    /// The reason to show on a disabled affordance, or nil when the capability is
    /// there and the affordance should behave normally.
    func unavailableReason(_ capability: CoreCapability) -> String? {
        if let host = info.remoteHost, CoreCapability.readsHostDisk.contains(capability) {
            return CoreCapability.remoteHostReason(host)
        }
        return supports(capability) ? nil : capability.degradation
    }
}
