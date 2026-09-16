import Foundation
import Testing
@testable import HermesGateway

// Port of apps/shared/src/reconnect-backoff.test.ts.
@Suite("reconnectBackoffDelayMs")
struct ReconnectBackoffTests {
    private func options(random: Double, base: Double = 300, cap: Double = 15_000, jitter: Bool = true) -> ReconnectBackoffOptions {
        var options = ReconnectBackoffOptions()
        options.baseDelay = .milliseconds(base)
        options.cap = .milliseconds(cap)
        options.jitter = jitter
        options.random = { random }
        return options
    }

    @Test("increases the delay ceiling across consecutive failed attempts")
    func ceilingGrows() {
        let delays = (0...4).map { reconnectBackoffDelayMs(attempt: $0, options: options(random: 1)) }
        #expect(delays == [300, 600, 1200, 2400, 4800])
    }

    @Test("caps the delay ceiling instead of growing unbounded")
    func caps() {
        #expect(reconnectBackoffDelayMs(attempt: 10, options: options(random: 1)) == 15_000)
        #expect(reconnectBackoffDelayMs(attempt: 50, options: options(random: 1)) == 15_000)
    }

    @Test("applies full jitter: delay is uniformly within [0, ceiling)")
    func fullJitter() {
        #expect(reconnectBackoffDelayMs(attempt: 3, options: options(random: 0)) == 0)
        #expect(reconnectBackoffDelayMs(attempt: 3, options: options(random: 0.5)) == 1200)
        #expect(abs(reconnectBackoffDelayMs(attempt: 3, options: options(random: 0.999)) - 2400 * 0.999) < 1e-5)
    }

    @Test("resets to the attempt-0 ceiling after the caller passes attempt back to 0")
    func resets() {
        #expect(reconnectBackoffDelayMs(attempt: 2, options: options(random: 1)) == 1200)
        #expect(reconnectBackoffDelayMs(attempt: 0, options: options(random: 1)) == 300)
    }

    @Test("treats negative attempts as attempt 0")
    func negativeAttempts() {
        #expect(reconnectBackoffDelayMs(attempt: -5, options: options(random: 1)) == 300)
    }

    @Test("uses sane defaults")
    func defaults() {
        var defaults = ReconnectBackoffOptions()
        defaults.random = { 1 }
        #expect(reconnectBackoffDelayMs(attempt: 0, options: defaults) == 300)
        #expect(reconnectBackoffDelayMs(attempt: 100, options: defaults) == 15_000)
    }

    @Test("jitter disabled returns the exact ceiling")
    func noJitter() {
        let ladder = (0...3).map { reconnectBackoffDelayMs(attempt: $0, options: options(random: 0.1, base: 1000, cap: 30_000, jitter: false)) }
        #expect(ladder == [1000, 2000, 4000, 8000])
        #expect(reconnectBackoffDelayMs(attempt: 99, options: options(random: 0.1, base: 1000, cap: 30_000, jitter: false)) == 30_000)
        #expect(reconnectBackoffDelayMs(attempt: 10_000, options: options(random: 0.1, jitter: false)) <= 15_000)
        #expect(reconnectBackoffDelay(attempt: 1, options: options(random: 0.1, jitter: false)) == .milliseconds(600))
    }
}
