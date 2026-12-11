import Foundation
import JuancodeCore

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
    /// The sidecar's base URL: `ORACLE_MCP_PORT` when this process has it, else the
    /// sidecar's own default.
    static var sidecarBase: String {
        let port = ProcessInfo.processInfo.environment["ORACLE_MCP_PORT"] ?? "4281"
        return "http://127.0.0.1:\(port)"
    }

    /// Longer than the sidecar's own 15-minute wait for the note, so its answer (a
    /// refusal naming the timeout) arrives before this side gives up on the request.
    static let requestTimeout: TimeInterval = 16 * 60

    /// The tooltip line for a session past the handoff line, or nil when it isn't.
    static func hint(_ usage: SessionUsage?, handoffTokens: Int) -> String? {
        guard let usage, usage.contextPressure(handoffTokens: handoffTokens) == .handoff
        else { return nil }
        return "re-reading \(SessionUsageFormat.tokens(handoffTokens))+ every turn — "
            + "consider handing off (row menu › Hand Off to Fresh Session)"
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
    /// selection is left where it is, so switching away mid-handoff loses nothing.
    /// After an unknown outcome a successor already recorded is taken instead of
    /// starting a second handoff.
    func handOffSession(_ id: String) {
        guard !handoffsInFlight.contains(id) else { return }
        if case .unknown = handoffOutcomes[id], let successor = recordedHandoffSuccessor(of: id) {
            handoffOutcomes[id] = .succeeded(successor: successor, warnings: [])
            return
        }
        guard let url = URL(string: "\(SessionHandoff.sidecarBase)/api/sessions/"
                  + "\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)/handoff")
        else { return }
        handoffsInFlight.insert(id)
        handoffOutcomes[id] = .pending
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = SessionHandoff.requestTimeout
        Task { @MainActor in
            defer { handoffsInFlight.remove(id) }
            let outcome: SessionHandoffOutcome
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if body?["ok"] as? Bool == true, let successor = body?["successorId"] as? String {
                    outcome = .succeeded(successor: successor, warnings: body?["warnings"] as? [String] ?? [])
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
            if selection != id {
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
        return recordedHandoffSuccessor(of: id)
    }

    /// shortcut: a rollover is told from work handed to another session by the
    /// successor sharing the provider and checkout; upgrade once the sidecar marks rollovers.
    private func recordedHandoffSuccessor(of id: String) -> String? {
        guard let source = sessions.first(where: { $0.id == id }) else { return nil }
        return chainHandoffs.handoffs
            .filter { $0.source.sessionId == id }
            .sorted { $0.createdAt < $1.createdAt }
            .last { h in
                guard let t = h.target.sessionId, let next = sessions.first(where: { $0.id == t }) else { return false }
                return next.cwd == source.cwd && next.provider == source.provider
            }?.target.sessionId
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
