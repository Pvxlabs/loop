import Foundation

/// Shared timestamp, provider display, and relative-time formatters used across macOS and iOS.
public enum TimestampParser {
    // Snapshot timestamps recur across rows, filters and inspector updates. Parse each
    // immutable value once instead of doing ICU work repeatedly on the UI thread.
    private static let parsedDates: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 2048
        return cache
    }()

    private static let withFraction: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
        return formatter
    }()

    private static let plain: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return formatter
    }()

    /// Native observations use Unix seconds; ISO timestamps may include microseconds.
    public static func date(from value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        if let date = parsedDates.object(forKey: value as NSString) { return date as Date }
        if let seconds = TimeInterval(value), seconds.isFinite,
           seconds >= Date.distantPast.timeIntervalSince1970,
           seconds <= Date.distantFuture.timeIntervalSince1970 {
            let date = Date(timeIntervalSince1970: seconds)
            parsedDates.setObject(date as NSDate, forKey: value as NSString)
            return date
        }
        // DateFormatter accepts three fraction digits, so normalize ISO microseconds.
        var normalized = value
        if let dot = value.firstIndex(of: ".") {
            var index = value.index(after: dot)
            var kept = 0
            while index < value.endIndex, value[index].isNumber {
                if kept < 3 { index = value.index(after: index); kept += 1 }
                else { break }
            }
            var tail = index
            while tail < value.endIndex, value[tail].isNumber { tail = value.index(after: tail) }
            let fraction = value[value.index(after: dot)..<index]
            normalized = String(value[value.startIndex..<dot]) + "." + fraction + String(value[tail...])
        }
        let date = withFraction.date(from: normalized) ?? plain.date(from: normalized)
        if let date { parsedDates.setObject(date as NSDate, forKey: value as NSString) }
        return date
    }
}

/// Provider routing identifiers are stable wire values (`claude`, `agy`, `pi`, `codex`).
/// The UI shows a human label while filters and copied metadata keep the raw value.
public enum ProviderDisplay {
    public static func name(for identifier: String?) -> String {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return "Unknown" }
        switch raw.lowercased() {
        case "claude": return "Claude"
        case "agy": return "Agy"
        case "pi": return "Pi"
        case "codex": return "Codex"
        default:
            return String(raw.prefix(1)).uppercased() + String(raw.dropFirst())
        }
    }
}

public enum RelativeTime {
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    public static func clock(_ date: Date?) -> String {
        guard let date else { return "—" }
        return clockFormatter.string(from: date)
    }

    public static func ago(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    public static func minutes(since date: Date?, now: Date = Date()) -> Int? {
        guard let date else { return nil }
        return max(0, Int(now.timeIntervalSince(date)) / 60)
    }

    public static func duration(from start: Date?, to end: Date?, now: Date = Date()) -> String {
        guard let start else { return "—" }
        let seconds = max(0, Int((end ?? now).timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return String(format: "%dm %02ds", minutes, seconds % 60) }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }
}
