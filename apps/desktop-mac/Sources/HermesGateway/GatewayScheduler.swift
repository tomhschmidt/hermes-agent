import Foundation

/// A scheduled piece of work that can be cancelled before it fires.
public protocol GatewayCancellable: Sendable {
    func cancel()
}

/// Time source + one-shot timer used by the channel and the client for request timeouts, the
/// heartbeat and the connect deadline. Injected so tests drive time deterministically (the
/// TypeScript suite's fake timers) instead of sleeping.
public protocol GatewayScheduler: Sendable {
    /// Monotonic time since an arbitrary origin.
    var now: Duration { get }
    /// Run `work` once, `delay` from now. The scheduler may call it from any thread.
    func schedule(after delay: Duration, _ work: @escaping @Sendable () -> Void) -> any GatewayCancellable
}

/// `ContinuousClock` + `Task.sleep`; what the app uses.
public struct SystemGatewayScheduler: GatewayScheduler {
    private let origin = ContinuousClock.now

    public init() {}

    public var now: Duration {
        origin.duration(to: ContinuousClock.now)
    }

    public func schedule(after delay: Duration, _ work: @escaping @Sendable () -> Void) -> any GatewayCancellable {
        let task = Task {
            try await Task.sleep(for: delay)
            work()
        }
        return TaskCancellable(task: task)
    }

    private struct TaskCancellable: GatewayCancellable {
        let task: Task<Void, any Error>

        func cancel() {
            task.cancel()
        }
    }
}

extension Duration {
    /// Whole milliseconds, the unit the TypeScript client and its error copy use.
    var wholeMilliseconds: Int64 {
        components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
    }

    var doubleMilliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}

/// `NSLock`-guarded mutable state; the one synchronisation primitive these classes use.
/// (`Synchronization.Mutex` needs macOS 15; the floor is 14.)
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
