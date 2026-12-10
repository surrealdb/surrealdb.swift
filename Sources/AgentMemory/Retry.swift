import Foundation

public enum Retry {
    static let backoffSeconds: [TimeInterval] = [0.25, 0.5, 1.0]

    public static func backoffSchedule(maxRetries: Int) -> [TimeInterval] {
        let capped = max(0, min(maxRetries, backoffSeconds.count))
        return Array(backoffSeconds.prefix(capped))
    }

    /// The wait before retry `attempt` (counted from 0): the schedule's entry,
    /// or 1 s past the schedule's end.
    static func delay(_ schedule: [TimeInterval], attempt: Int) -> TimeInterval {
        attempt < schedule.count ? schedule[attempt] : 1.0
    }

    /// A wait of `seconds` in nanoseconds: none for a value that is not finite
    /// or not positive, and `UInt64.max` for one too long to count.
    static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let nanoseconds = seconds * 1_000_000_000
        return nanoseconds < Double(UInt64.max) ? UInt64(nanoseconds) : .max
    }

    public static func shouldRetry(method: String, status: Int?, attempt: Int, maxRetries: Int, idempotent: Bool = false) -> Bool {
        if attempt >= maxRetries { return false }
        // GET is always safe to retry. Other verbs are retried only when the
        // caller marks the request idempotent (for example, a write carrying an
        // Idempotency-Key that the server deduplicates).
        if method.uppercased() != "GET" && !idempotent { return false }
        guard let status else { return true }
        return status >= 500
    }
}
