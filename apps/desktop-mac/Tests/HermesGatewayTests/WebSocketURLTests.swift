import Foundation
import Testing
@testable import HermesGateway

// Mirrors apps/shared/src/websocket-url.ts behavior.
@Suite("WebSocket URL resolution")
struct WebSocketURLTests {
    @Test("OAuth always mints a fresh ticket and never reuses the cached URL")
    func oauthMintsFresh() async throws {
        let connection = GatewayWsConnection(wsUrl: "wss://cached/ws?ticket=old", authMode: .oauth, profile: "work")
        let profiles = Recorder<String?>()
        let url = try await resolveGatewayWsURL(connection) { profile in
            profiles.append(profile)
            return .url("wss://fresh/ws?ticket=new")
        }
        #expect(url == "wss://fresh/ws?ticket=new")
        #expect(profiles.values == ["work"])
    }

    @Test("OAuth without a minter is a hard error, not a cached-URL fallback")
    func oauthNeedsMinter() async {
        let connection = GatewayWsConnection(wsUrl: "wss://cached/ws", authMode: .oauth)
        await #expect(throws: GatewayWsUrlError.self) {
            try await resolveGatewayWsURL(connection, mint: nil)
        }
    }

    @Test("OAuth auth rejection surfaces as GatewayReauthRequiredError; other mint failures stay transport errors")
    func oauthFailures() async {
        let connection = GatewayWsConnection(wsUrl: "wss://cached/ws", authMode: .oauth)
        let reauth = await #expect(throws: GatewayReauthRequiredError.self) {
            try await resolveGatewayWsURL(connection) { _ in .failure(error: "401", needsOauthLogin: true) }
        }
        #expect(reauth.map(isGatewayReauthRequired) == true)

        let plain = await #expect(throws: GatewayWsUrlError.self) {
            try await resolveGatewayWsURL(connection) { _ in .failure(error: "dns down") }
        }
        #expect(plain?.message == "dns down")
        #expect(plain.map(isGatewayReauthRequired) == false)

        let empty = await #expect(throws: GatewayWsUrlError.self) {
            try await resolveGatewayWsURL(connection) { _ in .failure(error: "") }
        }
        #expect(empty?.message == "Could not refresh the remote gateway WebSocket ticket.")
    }

    @Test("token/local prefers a fresh URL and falls back to the cached one")
    func tokenFallback() async throws {
        let connection = GatewayWsConnection(wsUrl: "ws://127.0.0.1:8642/ws?token=cached", authMode: .token)
        #expect(try await resolveGatewayWsURL(connection) { _ in .url("ws://127.0.0.1:8642/ws?token=fresh") } == "ws://127.0.0.1:8642/ws?token=fresh")
        #expect(try await resolveGatewayWsURL(connection) { _ in .failure(error: "boom") } == connection.wsUrl)
        #expect(try await resolveGatewayWsURL(connection) { _ in throw GatewayWsUrlError("thrown") } == connection.wsUrl)
        #expect(try await resolveGatewayWsURL(connection, mint: nil) == connection.wsUrl)
        #expect(try await resolveGatewayWsURL(GatewayWsConnection(wsUrl: "ws://local/ws"), mint: nil) == "ws://local/ws")
    }

    @Test("buildHermesWebSocketURL normalizes base/endpoint paths and lets the auth param win")
    func buildURL() {
        #expect(
            buildHermesWebSocketURL(.init(scheme: "https:", host: "gw.example.com", path: "api/ws", basePath: "hermes//"))
                == "wss://gw.example.com/hermes/api/ws"
        )
        #expect(buildHermesWebSocketURL(.init(scheme: "http", host: "127.0.0.1:8642", path: "/ws")) == "ws://127.0.0.1:8642/ws")
        #expect(
            buildHermesWebSocketURL(.init(
                scheme: "wss",
                host: "h",
                path: "/ws",
                params: ["token": "stale", "b": "x y", "a": "é&"],
                authParam: (name: "token", value: "fresh")
            )) == "wss://h/ws?a=%C3%A9%26&b=x+y&token=fresh"
        )
    }

    @Test("isGatewayWebSocketURL accepts only ws/wss with a host")
    func wsURLGuard() {
        #expect(isGatewayWebSocketURL("ws://127.0.0.1:8642/ws"))
        #expect(isGatewayWebSocketURL("WSS://gw.example.com/hermes/ws?ticket=abc"))
        #expect(!isGatewayWebSocketURL("http://127.0.0.1:8642/ws"))
        #expect(!isGatewayWebSocketURL("ws://"))
        #expect(!isGatewayWebSocketURL("[object Object]"))
    }
}
