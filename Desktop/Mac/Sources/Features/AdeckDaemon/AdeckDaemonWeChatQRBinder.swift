#if os(macOS)
import Foundation

/// Normalized QR login state returned by AdeckDaemon's WeChat Claw poll endpoint.
enum AdeckDaemonWeChatQRPollStatus: Equatable, Sendable {
    case wait
    case scanned
    case confirmed
    case expired
    case unknown(String)

    init(rawStatus: String) {
        let normalized = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "", "wait":
            self = .wait
        case "scanned", "scaned":
            // WeChat iLink returns "scaned" (single 'n'); newer daemons normalize
            // to "scanned". Accept both so old/new daemon pairs behave identically.
            self = .scanned
        case "confirmed":
            self = .confirmed
        case "expired":
            self = .expired
        default:
            self = .unknown(normalized)
        }
    }
}

/// Disposition for an error thrown by a single WeChat QR poll request.
enum AdeckDaemonWeChatQRPollErrorAction: Equatable, Sendable {
    case cancelled
    case retryAfter(TimeInterval)
    case fail(String)
}

/// Terminal result of a WeChat Claw QR binding poll loop.
enum AdeckDaemonWeChatQRBindOutcome: Equatable, Sendable {
    case confirmed
    case expired
    case timedOut
    case cancelled
    case failed(String)
}

/// Shared WeChat Claw QR binding poll policy and state machine used by both
/// Bot Settings and AdeckDaemon Settings so QR binding handles ~30s server-side
/// long-polling, upstream `"scaned"` spelling, and transient network/timeout
/// retries without prematurely wiping the QR code or deleting the pending channel.
enum AdeckDaemonWeChatQRBindingPolicy {
    static let totalBindingTimeout: TimeInterval = 300
    static let maxConsecutiveTransientFailures = 5
    static let transientErrorBackoffSeconds: TimeInterval = 2.0
    static let scannedRepollDelaySeconds: TimeInterval = 1.5
    static let fastResponseRepollDelaySeconds: TimeInterval = 1.0
    static let longPollRepollDelaySeconds: TimeInterval = 0.25

    static func classifyPollError(
        _ error: Error,
        consecutiveFailures: Int,
        maxConsecutiveFailures: Int = maxConsecutiveTransientFailures
    ) -> AdeckDaemonWeChatQRPollErrorAction {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return .cancelled
            }
            switch urlError.code {
            case .timedOut,
                 .networkConnectionLost,
                 .cannotConnectToHost,
                 .notConnectedToInternet,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .badServerResponse:
                if consecutiveFailures < maxConsecutiveFailures {
                    return .retryAfter(transientErrorBackoffSeconds)
                }
                return .fail(urlError.localizedDescription)
            default:
                return .fail(urlError.localizedDescription)
            }
        }

        let nsError = error as NSError
        if nsError.domain == "AdeckDaemon" {
            // Non-recoverable client/channel errors (e.g. HTTP 404 when the pending channel was removed).
            if (400..<500).contains(nsError.code) {
                return .fail(nsError.localizedDescription)
            }
            // Transient daemon/upstream 5xx (including older daemons returning HTTP 500 on upstream long-poll timeout).
            if nsError.code >= 500 && consecutiveFailures < maxConsecutiveFailures {
                return .retryAfter(transientErrorBackoffSeconds)
            }
            return .fail(nsError.localizedDescription)
        }

        if nsError.domain == NSPOSIXErrorDomain,
           consecutiveFailures < maxConsecutiveFailures {
            return .retryAfter(transientErrorBackoffSeconds)
        }

        return .fail(error.localizedDescription)
    }

    static func nextPollDelay(
        for status: AdeckDaemonWeChatQRPollStatus,
        pollDuration: TimeInterval
    ) -> TimeInterval {
        switch status {
        case .scanned:
            return scannedRepollDelaySeconds
        case .wait, .unknown:
            return pollDuration < 1.0 ? fastResponseRepollDelaySeconds : longPollRepollDelaySeconds
        case .confirmed, .expired:
            return 0
        }
    }

    /// Runs the WeChat QR long-poll loop until confirmation, expiration, cancellation,
    /// unrecoverable failure, or overall deadline expiry.
    static func runPollLoop(
        totalTimeout: TimeInterval = totalBindingTimeout,
        maxConsecutiveFailures: Int = maxConsecutiveTransientFailures,
        poll: @Sendable () async throws -> AdeckDaemonClient.WeChatQRPollResult,
        onStatusChange: @MainActor @Sendable (AdeckDaemonWeChatQRPollStatus) -> Void,
        sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(for: .seconds(seconds))
        },
        now: @Sendable () -> Date = { Date() }
    ) async -> AdeckDaemonWeChatQRBindOutcome {
        let deadline = now().addingTimeInterval(totalTimeout)
        var consecutiveFailures = 0
        var lastStatus: AdeckDaemonWeChatQRPollStatus?

        while !Task.isCancelled && now() < deadline {
            let pollStart = now()
            do {
                let result = try await poll()
                if Task.isCancelled { return .cancelled }
                consecutiveFailures = 0

                let status = AdeckDaemonWeChatQRPollStatus(rawStatus: result.status)
                if status != lastStatus {
                    lastStatus = status
                    await onStatusChange(status)
                }

                switch status {
                case .confirmed:
                    return .confirmed
                case .expired:
                    return .expired
                case .scanned, .wait, .unknown:
                    let elapsed = max(0, now().timeIntervalSince(pollStart))
                    let delay = nextPollDelay(for: status, pollDuration: elapsed)
                    let remaining = deadline.timeIntervalSince(now())
                    if remaining <= 0 {
                        return .timedOut
                    }
                    do {
                        try await sleep(min(delay, remaining))
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        if Task.isCancelled { return .cancelled }
                    }
                }
            } catch {
                if Task.isCancelled { return .cancelled }
                consecutiveFailures += 1
                switch classifyPollError(
                    error,
                    consecutiveFailures: consecutiveFailures,
                    maxConsecutiveFailures: maxConsecutiveFailures
                ) {
                case .cancelled:
                    return .cancelled
                case .fail(let message):
                    return .failed(message)
                case .retryAfter(let delay):
                    let remaining = deadline.timeIntervalSince(now())
                    if remaining <= 0 {
                        return .timedOut
                    }
                    do {
                        try await sleep(min(delay, remaining))
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        if Task.isCancelled { return .cancelled }
                    }
                }
            }
        }

        return Task.isCancelled ? .cancelled : .timedOut
    }
}

#endif
