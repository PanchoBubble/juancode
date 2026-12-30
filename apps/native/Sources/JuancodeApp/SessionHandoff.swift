import Foundation
import JuancodeClient
import JuancodeCore
import JuancodeWire

/// Handing a long session off to a fresh one (juancode-u5q): the row action's half.
///
/// The orchestration — queue the note request, wait for the reply, spawn the
/// successor with the note as its first prompt, record the chain handoff, sleep the
/// old session — lives once, in the Oracle sidecar (`session-handoff.ts`), because the
/// `oracle_session_handoff` MCP tool needs exactly the same steps. This side asks for
/// it over the sidecar's HTTP API and reports the outcome, so the two entry points
/// cannot drift into two meanings of "hand off".
///
/// Lives in its own file for the reason `SessionSleepActions.swift` does: a
/// self-contained action that would otherwise grow the model further.

/// UserDefaults key of the handoff line in tokens (0 = off). Views read it through
/// `@AppStorage` so the badge re-tints the moment the setting moves.
let contextHandoffTokensKey = "juancode.contextHandoffTokens"

enum SessionHandoff {
    /// The paired Mac this launch drives, when its pairing link named its sidecar
    /// (juancode-5gf0.6). Read once: switching hosts relaunches the app.
    /// A link without `oracle` gets the port Settings → Phone always publishes it on,
    /// never this Mac's sidecar, which would start the session on the wrong Mac.
    private static let remoteOracle: (base: URL, token: String)? = RemoteHosts.load().selectedHost
        .flatMap { host in (host.oracle ?? URL(string: "https://\(host.name):8443")).map { ($0, host.token) } }

    /// The sidecar's base URL: a paired Mac's own sidecar (its `tailscale serve` 8443)
    /// while driving it, so a dispatch or handoff lands on the Mac whose sessions it
    /// names; else `ORACLE_MCP_PORT` when this process has it, else the sidecar's default.
    static var sidecarBase: String {
        if let remoteOracle {
            let base = remoteOracle.base.absoluteString
            return base.hasSuffix("/") ? String(base.dropLast()) : base
        }
        let port = ProcessInfo.processInfo.environment["ORACLE_MCP_PORT"] ?? "4281"
        return "http://127.0.0.1:\(port)"
    }

    /// A request to the sidecar, carrying the pairing token when it is a paired Mac's
    /// (its sidecar refuses a tailnet caller without one).
    static func sidecarRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if let remoteOracle { request.setValue("Bearer \(remoteOracle.token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Longer than the sidecar's own 15-minute wait for the note, so its answer (a
    /// refusal naming the timeout) arrives before this side gives up on the request.
    static let requestTimeout: TimeInterval = 16 * 60

    /// What `choice` posts for a session on `current`. A chosen provider or model goes to
    /// its own path, so a sidecar from before the choice answers 404 and starts nothing.
    static func request(_ choice: HandoffChoice?, from current: ProviderId?) -> (path: String, body: [String: String]) {
        var body: [String: String] = [:]
        if let choice {
            if choice.provider != current { body["provider"] = choice.provider.rawValue }
            body["model"] = choice.model
        }
        return (body.isEmpty ? "handoff" : "handoff/to", body)
    }

    /// The design chat's line about where its session came from; nil unless `session`
    /// took over from another.
    static func arrivedLine(_ session: SessionMeta, from previous: SessionMeta?) -> String? {
        guard session.successorOf != nil else { return nil }
        let new = Providers.spec(for: session.provider).label
        guard let previous else { return "Handed off to \(new)" }
        if previous.provider == session.provider { return "Handed off to a fresh \(new) session" }
        return "Handed off from \(Providers.spec(for: previous.provider).label) to \(new)"
    }

    /// shortcut: a rollover is told from work handed to another session by the
    /// successor sharing the provider and checkout; upgrade once the sidecar marks rollovers.
    static func isRollover(from source: SessionMeta, to next: SessionMeta) -> Bool {
        next.successorOf == source.id || next.cwd == source.cwd && next.provider == source.provider
    }

    /// The tooltip line for a session past the handoff line, or nil when it isn't.
    static func hint(_ usage: SessionUsage?, handoffTokens: Int) -> String? {
        guard let usage, usage.contextPressure(handoffTokens: handoffTokens) == .handoff
        else { return nil }
        return "re-reading \(SessionUsageFormat.tokens(handoffTokens))+ every turn — "
            + "consider handing off (row menu › Hand Off to Fresh Session)"
    }
}

/// The successor's provider and model, as picked; a nil model keeps the session's own on
/// the same provider and the CLI's default on another.
struct HandoffChoice: Equatable {
    var provider: ProviderId
    var model: String?
}

/// Whether the open session follows a handoff to its successor (juancode-m3mt.25).
/// Driven by the handoffs this run *observes appearing* — the chain handoff book and
/// this app's own outcome — so any route (Hand Off…, the sidecar API, an agent's
/// chain_handoff, the phone) lands the same way, and one that was already recorded
/// when the app connected never moves a selection.
struct HandoffFollow {
    private var seen: Set<String>?
    private var waiting: [(source: String, target: String)] = []
    private var done: Set<String> = []

    /// A new book. The first one is history: remembered, never followed.
    mutating func observe(_ handoffs: [ChainHandoff]) {
        let fresh = seen == nil ? [] : handoffs.filter { !seen!.contains($0.id) }
        seen = (seen ?? []).union(handoffs.map(\.id))
        for h in fresh {
            if let s = h.source.sessionId, let t = h.target.sessionId { watch(source: s, target: t) }
        }
    }

    mutating func watch(source: String, target: String) {
        if !done.contains(source + ">" + target) { waiting.append((source, target)) }
    }

    /// The session to select now, if the selection is a handoff's source and its
    /// successor exists. A handoff whose source is not the selection is dropped:
    /// selection never moves off a session that isn't the source, now or later.
    mutating func successorToSelect(selection: String?, sessions: [SessionMeta]) -> String? {
        var pick: String?
        waiting = waiting.filter { w in
            guard pick == nil, w.source == selection else { return false }
            guard let src = sessions.first(where: { $0.id == w.source }) else { return true }
            guard let next = sessions.first(where: { $0.id == w.target }) else { return true }
            if SessionHandoff.isRollover(from: src, to: next) { pick = w.target }
            done.insert(w.source + ">" + w.target)
            return false
        }
        return pick
    }
}

/// Where a handoff stands, as the source session's card shows it (juancode-npx3.5).
enum SessionHandoffOutcome: Equatable {
    case pending
    /// The sidecar refused: nothing was spawned and the session was left as it was.
    case refused(String)
    /// The request failed in transit: the sidecar may still have finished it.
    case unknown(String)
    case succeeded(successor: String, warnings: [String])
}

extension AppModel {
    /// Hand `id` off to a fresh session. Never automatic: only the row action and the
    /// titlebar's Hand off… call it. The outcome lands in `handoffOutcomes[id]`; the
    /// selection follows to the successor only if `id` is still open then
    /// (`HandoffFollow`), so switching away mid-handoff loses nothing.
    /// After an unknown outcome a successor already recorded is taken instead of
    /// starting a second handoff.
    func handOffSession(_ id: String, as choice: HandoffChoice? = nil) {
        guard !handoffsInFlight.contains(id) else { return }
        LocalAnalytics.track("sessionAction.handoff", sessionId: id)
        if case .unknown = handoffOutcomes[id], let successor = recordedHandoffSuccessor(of: id) {
            handoffOutcomes[id] = .succeeded(successor: successor, warnings: [])
            return
        }
        let wanted = SessionHandoff.request(choice, from: sessions.first { $0.id == id }?.provider)
        guard let url = URL(string: "\(SessionHandoff.sidecarBase)/api/sessions/"
                  + "\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)/\(wanted.path)")
        else { return }
        handoffsInFlight.insert(id)
        handoffOutcomes[id] = .pending
        var request = SessionHandoff.sidecarRequest(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: wanted.body)
        request.timeoutInterval = SessionHandoff.requestTimeout
        Task { @MainActor in
            defer { handoffsInFlight.remove(id) }
            let outcome: SessionHandoffOutcome
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if body?["ok"] as? Bool == true, let successor = body?["successorId"] as? String {
                    outcome = .succeeded(successor: successor, warnings: body?["warnings"] as? [String] ?? [])
                } else if wanted.path == "handoff/to", (response as? HTTPURLResponse)?.statusCode == 404 {
                    outcome = .refused("The running sidecar is too old to pick a provider or model. "
                        + "Restart juancode, then hand off again.")
                } else {
                    outcome = .refused((body?["error"] as? String) ?? String(decoding: data, as: UTF8.self))
                }
            } catch {
                outcome = .unknown("The Oracle sidecar at \(SessionHandoff.sidecarBase) didn't answer "
                    + "(\(error.localizedDescription)). The handoff may still finish; "
                    + "check again before retrying.")
            }
            handoffOutcomes[id] = outcome
            // Away from the source, its card is out of sight: say what went wrong here.
            if currentSessionId != id {
                switch outcome {
                case .refused(let why), .unknown(let why): errorMessage = "Couldn't hand off: " + why
                default: break
                }
            }
        }
    }

    /// The session `id` handed off to: this launch's outcome, else the recorded chain
    /// handoff (which also catches a handoff the sidecar finished late).
    func handoffSuccessor(of id: String) -> String? {
        if case let .succeeded(successor, _) = handoffOutcomes[id] { return successor }
        return sessions.filter { $0.successorOf == id }.sorted { $0.createdAt < $1.createdAt }.last?.id
            ?? recordedHandoffSuccessor(of: id)
    }

    private func recordedHandoffSuccessor(of id: String) -> String? {
        guard let source = sessions.first(where: { $0.id == id }) else { return nil }
        return chainHandoffs.handoffs
            .filter { $0.source.sessionId == id }
            .sorted { $0.createdAt < $1.createdAt }
            .last { h in
                guard let t = h.target.sessionId, let next = sessions.first(where: { $0.id == t }) else { return false }
                return SessionHandoff.isRollover(from: source, to: next)
            }?.target.sessionId
    }

    /// Move the open session to the successor of a handoff just observed, when the source
    /// is what is open. Called as handoffs, outcomes and sessions change.
    func followHandoff() {
        guard let next = handoffFollow.successorToSelect(
            selection: agentMapLastSession, sessions: sessions) else { return }
        // The panel follows in place, and nothing navigates.
        replaceAgentMapSession(with: next)
    }

    /// "Check again" after an unknown outcome: a recorded successor, else ready to retry.
    func reconcileHandoff(_ id: String) {
        if let successor = recordedHandoffSuccessor(of: id) {
            handoffOutcomes[id] = .succeeded(successor: successor, warnings: [])
        } else {
            handoffOutcomes[id] = nil
        }
    }
}
