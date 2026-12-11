import Foundation

/// When something happened, as a row shows it: the time today, the weekday for the six days
/// before, then the date.
func shortTime(_ date: Date?) -> String {
    guard let date else { return "" }
    let style = Date.FormatStyle()
    return switch daysAgo(date, calendar: .current) {
    case 0: date.formatted(style.hour().minute())
    case 1...6: date.formatted(style.weekday(.wide))
    default: date.formatted(style.month(.abbreviated).day())
    }
}

/// When something happened, with its time kept: the time today, the weekday and time for the six
/// days before, then the date and time.
func eventTime(_ date: Date, locale: Locale = .current, calendar: Calendar = .current,
               timeZone: TimeZone = .current) -> String {
    var calendar = calendar
    calendar.timeZone = timeZone
    let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
    return switch daysAgo(date, calendar: calendar) {
    case 0: date.formatted(style.hour().minute())
    case 1...6: date.formatted(style.weekday(.wide).hour().minute())
    default: date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale,
                                             calendar: calendar, timeZone: timeZone))
    }
}

/// Calendar days from `date` to today; negative for a later day.
private func daysAgo(_ date: Date, calendar: Calendar) -> Int {
    calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                            to: calendar.startOfDay(for: .now)).day ?? 0
}
