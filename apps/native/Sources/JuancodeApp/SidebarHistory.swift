import Foundation
import JuancodeCore

/// History keeps a chain together on its most recent day; solos use their own activity date.
enum SidebarHistory {
    static func days(_ sessions: [SessionMeta], chain: (SessionMeta) -> String?,
                     calendar: Calendar = .current) -> [String: Int] {
        var latest: [String: Int] = [:]
        for session in sessions {
            if let slug = chain(session) {
                latest[slug] = max(latest[slug] ?? session.updatedAt, session.updatedAt)
            }
        }
        return Dictionary(sessions.map { session in
            let timestamp = chain(session).flatMap { latest[$0] } ?? session.updatedAt
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(timestamp) / 1000))
            return (session.id, Int(day.timeIntervalSince1970 * 1000))
        }, uniquingKeysWith: { a, _ in a })
    }

    static func label(_ day: Int, now: Date = .now, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(day) / 1000)
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    static func isActive(_ state: MapState?) -> Bool {
        switch state {
        case .working, .starting, .stalled, .needsYou: true
        default: false
        }
    }
}
