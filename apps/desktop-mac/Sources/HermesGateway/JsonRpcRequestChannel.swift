import Foundation
import HermesContract

/// Anything that can carry one serialised JSON-RPC frame to the gateway. The channel never learns
/// whether that is a WebSocket, a child's stdin or a test spy; the owner feeds inbound text back
/// through `handleFrame`.
public protocol JsonRpcTransport: AnyObject, Sendable {
    func send(_ text: String) throws
}

/// What resets the heartbeat deadline.
public enum HeartbeatLiveness: Sendable {
    /// Only a `gateway.ping` pong or a response to one of our requests — a backend whose request
    /// loop is wedged but still streams deltas is dead for the caller and must be dropped.
    case response
    /// Every inbound frame, notifications included (the desktop/web WebSocket contract).
    case anyInbound
}

public struct JsonRpcRequestChannelOptions: Sendable {
    public var createRequestId: (@Sendable (Int) -> GatewayRequestId)?
    public var requestIdPrefix = "r"
    public var requestTimeout: Duration = .seconds(120)
    public var heartbeatInterval: Duration = JsonRpcRequestChannel.defaultHeartbeatInterval
    public var heartbeatDeadline: Duration = JsonRpcRequestChannel.defaultHeartbeatDeadline
    public var heartbeatLiveness: HeartbeatLiveness = .response
    /// Decoded `event` notification.
    public var onEvent: (@Sendable (GatewayEvent) -> Void)?
    /// The heartbeat deadline passed or a heartbeat send threw; the owner drops the transport.
    public var onHeartbeatFailure: (@Sendable (GatewayError) -> Void)?
    /// A server→client request nobody handled (already answered `-32601` so the backend does not
    /// wait out its deadline against a client with no handler); the owner logs it.
    public var onUnhandledRequest: (@Sendable (UnhandledServerRequest) -> Void)?
    public var scheduler: any GatewayScheduler = SystemGatewayScheduler()

    public init() {}
}

/// The transport-agnostic half of a JSON-RPC gateway connection: request ids, the pending map
/// with per-call timeouts and task cancellation, response → typed error mapping, event decoding,
/// server→client request delivery and the `gateway.ping` heartbeat. Owners (`JsonRpcGatewayClient`
/// over WebSocket) supply a `JsonRpcTransport` per connection generation and call `handleFrame`
/// for every inbound text frame. Callbacks run synchronously on the calling thread.
public final class JsonRpcRequestChannel: @unchecked Sendable {
    // Keepalive + dead-connection detection. A silent drop (macOS sleep, proxy idle timeout, VPN
    // reconnect) kills the TCP socket without a close event, so the client would hang forever.
    public static let defaultHeartbeatInterval: Duration = .seconds(15)
    public static let defaultHeartbeatDeadline: Duration = .seconds(45)
    static let maxOutstandingPings = 8

    private struct PendingCall {
        let method: String
        let continuation: CheckedContinuation<JSONValue, any Error>
        var timer: (any GatewayCancellable)?
    }

    private struct State {
        var nextId = 0
        var pending: [GatewayRequestId: PendingCall] = [:]
        /// Ids whose task was cancelled before the pending entry existed.
        var cancelledBeforeRegister: Set<GatewayRequestId> = []
        var transport: (any JsonRpcTransport)?
        var heartbeatTimer: (any GatewayCancellable)?
        var heartbeatSequence = 0
        var outstandingPings: [String] = []
        var lastLivenessAt: Duration = .zero
        var requestHandlers: [(id: UUID, handler: ServerRequestHandler)] = []
    }

    private let state = Locked(State())
    private let options: JsonRpcRequestChannelOptions
    private let scheduler: any GatewayScheduler

    public init(options: JsonRpcRequestChannelOptions = .init()) {
        self.options = options
        self.scheduler = options.scheduler
    }

    public var defaultRequestTimeout: Duration {
        options.requestTimeout
    }

    public var isConnected: Bool {
        state.withLock { $0.transport != nil }
    }

    /// Bind a new connection generation. Any previous generation's heartbeat stops; its pending
    /// calls are the owner's to reject.
    public func attach(_ transport: any JsonRpcTransport) {
        stopHeartbeat()
        state.withLock {
            $0.transport = transport
            $0.lastLivenessAt = scheduler.now
        }
    }

    /// Drop the transport and fail every in-flight call with `error`.
    public func detach(_ error: any Error) {
        stopHeartbeat()
        let calls = state.withLock { state -> [PendingCall] in
            state.transport = nil
            let calls = Array(state.pending.values)
            state.pending.removeAll()
            return calls
        }
        for call in calls {
            call.timer?.cancel()
            call.continuation.resume(throwing: error)
        }
    }

    /// True while `transport` is the bound generation (owners gate stale socket callbacks on this).
    public func owns(_ transport: any JsonRpcTransport) -> Bool {
        state.withLock { $0.transport === transport }
    }

    /// Send a request and await its response. A per-call `timeout` of zero disables the timer.
    /// Cancelling the calling task drops the pending call immediately (no dangling continuation);
    /// server-side cancellation is a separate cooperative RPC where it matters.
    public func request(
        _ method: String,
        params: JSONValue = .object([:]),
        timeout: Duration? = nil,
        notConnectedError: @Sendable () -> any Error = { GatewayError.notConnected("gateway not connected") }
    ) async throws -> JSONValue {
        let timeout = timeout ?? options.requestTimeout
        let (transport, id) = state.withLock { state -> ((any JsonRpcTransport)?, GatewayRequestId) in
            state.nextId += 1
            return (state.transport, makeRequestId(state.nextId))
        }
        guard let transport else {
            throw notConnectedError()
        }
        try Task.checkCancellation()

        let frame = String.jsonRpcFrame(["id": id.json, "method": .string(method), "params": params])

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, any Error>) in
                let alreadyCancelled = state.withLock { state -> Bool in
                    if state.cancelledBeforeRegister.remove(id) != nil {
                        return true
                    }
                    var call = PendingCall(method: method, continuation: continuation, timer: nil)
                    if timeout > .zero {
                        call.timer = scheduler.schedule(after: timeout) { [weak self] in
                            self?.timeOut(id: id, method: method, timeout: timeout)
                        }
                    }
                    state.pending[id] = call
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    try transport.send(frame)
                } catch {
                    if let call = clearPending(id) {
                        call.continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            let call = state.withLock { state -> PendingCall? in
                if let call = state.pending.removeValue(forKey: id) {
                    return call
                }
                state.cancelledBeforeRegister.insert(id)
                return nil
            }
            call?.timer?.cancel()
            call?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Register a handler for server→client requests (clarify, approval, sudo, …). Handlers are
    /// tried in registration order until one accepts (returns `true`); an unhandled request is
    /// answered `-32601` so the backend never waits out its deadline against a client that cannot
    /// answer.
    public func onRequest(_ handler: @escaping ServerRequestHandler) -> GatewaySubscription {
        let id = UUID()
        state.withLock { $0.requestHandlers.append((id: id, handler: handler)) }
        return GatewaySubscription { [weak self] in
            self?.state.withLock { $0.requestHandlers.removeAll { $0.id == id } }
        }
    }

    /// Deliver a server request to the handlers. Live frames arrive through `handleFrame`; owners
    /// call this directly for `open_requests` returned by a reconnect replay (`replayed: true`) so
    /// an unanswered question survives a dropped socket.
    @discardableResult
    public func deliverRequest(id: String, method: String, params: JSONValue, replayed: Bool = false) -> Bool {
        let settled = Locked(false)
        let request = ServerRequest(id: id, method: method, params: params, replayed: replayed) { [weak self] reply in
            let first = settled.withLock { done -> Bool in
                defer { done = true }
                return !done
            }
            guard first, let self, let transport = self.state.withLock({ $0.transport }) else { return }
            let frame: String
            switch reply {
            case .result(let result):
                frame = .jsonRpcFrame(["id": .string(id), "result": result])
            case .error(let code, let message):
                frame = .jsonRpcFrame(["id": .string(id), "error": .object(["code": .number(Double(code)), "message": .string(message)])])
            }
            // A throw means the generation is gone; the backend withdraws the request itself
            // (timeout / reconnect replay).
            try? transport.send(frame)
        }

        let handlers = state.withLock { $0.requestHandlers.map(\.handler) }
        for handler in handlers where handler(request) {
            return true
        }
        request.fail(code: jsonRpcMethodNotFound, message: "no handler for server request: \(method)")
        options.onUnhandledRequest?(UnhandledServerRequest(id: id, method: method, params: params))
        return false
    }

    /// Route one inbound frame: a response settles its pending call, an `event` notification
    /// reaches `onEvent`, a server→client request reaches the `onRequest` handlers. Returns the
    /// decoded frame so the owner can act on it too, or `nil` when the text was not a JSON object.
    @discardableResult
    public func handleFrame(_ text: String) -> JSONValue? {
        guard let value = JSONValue(data: Data(text.utf8)), let frame = value.objectValue else {
            return nil
        }

        if options.heartbeatLiveness == .anyInbound {
            state.withLock { $0.lastLivenessAt = scheduler.now }
        }

        let method = frame["method"]?.stringValue
        if let id = frame["id"]?.stringValue, let method, method != "event" {
            let params = frame["params"]?.objectValue.map { JSONValue.object($0) } ?? .object([:])
            deliverRequest(id: id, method: method, params: params)
            return value
        }

        if let rawId = frame["id"], !rawId.isNull {
            guard let id = GatewayRequestId(json: rawId) else { return value }
            let pong = state.withLock { state -> Bool in
                if case .string(let text) = id, let index = state.outstandingPings.firstIndex(of: text) {
                    state.outstandingPings.remove(at: index)
                    state.lastLivenessAt = scheduler.now
                    return true
                }
                return false
            }
            if pong {
                return value
            }
            guard let call = clearPending(id, markLiveness: true) else { return value }
            if let error = frame["error"], !error.isNull {
                call.continuation.resume(throwing: JsonRpcGatewayError(frame: error))
            } else {
                let result = frame["result"] ?? .null
                // Reconnect contract: `session.resume` / `session.activate` / `session.events.since`
                // answer with `open_requests` — the server→client requests still waiting on this
                // session. They cannot ride the event replay ring (they are not events), so they
                // are re-delivered here, before the caller sees the result, over the very socket
                // that owns them.
                deliverOpenRequests(result)
                call.continuation.resume(returning: result)
            }
            return value
        }

        if method == "event", let params = frame["params"], let event = GatewayEvent(json: params) {
            options.onEvent?(event)
        }
        return value
    }

    /// Begin the `gateway.ping` keepalive on the bound transport. Only call when
    /// `gateway.ready.heartbeat` advertised support — an older backend would answer `-32601` and
    /// never count as alive. A full deadline without liveness drops the transport.
    public func startHeartbeat() {
        stopHeartbeat()
        let transport = state.withLock { state -> (any JsonRpcTransport)? in
            state.lastLivenessAt = scheduler.now
            return state.transport
        }
        guard let transport, options.heartbeatInterval > .zero, options.heartbeatDeadline > .zero else {
            return
        }
        scheduleHeartbeatTick(for: transport)
    }

    public func stopHeartbeat() {
        let timer = state.withLock { state -> (any GatewayCancellable)? in
            state.outstandingPings.removeAll()
            defer { state.heartbeatTimer = nil }
            return state.heartbeatTimer
        }
        timer?.cancel()
    }

    // MARK: - Private

    private func makeRequestId(_ next: Int) -> GatewayRequestId {
        options.createRequestId?(next) ?? .string("\(options.requestIdPrefix)\(next)")
    }

    private func scheduleHeartbeatTick(for transport: any JsonRpcTransport) {
        let timer = scheduler.schedule(after: options.heartbeatInterval) { [weak self] in
            self?.heartbeatTick(for: transport)
        }
        state.withLock { $0.heartbeatTimer = timer }
    }

    private func heartbeatTick(for transport: any JsonRpcTransport) {
        enum Verdict {
            case stale
            case deadlinePassed
            case ping(String)
        }
        let verdict = state.withLock { state -> Verdict in
            guard state.transport === transport else { return .stale }
            if scheduler.now - state.lastLivenessAt >= options.heartbeatDeadline {
                return .deadlinePassed
            }
            state.heartbeatSequence += 1
            let id = "heartbeat-\(state.heartbeatSequence)"
            state.outstandingPings.append(id)
            // In `.anyInbound` mode a backend that streams but never pongs keeps the transport alive
            // indefinitely; forget stale ping ids so the list cannot grow with it.
            if state.outstandingPings.count > Self.maxOutstandingPings {
                state.outstandingPings.removeFirst()
            }
            return .ping(id)
        }
        switch verdict {
        case .stale:
            return
        case .deadlinePassed:
            failHeartbeat(.heartbeatTimedOut)
        case .ping(let id):
            do {
                try transport.send(.jsonRpcFrame(["id": .string(id), "method": .string("gateway.ping"), "params": .object([:])]))
                scheduleHeartbeatTick(for: transport)
            } catch {
                failHeartbeat(.transport(String(describing: error)))
            }
        }
    }

    private func failHeartbeat(_ error: GatewayError) {
        stopHeartbeat()
        options.onHeartbeatFailure?(error)
    }

    private func timeOut(id: GatewayRequestId, method: String, timeout: Duration) {
        guard let call = clearPending(id) else { return }
        // Include the configured timeout so a caller (or a user reading an error toast) can tell
        // whether the default window fired or a per-call override.
        call.continuation.resume(throwing: GatewayError.requestTimedOut(method: method, timeout: timeout))
    }

    private func clearPending(_ id: GatewayRequestId, markLiveness: Bool = false) -> PendingCall? {
        let call = state.withLock { state -> PendingCall? in
            guard let call = state.pending.removeValue(forKey: id) else { return nil }
            if markLiveness {
                state.lastLivenessAt = scheduler.now
            }
            return call
        }
        call?.timer?.cancel()
        return call
    }

    private func deliverOpenRequests(_ result: JSONValue) {
        guard let open = result["open_requests"]?.arrayValue else { return }
        for entry in open {
            guard let id = entry["id"]?.stringValue, let method = entry["method"]?.stringValue else { continue }
            let params = entry["params"]?.objectValue.map { JSONValue.object($0) } ?? .object([:])
            deliverRequest(id: id, method: method, params: params, replayed: true)
        }
    }
}
