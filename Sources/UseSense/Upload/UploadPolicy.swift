import Foundation

// MARK: - Limits, retry rules and classification (UPLOAD-v1 section 2)
//
// Pure functions, so the rules are tested without a network or a clock.

/// The timing rules every upload follows.
@_spi(UseSenseAddress) public struct UploadLimits: Equatable, Sendable {
    /// Waits before retry 1, 2 and 3.
    public var backoff: [TimeInterval] = [1, 2, 4]
    /// The longest a 429's Retry-After is honoured.
    public var retryAfterCap: TimeInterval = 10
    /// No bytes moving for this long while sending ends the attempt.
    public var idleTimeout: TimeInterval = 20
    /// The whole item, every attempt and wait (offline time not counted).
    public var totalTimeout: TimeInterval = 120
    /// Slow hints while sending: no progress for 8 s, then 30 s.
    public var slowAfter: TimeInterval = 8
    public var verySlowAfter: TimeInterval = 30
    /// While checking the server is working, not the network: the hints
    /// come later (past the "usually under 10 seconds" cue).
    public var checkingSlowAfter: TimeInterval = 20
    public var checkingVerySlowAfter: TimeInterval = 40
    /// How often the watchdog looks.
    public var tick: TimeInterval = 0.25

    public static let standard = UploadLimits()

    public init() {}

    public var maxRetries: Int { backoff.count }
}

/// What to do with one attempt's outcome.
@_spi(UseSenseAddress) public enum UploadRetryDecision: Equatable, Sendable {
    /// Hand the response to the caller (2xx, or a status that never retries).
    case deliver
    /// Wait, then try again.
    case retry(after: TimeInterval)
    /// Retries exhausted on a retryable outcome.
    case giveUp
}

@_spi(UseSenseAddress) public enum UploadRetryPolicy {
    /// The rules: a network error with no response, 5xx, or 429 retry (3
    /// times, 1 s, 2 s, 4 s; 429 honours Retry-After clamped to 10 s). Any
    /// other status is delivered as it is: other 4xx never retry.
    /// - Parameters:
    ///   - status: the response's status, nil when no response arrived.
    ///   - retriesSoFar: retries already made for this item.
    public static func decide(status: Int?, retryAfter: String?, retriesSoFar: Int, limits: UploadLimits = .standard) -> UploadRetryDecision {
        let retryable: Bool
        switch status {
        case nil: retryable = true
        case let s? where s == 429 || s >= 500: retryable = true
        default: retryable = false
        }
        guard retryable else { return .deliver }
        guard retriesSoFar < limits.maxRetries else {
            // A final 5xx / 429 response still goes to the caller, which
            // knows the route's error codes; no response at all gives up.
            return status == nil ? .giveUp : .deliver
        }
        var delay = limits.backoff[retriesSoFar]
        if status == 429, let raw = retryAfter, let seconds = parseRetryAfter(raw) {
            delay = seconds
        }
        return .retry(after: min(max(0, delay), status == 429 ? limits.retryAfterCap : delay))
    }

    /// Retry-After as seconds (a number, or an HTTP date).
    static func parseRetryAfter(_ raw: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(trimmed) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: trimmed) { return max(0, date.timeIntervalSince(now)) }
        return nil
    }
}

/// How a finished upload ends for the person (needsRetake vs failed).
@_spi(UseSenseAddress) public enum UploadOutcome: Equatable, Sendable {
    case done
    /// The server refused the content: the reason code and plain words.
    case needsRetake(reason: String, message: String)
    /// Not the content: the transfer or the server. `retryable` offers Try again.
    case failed(message: String, retryable: Bool)

    /// Classify a server answer.
    /// - 2xx with `status: failed` and a reason: the document was read and
    ///   refused (`incomplete` and `too_large` included: a new send is the
    ///   remedy, with the server's words when it gives them).
    /// - 413: too large.
    /// - 422: a vision or content refusal (e.g. `interior_image`).
    /// - 5xx / 429 after retries, or other statuses: failed, retryable for
    ///   5xx/429, not for other 4xx.
    public static func classify(status: Int, body: [String: Any]?, words: (_ reason: String, _ serverMessage: String?) -> String) -> UploadOutcome {
        let message = body?["message"] as? String
        if (200..<300).contains(status) {
            if body?["status"] as? String == "failed" {
                let reason = body?["reason"] as? String ?? "unreadable"
                if reason == "provider" {
                    // Nothing wrong with the photo: the reader upstream is out.
                    return .failed(message: words(reason, message), retryable: true)
                }
                return .needsRetake(reason: reason, message: words(reason, message))
            }
            return .done
        }
        let code = body?["code"] as? String
        if status == 413 { return .needsRetake(reason: "too_large", message: words("too_large", message)) }
        if status == 422 { return .needsRetake(reason: code ?? "invalid", message: words(code ?? "invalid", body?["error"] as? String)) }
        if status == 429 || status >= 500 { return .failed(message: words(code ?? "server", nil), retryable: true) }
        return .failed(message: words(code ?? "rejected", body?["error"] as? String), retryable: false)
    }
}

/// The face scan sheet's bar (UPLOAD-v1 section 3): real bytes drive 0 to
/// 0.85 while sending, then the checking stage eases 0.85 to 0.97 by time
/// until the answer.
@_spi(UseSenseAddress) public enum UploadProgressMapping {
    public static let sendingEnd = 0.85
    public static let checkingEnd = 0.97
    public static let checkingTau: TimeInterval = 4

    /// Bar position for bytes sent.
    public static func sending(sent: Int64, total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return sendingEnd * min(1, max(0, Double(sent) / Double(total)))
    }

    /// Bar position `elapsed` seconds into checking.
    public static func checking(elapsed: TimeInterval) -> Double {
        let t = max(0, elapsed)
        return checkingEnd - (checkingEnd - sendingEnd) * exp(-t / checkingTau)
    }
}
