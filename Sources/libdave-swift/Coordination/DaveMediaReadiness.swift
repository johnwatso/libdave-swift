import Foundation

/// A wait uses a monotonic deadline. The wall-clock companion is only for
/// diagnostic snapshots and callers evaluating the watchdog at a given date.
struct DaveMediaReadiness: Sendable {
    private struct Wait {
        let startedAt = ContinuousClock.now
        let date = Date()
        let timeout: TimeInterval
        let reason: String
    }

    var isReady = false
    private var wait: Wait?
    private var expiry: DaveWatchdogDiagnostics?
    private var task: Task<Void, Never>?
    var isWaiting: Bool { wait != nil }

    func cancel() { task?.cancel() }

    mutating func clear() {
        cancel()
        task = nil
        wait = nil
        // Retain the last expiry after a terminal failure for diagnostics.
    }

    mutating func start(
        reason: String,
        timeout: TimeInterval,
        onExpiry: @escaping @Sendable (ContinuousClock.Instant) async -> Void
    ) {
        clear()
        expiry = nil
        let seconds = timeout.isFinite ? max(0, timeout) : 0
        let next = Wait(timeout: seconds, reason: reason)
        wait = next
        task = Task {
            if seconds > 0 {
                do {
                    try await Task.sleep(until: next.startedAt + .seconds(seconds), clock: .continuous)
                } catch { return }
            }
            guard !Task.isCancelled else { return }
            await onExpiry(next.startedAt)
        }
    }

    func evaluate(now: Date? = nil) -> DaveMediaReadinessWatchdogStatus {
        guard !isReady, let wait else { return .inactive }
        let duration = (ContinuousClock.now - wait.startedAt).components
        let elapsed = now?.timeIntervalSince(wait.date)
            ?? (TimeInterval(duration.seconds) + TimeInterval(duration.attoseconds) * 1e-18)
        let remaining = wait.timeout - elapsed
        if remaining > 0 { return .pending(secondsRemaining: remaining) }
        return .timedOut(reason: wait.reason, recoveryHint: .recreateSession)
    }

    mutating func expire(startedAt: ContinuousClock.Instant) -> String? {
        guard wait?.startedAt == startedAt,
              case .timedOut(let reason, _) = evaluate() else { return nil }
        expiry = diagnostics
        return reason
    }

    var diagnostics: DaveWatchdogDiagnostics {
        switch evaluate() {
        case .inactive:
            return expiry ?? .inactive
        case .pending(let secondsRemaining):
            return DaveWatchdogDiagnostics(
                state: .pending, reason: wait?.reason, startedAt: wait?.date,
                timeout: wait?.timeout, secondsRemaining: secondsRemaining
            )
        case .timedOut(let reason, let hint):
            return DaveWatchdogDiagnostics(
                state: .timedOut, reason: reason, startedAt: wait?.date,
                timeout: wait?.timeout, secondsRemaining: 0, recoveryHint: hint
            )
        }
    }
}
