import Foundation

/// `oauth` gateways use single-use WebSocket tickets; `token` (and local) gateways use a long-lived
/// token. Anything else is treated like `token`.
public enum GatewayAuthMode: RawRepresentable, Hashable, Sendable {
    case oauth
    case token
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "oauth": self = .oauth
        case "token": self = .token
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .oauth: return "oauth"
        case .token: return "token"
        case .other(let value): return value
        }
    }
}

public struct GatewayWsConnection: Hashable, Sendable {
    public var authMode: GatewayAuthMode?
    public var profile: String?
    /// The cached URL. Only a long-lived-auth connection may fall back to it.
    public var wsUrl: String

    public init(wsUrl: String, authMode: GatewayAuthMode? = nil, profile: String? = nil) {
        self.wsUrl = wsUrl
        self.authMode = authMode
        self.profile = profile
    }
}

/// What a WebSocket-URL minter answers (the shape the Electron main process returned over IPC).
public enum GatewayWsUrlResult: Hashable, Sendable {
    case url(String)
    case failure(error: String, needsOauthLogin: Bool = false)
}

/// Mint a fresh WebSocket URL for the selected backend/profile. OAuth-gated gateways use single-use
/// tickets, so callers mint immediately before opening the socket.
public typealias GatewayWsUrlMinter = @Sendable (_ profile: String?) async throws -> GatewayWsUrlResult

/// The remote gateway's OAuth session is gone; the user must sign in again. Distinct from a
/// connectivity failure, which stays retryable.
public struct GatewayReauthRequiredError: Error, LocalizedError, Sendable {
    public let message: String
    public let cause: (any Error)?
    public let needsOauthLogin = true

    public init(_ message: String, cause: (any Error)? = nil) {
        self.message = message
        self.cause = cause
    }

    public var errorDescription: String? {
        message
    }
}

public struct GatewayWsUrlError: Error, LocalizedError, Hashable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public func isGatewayReauthRequired(_ error: any Error) -> Bool {
    error is GatewayReauthRequiredError
}

private let reauthCopy = "Your remote gateway session has expired. Open Settings -> Gateway and click \"Sign in\" again."

/// Resolve the URL to dial for `connection`. OAuth: a fresh ticket is mandatory — a failed mint
/// throws (`GatewayReauthRequiredError` only for a confirmed auth rejection) and the cached URL is
/// never reused. Token/local: prefer a fresh URL, fall back to the cached one.
public func resolveGatewayWsURL(_ connection: GatewayWsConnection, mint: GatewayWsUrlMinter?) async throws -> String {
    let profile = connection.profile

    if connection.authMode == .oauth {
        guard let mint else {
            throw GatewayWsUrlError("This Desktop build cannot refresh OAuth WebSocket tickets. Update Hermes Desktop and try again.")
        }
        switch try await mint(profile) {
        case .url(let url):
            return url
        case .failure(let error, let needsOauthLogin):
            if needsOauthLogin {
                throw GatewayReauthRequiredError(reauthCopy, cause: GatewayWsUrlError(error))
            }
            throw GatewayWsUrlError(error.isEmpty ? "Could not refresh the remote gateway WebSocket ticket." : error)
        }
    }

    if let mint, case .url(let fresh)? = try? await mint(profile) {
        return fresh
    }
    return connection.wsUrl
}

public struct HermesWebSocketURLOptions: Sendable {
    /// Backend-relative endpoint path, e.g. `/api/ws`.
    public var path: String
    /// URL prefix when the backend is reverse-proxied below a subpath.
    public var basePath: String?
    /// Query auth pair, usually `("token", value)` or `("ticket", value)`; appended after `params`.
    public var authParam: (name: String, value: String)?
    /// Extra query params (emitted in key order so the URL is stable).
    public var params: [String: String] = [:]
    /// `https`/`wss` (or `https:`/`wss:`) select `wss://`; anything else `ws://`.
    public var scheme: String
    /// Host with optional port.
    public var host: String

    public init(
        scheme: String,
        host: String,
        path: String,
        basePath: String? = nil,
        params: [String: String] = [:],
        authParam: (name: String, value: String)? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.path = path
        self.basePath = basePath
        self.params = params
        self.authParam = authParam
    }
}

/// `ws(s)://host[/basePath]/path[?params&auth]` — the URL every Hermes surface dials.
public func buildHermesWebSocketURL(_ options: HermesWebSocketURLOptions) -> String {
    let scheme = options.scheme.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    let wsScheme = (scheme == "https" || scheme == "wss") ? "wss" : "ws"
    var pairs = options.params.sorted { $0.key < $1.key }.filter { $0.key != options.authParam?.name }
    if let auth = options.authParam {
        pairs.append((key: auth.name, value: auth.value))
    }
    let query = pairs.map { "\(formURLEncode($0.key))=\(formURLEncode($0.value))" }.joined(separator: "&")
    let suffix = query.isEmpty ? "" : "?\(query)"
    return "\(wsScheme)://\(options.host)\(normalizeBasePath(options.basePath))\(normalizeEndpointPath(options.path))\(suffix)"
}

private func normalizeBasePath(_ basePath: String?) -> String {
    guard let basePath, !basePath.isEmpty else { return "" }
    let withLead = basePath.hasPrefix("/") ? basePath : "/" + basePath
    var trimmed = Substring(withLead)
    while trimmed.hasSuffix("/") {
        trimmed = trimmed.dropLast()
    }
    return String(trimmed)
}

private func normalizeEndpointPath(_ path: String) -> String {
    path.hasPrefix("/") ? path : "/" + path
}

/// `application/x-www-form-urlencoded` as `URLSearchParams` produces it: `*-._` and alphanumerics
/// bare, space as `+`, everything else percent-encoded UTF-8.
func formURLEncode(_ value: String) -> String {
    var out = ""
    for byte in value.utf8 {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "*"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"):
            out.unicodeScalars.append(Unicode.Scalar(byte))
        case UInt8(ascii: " "):
            out.append("+")
        default:
            out.append(String(format: "%%%02X", byte))
        }
    }
    return out
}
