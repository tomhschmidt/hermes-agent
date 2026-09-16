import Foundation
import HermesContract
import Testing
@testable import HermesGateway

/// Deterministic scheduler: time only moves when a test calls `advance`.
final class ManualScheduler: GatewayScheduler, @unchecked Sendable {
    private struct Entry {
        let id: UUID
        let fireAt: Duration
        let order: Int
        let work: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var current: Duration = .zero
    private var entries: [Entry] = []
    private var counter = 0

    var now: Duration {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func schedule(after delay: Duration, _ work: @escaping @Sendable () -> Void) -> any GatewayCancellable {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        let entry = Entry(id: UUID(), fireAt: current + delay, order: counter, work: work)
        entries.append(entry)
        return Handle { [weak self] in self?.cancel(entry.id) }
    }

    /// Move time forward, firing due timers in fire-time order (timers a callback schedules inside
    /// the window fire in the same pass).
    func advance(_ delta: Duration) {
        let target = now + delta
        while true {
            lock.lock()
            let due = entries.filter { $0.fireAt <= target }.sorted { ($0.fireAt, $0.order) < ($1.fireAt, $1.order) }
            guard let next = due.first else {
                current = target
                lock.unlock()
                return
            }
            entries.removeAll { $0.id == next.id }
            current = max(current, next.fireAt)
            lock.unlock()
            next.work()
        }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func cancel(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.id == id }
    }

    private struct Handle: GatewayCancellable {
        let onCancel: @Sendable () -> Void

        func cancel() {
            onCancel()
        }
    }
}

/// Records every frame the channel sends.
final class SpyTransport: JsonRpcTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [String] = []
    var failSends = false

    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    var sentJSON: [JSONValue] {
        sent.compactMap { JSONValue(data: Data($0.utf8)) }
    }

    var last: JSONValue? {
        sentJSON.last
    }

    func send(_ text: String) throws {
        if failSends {
            throw GatewayError.transport("send failed")
        }
        lock.lock()
        frames.append(text)
        lock.unlock()
    }
}

/// WebSocket stand-in the client dials through `socketFactory`; tests drive open/close/frames.
final class FakeSocket: GatewaySocket, @unchecked Sendable {
    let url: URL
    let callbacks: GatewaySocketCallbacks
    private let lock = NSLock()
    private var open = false
    private var frames: [String] = []

    init(url: URL, callbacks: GatewaySocketCallbacks) {
        self.url = url
        self.callbacks = callbacks
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open
    }

    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    var sentJSON: [JSONValue] {
        sent.compactMap { JSONValue(data: Data($0.utf8)) }
    }

    var lastRequest: JSONValue? {
        sentJSON.last
    }

    func send(_ text: String) throws {
        lock.lock()
        frames.append(text)
        lock.unlock()
    }

    func close() {
        lock.lock()
        open = false
        lock.unlock()
        callbacks.onClose(1000)
    }

    // Test drivers

    func serverOpens() {
        lock.lock()
        open = true
        lock.unlock()
        callbacks.onOpen()
    }

    func serverFrame(_ value: JSONValue) {
        let data = try! JSONEncoder.contract.encode(value)
        callbacks.onMessage(String(decoding: data, as: UTF8.self))
    }

    func serverEvent(_ type: String, sessionId: String? = nil, seq: Int? = nil, payload: JSONValue? = nil) {
        var params: [String: JSONValue] = ["type": .string(type)]
        if let sessionId { params["session_id"] = .string(sessionId) }
        if let seq { params["seq"] = .number(Double(seq)) }
        if let payload { params["payload"] = payload }
        serverFrame(.object(["jsonrpc": "2.0", "method": "event", "params": .object(params)]))
    }

    func serverError() {
        callbacks.onError(GatewayError.transport("refused"))
    }
}

/// Collects every `FakeSocket` a client dialled.
final class SocketPool: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeSocket] = []

    var factory: GatewaySocketFactory {
        { [self] url, callbacks in
            let socket = FakeSocket(url: url, callbacks: callbacks)
            self.lock.lock()
            self.sockets.append(socket)
            self.lock.unlock()
            return socket
        }
    }

    var all: [FakeSocket] {
        lock.lock()
        defer { lock.unlock() }
        return sockets
    }

    var last: FakeSocket {
        all.last!
    }
}

/// Poll until `condition` holds (replay runs in a detached task after `connect` resolves).
func eventually(
    timeout: Duration = .seconds(3),
    _ condition: @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Shared list that test closures append to from any thread.
final class Recorder<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    var values: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

func obj(_ pairs: [String: JSONValue]) -> JSONValue {
    .object(pairs)
}
