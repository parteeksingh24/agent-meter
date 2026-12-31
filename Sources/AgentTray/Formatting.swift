import AgentTrayCore
import Foundation

// Display formatting only. Values stay Decimal or Int64 until they reach these functions

enum Format {
    /// 999, 8.8K, 1.84M, 2.1B: chart axes, tooltips, and compact rows
    static func compact(_ value: Decimal) -> String {
        let number = NSDecimalNumber(decimal: value).doubleValue
        let magnitude = abs(number)
        let (scaled, suffix): (Double, String) = switch magnitude {
        case 1_000_000_000...: (number / 1_000_000_000, "B")
        case 1_000_000...: (number / 1_000_000, "M")
        case 1_000...: (number / 1_000, "K")
        default: (number, "")
        }
        let digits = suffix.isEmpty || abs(scaled) >= 100 ? 0 : (abs(scaled) >= 10 ? 1 : 2)
        let text = scaled.formatted(.number.precision(.fractionLength(0...digits)).grouping(suffix.isEmpty ? .automatic : .never))
        return text + suffix
    }

    static func money(_ amount: Decimal, currency: String, compact: Bool = false) -> String {
        let style = Decimal.FormatStyle.Currency(code: currency)
        if compact, abs(NSDecimalNumber(decimal: amount).doubleValue) >= 100 {
            return amount.formatted(style.precision(.fractionLength(0)))
        }
        return amount.formatted(style.precision(.fractionLength(2)))
    }

    private static let oneCent = Decimal(sign: .plus, exponent: -2, significand: 1)

    /// Estimated cost amount where any positive value under $0.01 reads "<$0.01" rather than rounding to "$0.00" or "$0.01"
    static func cost(_ amount: Decimal, currency: String) -> String {
        if amount > 0, amount < oneCent {
            return "<\(money(oneCent, currency: currency))"
        }
        return money(amount, currency: currency)
    }

    /// Partial-pricing coverage label: "<1% of tokens priced" for a positive sliver under 1%, "99% of tokens priced"
    /// at most when unpriced tokens remain. Returns nil at 0% (shown as "Unpriced" instead) and at 100%
    static func pricingCoverage(_ pricing: PricingCoverage?) -> String? {
        guard let share = pricing?.pricedShare, share > 0, share < 1 else { return nil }
        if share < 0.01 { return "<1% of tokens priced" }
        return "\(min(99, Int((share * 100).rounded(.down))))% of tokens priced"
    }

    /// Credits are never currency
    static func credits(_ amount: Decimal) -> String {
        amount.formatted(.number.precision(.fractionLength(0...2)))
    }

    static func percent(_ value: Double) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    /// Percent left, where only a real 0 or 100 reads "0%" or "100%": a sliver reads "1%", and a window barely used
    /// reads "99%". The exhausted track and doze follow `usedPercent >= 100`, so they always agree with "0%"
    static func left(_ value: Double) -> String {
        switch value {
        case ...0: "0%"
        case 100...: "100%"
        case ..<1: "1%"
        case 99...: "99%"
        default: percent(value)
        }
    }

    /// An estimate in the words every estimated cost uses: "$4.10 at API rates"
    static func estimate(_ amount: Decimal, currency: String) -> String {
        "\(cost(amount, currency: currency)) at API rates"
    }

    /// A part of a whole, where a real sliver must not round to "0%": "<1%"
    static func share(_ value: Double) -> String {
        value > 0 && value < 0.5 ? "<1%" : percent(value)
    }

    /// The value of one series day in its own unit, for tooltips and VoiceOver
    static func seriesValue(_ value: Decimal, metric: SeriesMetric) -> String {
        switch metric {
        case .tokens: "\(compact(value)) tokens"
        case .inputTokens: "\(compact(value)) input tokens"
        case .outputTokens: "\(compact(value)) output tokens"
        case .requests: "\(compact(value)) requests"
        case .estimatedCost(let currency): cost(value, currency: currency)
        case .actualCost(let currency), .includedCost(let currency): money(value, currency: currency)
        }
    }

    static func axisValue(_ value: Decimal, metric: SeriesMetric) -> String {
        switch metric {
        case .actualCost(let currency), .estimatedCost(let currency), .includedCost(let currency):
            let magnitude = abs(value.double)
            guard magnitude > 0, magnitude < 100 else { return rowValue(value, metric: metric) }
            let digits = magnitude < 1 ? max(2, 1 - Int(floor(log10(magnitude)))) : 2
            let scale = pow(10, Double(digits))
            let rounded = (magnitude * scale).rounded() / scale
            guard rounded != rounded.rounded() else { return rowValue(value, metric: metric) }
            return value.formatted(.currency(code: currency).precision(.fractionLength(2...digits)))
        default: return compact(value)
        }
    }

    static func rowValue(_ value: Decimal, metric: SeriesMetric) -> String {
        switch metric {
        case .actualCost(let currency), .estimatedCost(let currency), .includedCost(let currency):
            abs(value.double) >= 1000
                ? compactCurrencySymbol(currency) + compact(value)
                : value.formatted(.currency(code: currency).precision(.fractionLength(0)))
        default: compact(value)
        }
    }

    private static func compactCurrencySymbol(_ currency: String) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        return formatter.currencySymbol ?? currency
    }

    static func countUnit(_ unit: CountUnit) -> String {
        switch unit {
        case .tokens: "tokens"
        case .inputTokens: "input tokens"
        case .outputTokens: "output tokens"
        case .requests: "requests"
        case .models: "models"
        }
    }

    /// "Sep 22 – Oct 21" in the period's own timezone
    static func periodRange(_ period: UsagePeriod) -> String {
        periodRange(DateInterval(start: period.start, end: period.end), timeZoneID: period.timeZoneID)
    }

    static func periodRange(_ interval: DateInterval, timeZoneID: String) -> String {
        let labeler = DayLabeler(timeZoneID: timeZoneID)
        return "\(labeler.short(interval.start)) – \(labeler.short(lastMoment(interval.end)))"
    }

    /// Period ends are exclusive, so a cycle ending at midnight Oct 22 last covers Oct 21
    private static func lastMoment(_ end: Date) -> Date {
        end.addingTimeInterval(-1)
    }

    /// "just now", "4 min ago", "3h ago", "2d ago"
    static func age(of date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3600))h ago"
        default: return "\(Int(seconds / 86_400))d ago"
        }
    }

    /// "in 1h 52m". Once the reset has passed, "updating" while a read follows it on its own, or for an on-demand source,
    /// which waits for the user, how long ago it reset: "3h ago"
    static func untilPhrase(_ date: Date, now: Date, readsOnItsOwn: Bool = true) -> String {
        guard date <= now else { return "in \(remaining(until: date, now: now))" }
        return readsOnItsOwn ? "updating" : age(of: date, now: now)
    }

    /// "1h 52m", "14h", "3d": time remaining until a reset
    static func remaining(until date: Date, now: Date) -> String {
        let minutes = Int(max(0, date.timeIntervalSince(now)) / 60)
        switch minutes {
        case ..<1: return "<1m"
        case ..<60: return "\(minutes)m"
        case ..<(24 * 60):
            let hours = minutes / 60, rest = minutes % 60
            return rest == 0 || hours >= 10 ? "\(hours)h" : "\(hours)h \(rest)m"
        default: return "\(minutes / (24 * 60))d"
        }
    }

    /// "16:59" in every locale. Paper draws a 24-hour clock, and a locale's 12-hour cycle would read "04:59"
    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", calendar: calendar))
    }

    /// "14:20" today, "Thu 09:00" within a week, "Oct 21" beyond. Local time, since resets are instants
    static func resetMoment(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return clock(date, calendar: calendar)
        }
        if date.timeIntervalSince(now) < 6 * 86_400 {
            return date.formatted(verbatim("\(weekday: .abbreviated) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", calendar: calendar, locale: locale))
        }
        return date.formatted(verbatim("\(month: .abbreviated) \(day: .defaultDigits)", calendar: calendar, locale: locale))
    }

    /// Formats an announced run-out and its reset together so they never collapse to the same bare date past 6 days
    /// or read backwards across a fall-back hour. Normal cases match `resetMoment`
    static func runOutMoments(runOut: Date, reset: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> (runOut: String, reset: String) {
        let tz = calendar.timeZone
        let sameOffset = tz.secondsFromGMT(for: runOut) == tz.secondsFromGMT(for: reset)
        let needsZone = !sameOffset && calendar.isDate(runOut, inSameDayAs: reset) && clock(runOut, calendar: calendar) >= clock(reset, calendar: calendar)
        let includeDateAndClock = reset.timeIntervalSince(now) >= 6 * 86_400 || runOut.timeIntervalSince(now) >= 6 * 86_400
        func format(_ date: Date) -> String {
            let base: String
            if includeDateAndClock {
                let day = date.formatted(verbatim("\(month: .abbreviated) \(day: .defaultDigits)", calendar: calendar, locale: locale))
                base = "\(day) \(clock(date, calendar: calendar))"
            } else {
                base = resetMoment(date, now: now, calendar: calendar, locale: locale)
            }
            guard needsZone, let zone = tz.abbreviation(for: date) else { return base }
            return "\(base) \(zone)"
        }
        return (format(runOut), format(reset))
    }

    /// Weekday names stay localized; only the hour cycle is fixed
    private static func verbatim(_ format: Date.FormatString, calendar: Calendar = .current, locale: Locale = .current) -> Date.VerbatimFormatStyle {
        var style = Date.VerbatimFormatStyle(format: format, timeZone: calendar.timeZone, calendar: calendar)
        style.locale = locale
        return style
    }

    /// Short row copy: "resets in 14h" within a day, otherwise "resets Thu 09:00", or "resets Thu" with `dayOnly`.
    /// A passed reset reads "reset · updating" until the provider reports the new window, or "reset 3h ago" for an
    /// on-demand source, which no read follows on its own. A used-up pool's return reads "back Nov 4" with `verb`
    static func resetPhrase(_ date: Date, now: Date, dayOnly: Bool = false, verb: String = "resets", readsOnItsOwn: Bool = true) -> String {
        let ahead = date.timeIntervalSince(now)
        // Past the reset the reading is last window's until the re-read just after it lands
        if ahead <= 0 { return readsOnItsOwn ? "reset · updating" : "reset \(age(of: date, now: now))" }
        if ahead < countdown { return "\(verb) in \(remaining(until: date, now: now))" }
        if dayOnly, ahead < 6 * 86_400 { return "\(verb) \(date.formatted(.dateTime.weekday(.abbreviated)))" }
        return "\(verb) \(resetMoment(date, now: now))"
    }

    /// A used-up limit's return, widest first. Within a day "back in 4h 59m" gives way to the clock time, "back 20:55",
    /// or to the day, "back Thu", once the reset passes midnight
    static func backPhrases(_ date: Date, now: Date, readsOnItsOwn: Bool = true) -> [String] {
        let back = resetPhrase(date, now: now, dayOnly: true, verb: "back", readsOnItsOwn: readsOnItsOwn)
        let ahead = date.timeIntervalSince(now)
        guard ahead > 0, ahead < countdown else { return [back] }
        let when = Calendar.current.isDate(date, inSameDayAs: now) ? clock(date) : date.formatted(.dateTime.weekday(.abbreviated))
        return [back, "back \(when)"]
    }

    /// How far ahead a reset reads as a countdown, "in 14h", rather than a day
    private static let countdown: TimeInterval = 86_400
}

/// Formats a provider day in the series' own timezone, so UTC and provider-dated series keep their labels
struct DayLabeler {
    let timeZone: TimeZone

    init(timeZoneID: String) {
        timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
    }

    private func style(_ base: Date.FormatStyle) -> Date.FormatStyle {
        var style = base
        style.timeZone = timeZone
        return style
    }

    /// "Sep 7"
    func short(_ date: Date) -> String {
        date.formatted(style(.dateTime.month(.abbreviated).day()))
    }

    /// "Thu Oct 1", as Paper's tooltips read, without the locale's comma
    func full(_ date: Date) -> String {
        "\(date.formatted(style(.dateTime.weekday(.abbreviated)))) \(short(date))"
    }

    /// "Thursday, October 1": VoiceOver
    func spoken(_ date: Date) -> String {
        date.formatted(style(.dateTime.weekday(.wide).month(.wide).day()))
    }

    func dayNumber(_ date: Date) -> String {
        date.formatted(style(.dateTime.day()))
    }

    func weekdayIndex(_ date: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.component(.weekday, from: date) - 1
    }
}
