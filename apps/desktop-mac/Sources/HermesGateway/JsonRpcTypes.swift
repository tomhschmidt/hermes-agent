import Foundation
import HermesContract

/// A JSON-RPC request id. Ours are strings (`r1`, `heartbeat-3`); the backend echoes whatever it
/// was sent, and a server→client request always carries a string id.
public enum GatewayRequestId: Hashable, Sendable, CustomStringConvertible {
    case string(String)
    case int(Int)

    init?(json: JSONValue?) {
        switch json {
        case .string(let value):
            self = .string(value)
        case .number:
            guard let value = json?.intValue else { return nil }
            self = .int(value)
        default:
            return nil
        }
    }

    var json: JSONValue {
        switch self {
        case .string(let value): return .string(value)
        case .int(let value): return .number(Double(value))
        }
    }

    public var description: String {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        }
    }
}

/// JSON-RPC "method not found" (`tui_gateway/server.py::dispatch` `_err(rid, -32601, …)`).
public let jsonRpcMethodNotFound = -32601

/// A JSON-RPC `error` member, with the gateway's optional structured `data`.
public struct JsonRpcGatewayError: Error, Hashable, Sendable, LocalizedError {
    public var message: String
    public var code: Int?
    public var data: JSONValue?

    public init(message: String, code: Int? = nil, data: JSONValue? = nil) {
        self.message = message
        self.code = code
        self.data = data
    }

    /// Map a raw `error` member to the typed error every surface inspects.
    public init(frame raw: JSONValue?, fallbackMessage: String = "Hermes RPC failed") {
        let object = raw?.objectValue ?? [:]
        let message = object["message"]?.stringValue
        self.init(
            message: (message?.isEmpty == false) ? message! : fallbackMessage,
            code: object["code"]?.intValue,
            data: object["data"]
        )
    }

    public var errorDescription: String? {
        message
    }
}

/// Client-side transport failures (as opposed to a backend `error` frame). `message` carries the
/// same copy the TypeScript client surfaces so shared UI strings keep matching.
public enum GatewayError: Error, Hashable, Sendable, LocalizedError {
    case notConnected(String)
    case requestTimedOut(method: String, timeout: Duration)
    case detached(String)
    case invalidURL(String)
    case connectFailed(String)
    case heartbeatTimedOut
    case transport(String)

    public var message: String {
        switch self {
        case .notConnected(let message), .detached(let message), .connectFailed(let message),
             .transport(let message), .invalidURL(let message):
            return message
        case .requestTimedOut(let method, let timeout):
            let seconds = Int((timeout.doubleMilliseconds / 1000).rounded())
            return "request timed out after \(seconds)s: \(method)"
        case .heartbeatTimedOut:
            return "WebSocket heartbeat acknowledgement timed out"
        }
    }

    public var errorDescription: String? {
        message
    }
}

/// The wire envelope of an `event` notification (`apps/shared/src/gateway-events.ts::GatewayEvent`).
/// `payload` stays raw so an event this build does not know still routes; `decodedPayload()` gives
/// the generated type.
public struct GatewayEvent: Hashable, Sendable {
    public var type: String
    public var sessionId: String?
    public var seq: Int?
    public var profile: String?
    public var connectionId: String?
    public var payload: JSONValue?

    public init(
        type: String,
        sessionId: String? = nil,
        seq: Int? = nil,
        profile: String? = nil,
        connectionId: String? = nil,
        payload: JSONValue? = nil
    ) {
        self.type = type
        self.sessionId = sessionId
        self.seq = seq
        self.profile = profile
        self.connectionId = connectionId
        self.payload = payload
    }

    /// `nil` unless `json` is an object with a string `type` — the only shape that is an event.
    public init?(json: JSONValue) {
        guard let object = json.objectValue, let type = object["type"]?.stringValue else { return nil }
        self.init(
            type: type,
            sessionId: object["session_id"]?.stringValue,
            seq: object["seq"]?.intValue,
            profile: object["profile"]?.stringValue,
            connectionId: object["connectionId"]?.stringValue,
            payload: object["payload"]
        )
    }

    public var eventType: GatewayEventType? {
        GatewayEventType(rawValue: type)
    }

    /// The typed payload; `nil` for an event type this contract build does not know.
    public func decodedPayload() throws -> GatewayEventPayload? {
        try GatewayEventPayload.decode(type: type, payload: payload)
    }

    /// Decode `payload` as a specific contract type (when the caller already knows the event).
    public func payload<T: Decodable>(as type: T.Type) throws -> T {
        try (payload ?? .object([:])).decode(T.self)
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["type": .string(type)]
        if let sessionId { object["session_id"] = .string(sessionId) }
        if let seq { object["seq"] = .number(Double(seq)) }
        if let profile { object["profile"] = .string(profile) }
        if let connectionId { object["connectionId"] = .string(connectionId) }
        if let payload { object["payload"] = payload }
        return .object(object)
    }
}

/// One inbound server→client request (`tui_gateway/server_requests.py`): the backend asking the
/// client a question and blocking the session on the answer.
public struct ServerRequest: Sendable {
    public let id: String
    public let method: String
    /// Method-specific params; `sessionId` is the session blocked on the answer.
    public let params: JSONValue
    /// Set when the request arrived through a reconnect replay (`open_requests`) rather than live;
    /// a handler that already shows the card can skip re-notifying.
    public let replayed: Bool

    let reply: @Sendable (Reply) -> Void

    enum Reply {
        case result(JSONValue)
        case error(code: Int, message: String)
    }

    public var sessionId: String? {
        params["session_id"]?.stringValue
    }

    public var name: ServerRequestName? {
        ServerRequestName(rawValue: method)
    }

    /// Typed params for a known request (`request.params(as: ServerRequest.Approval.self)`).
    public func params<R: GatewayServerRequest>(as request: R.Type) throws -> R.Params {
        try params.decode(R.Params.self)
    }

    /// Route the answer back to the backend that asked. Idempotent: the first `respond` (or `fail`)
    /// wins — a request re-delivered after a reconnect reuses the id, so a stale card answering
    /// twice is a no-op on the wire.
    public func respond(_ result: JSONValue) {
        reply(.result(result))
    }

    public func respond<R: GatewayServerRequest>(_ request: R.Type, _ result: R.Result) throws {
        respond(try JSONValue(encoding: result))
    }

    /// Answer with a JSON-RPC error (the backend treats it as unanswered).
    public func fail(code: Int, message: String) {
        reply(.error(code: code, message: message))
    }
}

/// Handles one server→client request. Return `false` to decline; the next handler is tried.
public typealias ServerRequestHandler = @Sendable (ServerRequest) -> Bool

/// A server request no handler accepted (already answered `-32601` by the channel).
public struct UnhandledServerRequest: Sendable {
    public let id: String
    public let method: String
    public let params: JSONValue
}

/// Handle returned by every `on*` registration; `cancel()` removes the handler.
public struct GatewaySubscription: Sendable {
    private let onCancel: @Sendable () -> Void

    init(_ onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        onCancel()
    }
}

extension String {
    /// A serialised JSON-RPC frame (`JSONEncoder.contract`: sorted keys, no escaped slashes).
    static func jsonRpcFrame(_ object: [String: JSONValue]) -> String {
        var frame = object
        frame["jsonrpc"] = .string("2.0")
        // Encoding a JSONValue tree cannot fail; a thrown error here would be a Foundation bug.
        let data = (try? JSONEncoder.contract.encode(JSONValue.object(frame))) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
