import Foundation
import JuancodeCore

/// An explicit recipient wins. Only author feedback falls back to the PR tracker;
/// reviewer work starts separately so it does not inherit an agent's author task.
public enum PrReviewDelivery: Equatable, Sendable {
    case session(String)
    case chooseSession

    public static func resolve(chosenSessionId: String?, trackedSessionId: String?,
                               intent: PrReviewIntent = .addressComments) -> Self {
        if let id = chosenSessionId, !id.isEmpty { return .session(id) }
        if intent == .addressComments, let id = trackedSessionId, !id.isEmpty { return .session(id) }
        return .chooseSession
    }
}
