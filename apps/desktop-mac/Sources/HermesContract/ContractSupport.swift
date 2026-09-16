import Foundation

/// A client→server JSON-RPC method: `RPC.<Name>` in the generated file conforms.
public protocol GatewayMethod {
    associatedtype Params: Encodable & Sendable
    associatedtype Result: Decodable & Sendable
    static var name: String { get }
}

/// A server→client blocking request (`tui_gateway/server_requests.py`): `ServerRequest.<Name>`.
/// `Params` is what the backend sends; `Result` is what the client must answer with.
public protocol GatewayServerRequest {
    associatedtype Params: Decodable & Sendable
    associatedtype Result: Encodable & Sendable
    static var name: String { get }
}

/// A model with no declared fields and `extra="forbid"` (e.g. `PingParams`). Encodes as `{}`.
public struct EmptyObject: Codable, Hashable, Sendable {
    public init() {}

    public init(from decoder: any Decoder) throws {
        _ = try decoder.container(keyedBy: AnyCodingKey.self)
    }

    public func encode(to encoder: any Encoder) throws {
        _ = encoder.container(keyedBy: AnyCodingKey.self)
    }
}

/// Dynamic key for discriminator peeks and `extra="allow"` passthrough.
public struct AnyCodingKey: CodingKey, Hashable, Sendable {
    public let stringValue: String
    public let intValue: Int?

    public init(_ string: String) {
        stringValue = string
        intValue = nil
    }

    public init?(stringValue: String) {
        self.init(stringValue)
    }

    public init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}
