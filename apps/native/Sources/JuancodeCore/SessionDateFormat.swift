import Foundation

/// Compact session-date labels for the sidebar subtitle: time of day for
/// today's sessions ("14:03"), day+month within the current year ("26 Jul"),
/// and day+month+year beyond that ("26 Jul 25").
public enum SessionDateFormat {
    public static func compact(msSinceEpoch: Int, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(msSinceEpoch) / 1000)
        let fmt = DateFormatter()
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            fmt.dateFormat = "HH:mm"
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            fmt.dateFormat = "d MMM"
        } else {
            fmt.dateFormat = "d MMM yy"
        }
        return fmt.string(from: date)
    }

    /// A stopped row's short age (design B·2): "40m" under an hour, "2h" later the
    /// same day, "yday", the weekday ("Tue") within the past week, then "Dec 4"
    /// ("Dec 4 25" in another year).
    public static func age(msSinceEpoch: Int, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(msSinceEpoch) / 1000)
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 3600 { return "\(max(1, Int(seconds / 60)))m" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return "yday" }
        let fmt = DateFormatter()
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        fmt.locale = calendar.locale
        if days < 7 {
            fmt.dateFormat = "EEE"
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            fmt.dateFormat = "MMM d"
        } else {
            fmt.dateFormat = "MMM d yy"
        }
        return fmt.string(from: date)
    }
}
