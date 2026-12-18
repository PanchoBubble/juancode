import Foundation
import JuancodeCore
import JuancodeWire

/// What the Assistant brief shows for a day: its messages, notifications and decisions.
@MainActor enum WorkspaceAssistantState {
    static func messages(_ messages: [AssistantMessage], conversation: String?, day: Date) -> [AssistantMessage] {
        messages.filter {
            $0.conversationId == conversation
                && AssistantModel.date($0.createdAt).map { Calendar.current.isDate($0, inSameDayAs: day) } == true
        }
    }

    static func notifications(_ feed: [NotifyFeedEntry], sessions: [SessionMeta], project: String?, day: Date) -> [NotifyFeedEntry] {
        feed.filter { entry in
            Calendar.current.isDate(Date(timeIntervalSince1970: entry.at / 1000), inSameDayAs: day)
                && (project == nil || sessions.first { $0.id == entry.sessionId }?.cwd == project)
        }
    }


    static func decision(for entry: NotifyFeedEntry, questions: [ChainHandoff]) -> ChainHandoff? {
        questions.first {
            entry.key == "ask:\($0.id)" && $0.target == .human
                && entry.sessionId != nil && $0.source.sessionId == entry.sessionId
        }
    }

}
