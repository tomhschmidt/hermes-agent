import Foundation

/// Exponential reconnect backoff shared by every Hermes front-end socket
/// (`apps/shared/src/reconnect-backoff.ts`).
///
/// Default is full jitter: a bare exponential still lets every client in a fleet retry in lockstep
/// after a gateway restart. Full jitter (AWS's "Exponential Backoff And Jitter") sleeps a random
/// duration between 0 and the exponential ceiling. `jitter: false` returns the ceiling itself — the
/// deterministic ladder a "reconnecting in Ns" banner renders.
public struct ReconnectBackoffOptions: Sendable {
    /// Delay for the first retry (attempt 0) before jitter is applied.
    public var baseDelay: Duration = .milliseconds(300)
    /// Ceiling on the exponential delay before jitter is applied.
    public var cap: Duration = .seconds(15)
    /// Full jitter (default) or the bare ceiling.
    public var jitter = true
    /// Uniform sample in `[0, 1)`; injectable so tests read the ceiling through the value.
    public var random: @Sendable () -> Double = { Double.random(in: 0..<1) }

    public init() {}
}

// 2 ** attempt overflows long before it matters; the clamp keeps the arithmetic finite.
private let maxExponent = 32

/// Delay before reconnect attempt number `attempt` (0-indexed: the first retry after the initial
/// failure is `attempt = 0`). With jitter the value lies in `[0, min(cap, base * 2 ** attempt))`;
/// without it, it IS that ceiling. Negative attempts count as 0.
public func reconnectBackoffDelayMs(attempt: Int, options: ReconnectBackoffOptions = .init()) -> Double {
    let exponent = min(max(0, attempt), maxExponent)
    let ceiling = min(options.cap.doubleMilliseconds, options.baseDelay.doubleMilliseconds * pow(2, Double(exponent)))
    return options.jitter ? options.random() * ceiling : ceiling
}

public func reconnectBackoffDelay(attempt: Int, options: ReconnectBackoffOptions = .init()) -> Duration {
    .milliseconds(reconnectBackoffDelayMs(attempt: attempt, options: options))
}
