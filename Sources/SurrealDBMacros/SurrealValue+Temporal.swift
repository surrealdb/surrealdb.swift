import Foundation

/// SurrealDB 4.0's `date`, `time`, `timestamp`, `interval`, `bigdecimal` and
/// `regex`. `SurrealValue` holds the first four in the units `cbor.2` carries
/// them in, and the last two as text.
///
/// Only `cbor.2` (negotiated with a 4.0 server) has a tag for each. Over
/// plain `cbor` a date and a timestamp travel as the datetime the server
/// itself widens them to, and a bigdecimal that fits a decimal as that
/// decimal, all of which a 4.0 server reads back into a field of the original
/// type. A time, an interval, a regex and a larger bigdecimal travel as their
/// text, as every one of the six does over JSON; in SurrealQL a cast
/// (`<time>$t`) turns the text back into the value.
extension SurrealValue {
    /// The days since 1970-01-01 a date holds: -262143-01-01 to
    /// +262142-12-31, of which the first and the last stand for `-infinity`
    /// and `infinity`.
    package static let dateDays: ClosedRange<Int32> = -96_465_292...95_026_236

    /// The whole seconds since 1970-01-01T00:00:00 a timestamp or a datetime
    /// holds: the first second of -262143 to the last of +262142. For a
    /// timestamp, the first instant and the last nanosecond stand for
    /// `-infinity` and `infinity`.
    package static let timestampSeconds: ClosedRange<Int64> = -8_334_601_228_800...8_210_266_876_799

    /// A time runs from 00:00:00 to 24:00:00, both included.
    package static let nanosecondsPerDay: UInt64 = 86_400_000_000_000

    /// Whether the server accepts the value: a date, time or timestamp must
    /// be within the kind's range, and a bigdecimal a number within its
    /// limits. `true` for every other kind.
    package var isWithinServerLimits: Bool {
        switch self {
        case .date(let days):
            Self.dateDays.contains(days)
        case .time(let nanoseconds):
            nanoseconds <= Self.nanosecondsPerDay
        case .timestamp(let seconds, let nanoseconds):
            Self.timestampSeconds.contains(seconds) && nanoseconds < 1_000_000_000
        case .bigDecimal(let text):
            Self.canonicalBigDecimal(text) != nil
        default:
            true
        }
    }

    /// The server's text for a date, time, timestamp, interval, bigdecimal or
    /// regex: what JSON carries, and what a cast such as `<date>` reads.
    /// `nil` for every other kind.
    package var textForm: String? {
        switch self {
        case .date(let days):
            if days == Self.dateDays.upperBound { return "infinity" }
            if days == Self.dateDays.lowerBound { return "-infinity" }
            return Self.dateText(days: Int64(days))
        case .time(let nanoseconds):
            return Self.timeText(seconds: nanoseconds / 1_000_000_000, nanoseconds: nanoseconds % 1_000_000_000)
        case .timestamp(let seconds, let nanoseconds):
            if seconds == Self.timestampSeconds.upperBound, nanoseconds == 999_999_999 { return "infinity" }
            if seconds == Self.timestampSeconds.lowerBound, nanoseconds == 0 { return "-infinity" }
            // Floored, so the time of day counts forwards before 1970 too.
            var (days, rest) = seconds.quotientAndRemainder(dividingBy: 86_400)
            if rest < 0 {
                days -= 1
                rest += 86_400
            }
            return Self.dateText(days: days) + "T" + Self.timeText(seconds: UInt64(rest), nanoseconds: UInt64(nanoseconds))
        case .interval(let months, let days, let microseconds):
            return Self.intervalText(months: months, days: days, microseconds: microseconds)
        case .bigDecimal(let text):
            return Self.canonicalBigDecimal(text) ?? text
        case .regex(let pattern):
            return pattern
        default:
            return nil
        }
    }

    /// `YYYY-MM-DD`. A year outside 0 to 9999 is written with its sign and
    /// at least four digits, as the server does (`+10000-01-01`).
    private static func dateText(days: Int64) -> String {
        let (year, month, day) = civilFromDays(days)
        let yearText = (0...9999).contains(year) ? pad(year, 4) : (year < 0 ? "-" : "+") + pad(year.magnitude, 4)
        return "\(yearText)-\(pad(month, 2))-\(pad(day, 2))"
    }

    /// `HH:MM:SS`, then the fraction in as many groups of three digits as it
    /// needs, as the server prints it (`.5` is `.500`).
    private static func timeText(seconds: UInt64, nanoseconds: UInt64) -> String {
        var text = "\(pad(seconds / 3_600, 2)):\(pad(seconds / 60 % 60, 2)):\(pad(seconds % 60, 2))"
        if nanoseconds == 0 { return text }
        if nanoseconds.isMultiple(of: 1_000_000) {
            text += "." + pad(nanoseconds / 1_000_000, 3)
        } else if nanoseconds.isMultiple(of: 1_000) {
            text += "." + pad(nanoseconds / 1_000, 6)
        } else {
            text += "." + pad(nanoseconds, 9)
        }
        return text
    }

    /// The ISO 8601 form the server prints: years and months from the
    /// months, then days, then the microseconds as hours, minutes and
    /// seconds, each with the microseconds' sign. Zero is `PT0S`.
    private static func intervalText(months: Int32, days: Int32, microseconds: Int64) -> String {
        var text = "P"
        if months / 12 != 0 { text += "\(months / 12)Y" }
        if months % 12 != 0 { text += "\(months % 12)M" }
        if days != 0 { text += "\(days)D" }
        if microseconds != 0 {
            text += "T"
            let sign = microseconds < 0 ? "-" : ""
            let magnitude = microseconds.magnitude
            let (hours, minutes) = (magnitude / 3_600_000_000, magnitude % 3_600_000_000 / 60_000_000)
            let (seconds, fraction) = (magnitude % 60_000_000 / 1_000_000, magnitude % 1_000_000)
            if hours != 0 { text += "\(sign)\(hours)H" }
            if minutes != 0 { text += "\(sign)\(minutes)M" }
            if seconds != 0 || fraction != 0 {
                text += "\(sign)\(seconds)"
                if fraction != 0 {
                    var digits = pad(fraction, 6)
                    while digits.hasSuffix("0") { digits.removeLast() }
                    text += "." + digits
                }
                text += "S"
            }
        }
        return text == "P" ? "PT0S" : text
    }

    private static func pad(_ value: some BinaryInteger, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    /// A datetime as RFC 3339 in UTC, as the server writes it (see
    /// `dateText` and `timeText`), to the microsecond: the most a `Date`
    /// holds near the present.
    package static func iso8601Fractional(_ date: Date) -> String {
        let sinceReference = date.timeIntervalSinceReferenceDate
        var whole = sinceReference.rounded(.down)
        var micros = ((sinceReference - whole) * 1_000_000).rounded()
        if micros == 1_000_000 {
            whole += 1
            micros = 0
        }
        // Millions of years out there's no calendar date to write.
        guard let seconds = Int64(exactly: whole), seconds.magnitude < 1 << 52 else { return "\(date)" }
        var (days, rest) = (seconds + 978_307_200).quotientAndRemainder(dividingBy: 86_400)
        if rest < 0 {
            days -= 1
            rest += 86_400
        }
        return dateText(days: days) + "T" + timeText(seconds: UInt64(rest), nanoseconds: UInt64(micros) * 1_000) + "Z"
    }

    /// Reads RFC 3339 as the server writes and reads it: a year of four to
    /// six digits, signed or not, `T`, `t` or a space before the time, any
    /// number of fractional digits, and `Z` or an offset. `nil` otherwise.
    package static func parseISO8601(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        var at = 0
        func number(_ length: ClosedRange<Int>) -> Int64? {
            let start = at
            var value: Int64 = 0
            while at < bytes.count, at - start < length.upperBound, (48...57).contains(bytes[at]) {
                value = value * 10 + Int64(bytes[at] - 48)
                at += 1
            }
            return length.contains(at - start) ? value : nil
        }
        func skip(_ allowed: String) -> Bool {
            guard at < bytes.count, allowed.utf8.contains(bytes[at]) else { return false }
            at += 1
            return true
        }

        let negative = text.hasPrefix("-")
        _ = skip("+-")
        guard let year = number(4...6), skip("-"), let month = number(2...2), skip("-"), let day = number(2...2),
              skip("Tt "), let hour = number(2...2), skip(":"), let minute = number(2...2), skip(":"), let second = number(2...2),
              (1...12).contains(month), hour < 24, minute < 60, second < 60
        else { return nil }
        var fraction = 0.0
        if skip(".") {
            let start = at
            while at < bytes.count, (48...57).contains(bytes[at]) { at += 1 }
            guard at > start, let value = Double("0." + String(decoding: bytes[start..<at], as: UTF8.self)) else { return nil }
            fraction = value
        }
        var offset: Int64 = 0
        if !skip("Zz") {
            let sign: Int64 = text.utf8.dropFirst(at).first == UInt8(ascii: "-") ? -1 : 1
            guard skip("+-"), let hours = number(2...2), skip(":"), let minutes = number(2...2), hours < 24, minutes < 60 else { return nil }
            offset = sign * (hours * 3_600 + minutes * 60)
        }
        let signedYear = negative ? -year : year
        let days = daysFromCivil(year: signedYear, month: month, day: day)
        // The 31st of a shorter month counts on into the next.
        guard at == bytes.count, civilFromDays(days) == (signedYear, month, day) else { return nil }
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offset
        return Date(timeIntervalSinceReferenceDate: Double(seconds - 978_307_200) + fraction)
    }

    // Howard Hinnant's day counts for the proleptic Gregorian calendar, which
    // Foundation's calendars don't offer for years this far out.

    /// The days from 1970-01-01 to a date.
    package static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// The date a number of days from 1970-01-01.
    package static func civilFromDays(_ days: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (month <= 2 ? yoe + era * 400 + 1 : yoe + era * 400, month, day)
    }
}
