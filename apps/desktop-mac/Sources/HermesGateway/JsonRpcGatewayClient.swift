import Foundation
import HermesContract

public enum ConnectionState: String, Sendable {
    case idle, connecting, open, closed, error
}

public typealias GatewayEventHandler = @Sendable (GatewayEvent) -> Void

/// True for a `ws://` / `wss://` URL string — the only thing `JsonRpcGatewayClient.connect()` dials.
public func isGatewayWebSocketURL(_ value: String) -> Bool {
    guard let components = URLComponents(string: value), let scheme = components.scheme?.lowercased() else {
        return false
    }
    return (scheme == "ws" || scheme == "wss") && components.host?.isEmpty == false
}

/// Typed fan-out of gateway `event` notifications: per-type handlers plus a wildcard.
public final class GatewayEventHub: @unchecked Sendable {
    static let any = "*"

    private let handlers = Locked<[String: [(id: UUID, handler: GatewayEventHandler)]]>([:])

    public init() {}

    public func on(_ type: String, _ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        let id = UUID()
        handlers.withLock { $0[type, default: []].append((id: id, handler: handler)) }
        return GatewaySubscription { [weak self] in
            self?.handlers.withLock { $0[type]?.removeAll { $0.id == id } }
        }
    }

    public func on(_ type: GatewayEventType, _ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        on(type.rawValue, handler)
    }

    public func onAny(_ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        // `*` is a client-side wildcard, not a wire name; it never reaches the typed map.
        on(Self.any, handler)
    }

    public func dispatch(_ event: GatewayEvent) {
        let targets = handlers.withLock { ($0[event.type] ?? []) + ($0[Self.any] ?? []) }
        for target in targets {
            target.handler(event)
        }
    }
}

public struct GatewayClientOptions: Sendable {
    public var closedErrorMessage = "WebSocket closed"
    public var connectErrorMessage = "WebSocket connection failed"
    public var notConnectedErrorMessage = "gateway not connected"
    /// A reconnect after sleep/wake must not hang forever in `.connecting`; past this the dial
    /// fails to `.error` so the owner can retry.
    public var connectTimeout: Duration = .seconds(15)
    public var createRequestId: (@Sendable (Int) -> GatewayRequestId)?
    public var requestIdPrefix = "r"
    public var requestTimeout: Duration = .seconds(120)
    public var heartbeatInterval: Duration = JsonRpcRequestChannel.defaultHeartbeatInterval
    public var heartbeatDeadline: Duration = JsonRpcRequestChannel.defaultHeartbeatDeadline
    /// Return `true` to intercept the default closed-state transition.
    public var onSocketClose: (@Sendable (_ code: Int?) -> Bool)?
    /// Fetch `session.events.since` after a reconnect (default). Off for notification-only feeds.
    public var replay = true
    public var socketFactory: GatewaySocketFactory = URLSessionGatewaySocket.factory
    public var scheduler: any GatewayScheduler = SystemGatewayScheduler()

    public init() {}
}

/// JSON-RPC 2.0 over one WebSocket generation at a time (`apps/shared/src/json-rpc-gateway.ts`).
/// Owns connect/close, the event hub, per-session seq watermarks and the lossless reconnect
/// replay; the outer connection owner decides when to redial (`reconnectBackoffDelay`).
public final class JsonRpcGatewayClient: @unchecked Sendable {
    // Replay fetch after reconnect: bounded so a wedged backend can't hold the guard open; generous
    // enough for a 512-frame ring to drain.
    static let replayRequestTimeout: Duration = .seconds(10)

    private struct State {
        var socket: (any GatewaySocket)?
        var connection: ConnectionState = .idle
        /// Last observed event seq per session_id — drives lossless reconnect replay.
        var lastSeenSeq: [String: Int] = [:]
        var replayInFlight = false
        /// While a replay fetch is in flight, live seq'd frames for the sessions being replayed are
        /// parked here instead of dispatching immediately. Without the hold a live frame racing the
        /// replay response is dispatched twice or advances the watermark so the gap gets skipped.
        var replayHold: [String: [GatewayEvent]]?
        /// Server process identity for the replay contract (`gateway.ready` / `session.events.since`).
        /// Seq counters are in-process on the backend, so a restart resets them while we still hold
        /// high watermarks — without this check the replay returns `[]` forever and we silently
        /// believe nothing was missed.
        var replayEpoch: String?
        var stateHandlers: [(id: UUID, handler: @Sendable (ConnectionState) -> Void)] = []
    }

    private let state = Locked(State())
    private let options: GatewayClientOptions
    private let channel: JsonRpcRequestChannel
    private let events = GatewayEventHub()

    public init(options: GatewayClientOptions = .init()) {
        self.options = options
        var channelOptions = JsonRpcRequestChannelOptions()
        channelOptions.createRequestId = options.createRequestId
        channelOptions.requestIdPrefix = options.requestIdPrefix
        channelOptions.requestTimeout = options.requestTimeout
        channelOptions.heartbeatInterval = options.heartbeatInterval
        channelOptions.heartbeatDeadline = options.heartbeatDeadline
        // Desktop has always counted any inbound frame as liveness.
        channelOptions.heartbeatLiveness = .anyInbound
        channelOptions.scheduler = options.scheduler
        // The channel is created before `self` is usable; route its callbacks through a weak box.
        let owner = Locked(WeakOwner())
        channelOptions.onEvent = { event in owner.withLock { $0.client }?.handleEvent(event) }
        channelOptions.onHeartbeatFailure = { error in owner.withLock { $0.client }?.invalidate(error.message) }
        self.channel = JsonRpcRequestChannel(options: channelOptions)
        owner.withLock { $0.client = self }
    }

    private struct WeakOwner {
        weak var client: JsonRpcGatewayClient?
    }

    public var connectionState: ConnectionState {
        state.withLock { $0.connection }
    }

    /// Dial `wsUrl`. Resolves once the handshake completes; throws `GatewayError.invalidURL` for
    /// anything but a `ws://`/`wss://` URL and `GatewayError.connectFailed` when the handshake
    /// fails, is closed by the server, or outlives `connectTimeout`. A no-op while already open or
    /// connecting.
    public func connect(_ wsUrl: String) async throws {
        // Refuse garbage; a coerced URL used to boot-loop the desktop against `ws://host/[object Object]`.
        guard isGatewayWebSocketURL(wsUrl), let url = URL(string: wsUrl) else {
            throw GatewayError.invalidURL("gateway connect() requires a ws:// or wss:// URL string, got \"\(wsUrl)\"")
        }
        let shortCircuit = state.withLock { state -> Bool in
            if let socket = state.socket, socket.isOpen { return true }
            if state.connection == .connecting { return true }
            return false
        }
        if shortCircuit {
            return
        }

        setState(.connecting)
        channel.stopHeartbeat()

        let handshake = Locked<(settled: Bool, continuation: CheckedContinuation<Void, any Error>?, timer: (any GatewayCancellable)?)>(
            (settled: false, continuation: nil, timer: nil)
        )
        let settle: @Sendable (Result<Void, any Error>) -> Void = { result in
            let continuation = handshake.withLock { handshake -> CheckedContinuation<Void, any Error>? in
                guard !handshake.settled else { return nil }
                handshake.settled = true
                handshake.timer?.cancel()
                handshake.timer = nil
                defer { handshake.continuation = nil }
                return handshake.continuation
            }
            continuation?.resume(with: result)
        }
        let socketBox = Locked<(any GatewaySocket)?>(nil)
        let isCurrent: @Sendable (any GatewaySocket) -> Bool = { [weak self] socket in
            self?.state.withLock { $0.socket === socket } ?? false
        }

        let callbacks = GatewaySocketCallbacks(
            onOpen: { [weak self] in
                guard let self, let socket = socketBox.withLock({ $0 }), isCurrent(socket) else { return }
                guard handshake.withLock({ !$0.settled }) else { return }
                self.channel.attach(SocketTransport(socket))
                self.setState(.open)
                settle(.success(()))
                // Lossless resume: drain events emitted while we were disconnected. Fire-and-forget
                // so connect() latency is unaffected; only runs when we observed seq'd events.
                Task { await self.fetchReplay() }
            },
            onMessage: { [weak self] text in
                guard let self, let socket = socketBox.withLock({ $0 }), isCurrent(socket) else { return }
                self.channel.handleFrame(text)
            },
            onError: { [weak self] _ in
                guard let self, let socket = socketBox.withLock({ $0 }), isCurrent(socket) else { return }
                guard handshake.withLock({ !$0.settled }) else { return }
                self.setState(.error)
                settle(.failure(GatewayError.connectFailed(self.options.connectErrorMessage)))
            },
            onClose: { [weak self] code in
                guard let self, let socket = socketBox.withLock({ $0 }) else { return }
                if isCurrent(socket), !(self.options.onSocketClose?(code) ?? false) {
                    self.dropSocket(GatewayError.detached(self.options.closedErrorMessage))
                }
                // A server that closes during the handshake (auth gate, 4401/4403) may never fire
                // `error`; without this the caller waits out the connect timeout for a verdict the
                // socket already delivered.
                guard handshake.withLock({ !$0.settled }) else { return }
                if isCurrent(socket) {
                    self.state.withLock { $0.socket = nil }
                    self.setState(.error)
                }
                settle(.failure(GatewayError.connectFailed(self.options.connectErrorMessage)))
            }
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            handshake.withLock { $0.continuation = continuation }
            if options.connectTimeout > .zero {
                let timer = options.scheduler.schedule(after: options.connectTimeout) { [weak self] in
                    guard let self, let socket = socketBox.withLock({ $0 }) else { return }
                    guard handshake.withLock({ !$0.settled }) else { return }
                    // Drop the half-open socket so the next connect() starts clean instead of
                    // short-circuiting on a zombie `.connecting` state.
                    if isCurrent(socket) {
                        socket.close()
                        self.state.withLock { $0.socket = nil }
                        self.setState(.error)
                    }
                    settle(.failure(GatewayError.connectFailed(self.options.connectErrorMessage)))
                }
                handshake.withLock { $0.timer = timer }
            }
            // Bind the generation before dialling so a synchronous open/close lands on it.
            let socket = options.socketFactory(url, callbacks)
            socketBox.withLock { $0 = socket }
            state.withLock { $0.socket = socket }
        }
    }

    public func close() {
        invalidate(nil)
    }

    /// Invalidate the current socket generation after an ambiguous transport outcome. The outer
    /// connection owner decides whether/when to reconnect.
    public func invalidate(_ message: String? = nil) {
        guard let socket = state.withLock({ $0.socket }) else { return }
        // Drop the generation BEFORE closing: a synchronous close callback must hit the identity
        // guard and not run the default closed path a second time on top of a redial.
        dropSocket(GatewayError.detached(message ?? options.closedErrorMessage))
        socket.close()
    }

    public func on(_ type: String, _ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        events.on(type, handler)
    }

    public func on(_ type: GatewayEventType, _ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        events.on(type, handler)
    }

    public func onAny(_ handler: @escaping GatewayEventHandler) -> GatewaySubscription {
        events.onAny(handler)
    }

    /// Server→client requests (clarify, approval, sudo, …). Live frames and `open_requests`
    /// re-delivered after a reconnect both arrive here; the latter carry `replayed == true`.
    public func onRequest(_ handler: @escaping ServerRequestHandler) -> GatewaySubscription {
        channel.onRequest(handler)
    }

    /// Observe connection state; the handler is called immediately with the current state.
    public func onState(_ handler: @escaping @Sendable (ConnectionState) -> Void) -> GatewaySubscription {
        let id = UUID()
        let current = state.withLock { state -> ConnectionState in
            state.stateHandlers.append((id: id, handler: handler))
            return state.connection
        }
        handler(current)
        return GatewaySubscription { [weak self] in
            self?.state.withLock { $0.stateHandlers.removeAll { $0.id == id } }
        }
    }

    /// Untyped call; `params` must be a JSON object.
    public func request(_ method: String, params: JSONValue = .object([:]), timeout: Duration? = nil) async throws -> JSONValue {
        guard state.withLock({ $0.socket?.isOpen ?? false }) else {
            throw GatewayError.notConnected(options.notConnectedErrorMessage)
        }
        let message = options.notConnectedErrorMessage
        return try await channel.request(method, params: params, timeout: timeout) {
            GatewayError.notConnected(message)
        }
    }

    /// Typed call through the generated contract: `try await client.call(RPC.SessionList.self, .init())`.
    public func call<M: GatewayMethod>(_ method: M.Type, _ params: M.Params, timeout: Duration? = nil) async throws -> M.Result {
        let raw = try await request(M.name, params: try JSONValue(encoding: params), timeout: timeout)
        return try raw.decode(M.Result.self)
    }

    /// Test/telemetry hook: current last-seen seq map snapshot.
    public func seqWatermarks() -> [String: Int] {
        state.withLock { $0.lastSeenSeq }
    }

    // MARK: - Private

    private final class SocketTransport: JsonRpcTransport {
        let socket: any GatewaySocket

        init(_ socket: any GatewaySocket) {
            self.socket = socket
        }

        func send(_ text: String) throws {
            try socket.send(text)
        }
    }

    private func handleEvent(_ event: GatewayEvent) {
        if event.type == GatewayEventType.gatewayReady.rawValue {
            if event.payload?["heartbeat"]?.boolValue == true {
                channel.startHeartbeat()
            }
            if let epoch = event.payload?["replay_epoch"]?.stringValue, !epoch.isEmpty {
                adoptReplayEpoch(epoch)
            }
        }

        let parked = state.withLock { state -> Bool in
            guard let sid = event.sessionId, event.seq != nil, state.replayHold?[sid] != nil else { return false }
            // Replay in flight for this session: park the frame; `flushReplayHold` dispatches it
            // after the replayed gap, gated on seq.
            state.replayHold?[sid]?.append(event)
            return true
        }
        if parked {
            return
        }
        recordSeq(event)
        events.dispatch(event)
    }

    /// Track each session's last observed event seq. Events without a seq (legacy backend,
    /// session-less globals) leave the map untouched.
    private func recordSeq(_ event: GatewayEvent) {
        guard let sid = event.sessionId, let seq = event.seq else { return }
        state.withLock { state in
            if seq > state.lastSeenSeq[sid] ?? 0 {
                state.lastSeenSeq[sid] = seq
            }
        }
    }

    /// After a reconnect, ask the gateway to replay every event newer than our per-session
    /// watermarks. Replayed frames go through the same dispatch path as live frames. Best-effort:
    /// failures are swallowed (the next reconnect retries).
    private func fetchReplay() async {
        let watermarks = state.withLock { state -> [String: Int]? in
            guard options.replay, !state.replayInFlight, !state.lastSeenSeq.isEmpty else { return nil }
            state.replayInFlight = true
            // Park live frames for the sessions we're about to replay so a frame racing the replay
            // response can't dispatch ahead of (or duplicate) the gap events.
            state.replayHold = state.lastSeenSeq.mapValues { _ in [] }
            return state.lastSeenSeq
        }
        guard let watermarks else { return }
        defer {
            flushReplayHold()
            state.withLock { $0.replayInFlight = false }
        }

        // One RPC per known session keeps params flat; sessions are few (<20).
        // `open_requests` on the answer are re-delivered by the channel itself.
        let results = await withTaskGroup(of: JSONValue?.self, returning: [JSONValue].self) { group in
            for (sid, lastSeen) in watermarks.sorted(by: { $0.key < $1.key }) {
                group.addTask { [self] in
                    try? await self.request(
                        RPC.SessionEventsSince.name,
                        params: .object(["session_id": .string(sid), "last_seen": .number(Double(lastSeen))]),
                        timeout: Self.replayRequestTimeout
                    )
                }
            }
            var collected: [JSONValue] = []
            for await result in group {
                if let result { collected.append(result) }
            }
            return collected
        }

        for result in results {
            guard let replayed = result["events"]?.arrayValue else { continue }
            let epoch = result["epoch"]?.stringValue
            let stale = state.withLock { state -> Bool in
                guard let epoch, !epoch.isEmpty else { return false }
                if let current = state.replayEpoch {
                    return epoch != current
                }
                state.replayEpoch = epoch
                return false
            }
            if stale, let epoch {
                // Backend restarted: its seq numbering reset, so our watermarks — and this replay
                // window — are meaningless. Drop them and start fresh under the new epoch.
                adoptReplayEpoch(epoch)
                continue
            }
            for entry in replayed {
                // Pre-fix servers returned full JSON-RPC envelopes; only bare event objects dispatch.
                guard let event = GatewayEvent(json: entry) else { continue }
                dispatchIfNewer(event)
            }
        }
    }

    /// Dispatch an event only when its seq advances the session watermark. Seq-less events always
    /// dispatch (no ordering contract to violate).
    private func dispatchIfNewer(_ event: GatewayEvent) {
        if let sid = event.sessionId, let seq = event.seq {
            let newer = state.withLock { state -> Bool in
                guard seq > state.lastSeenSeq[sid] ?? 0 else { return false }
                state.lastSeenSeq[sid] = seq
                return true
            }
            guard newer else { return }
        }
        events.dispatch(event)
    }

    /// Record the server's replay epoch; on change (backend restart) the old seq watermarks describe
    /// a numbering that no longer exists — clear them so the next reconnect doesn't silently
    /// believe it missed nothing.
    private func adoptReplayEpoch(_ epoch: String) {
        state.withLock { state in
            guard state.replayEpoch != epoch else { return }
            if state.replayEpoch != nil {
                state.lastSeenSeq.removeAll()
            }
            state.replayEpoch = epoch
        }
    }

    /// Release frames parked during a replay fetch, seq-gated against dupes.
    private func flushReplayHold() {
        let hold = state.withLock { state -> [String: [GatewayEvent]]? in
            defer { state.replayHold = nil }
            return state.replayHold
        }
        guard let hold else { return }
        for sid in hold.keys.sorted() {
            for event in hold[sid] ?? [] {
                dispatchIfNewer(event)
            }
        }
    }

    /// Forget the current socket generation, fail its calls, and go `.closed`.
    private func dropSocket(_ error: any Error) {
        state.withLock { $0.socket = nil }
        channel.detach(error)
        setState(.closed)
    }

    private func setState(_ next: ConnectionState) {
        let handlers = state.withLock { state -> [@Sendable (ConnectionState) -> Void] in
            guard state.connection != next else { return [] }
            state.connection = next
            return state.stateHandlers.map(\.handler)
        }
        for handler in handlers {
            handler(next)
        }
    }
}
