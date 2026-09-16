import Foundation
import HermesContract
import Testing
@testable import HermesGateway

// Exercises the real connection leg (URLSessionWebSocketTask -> `hermes serve` /api/ws)
// instead of a fake socket. Opt-in: set HERMES_GATEWAY_WS_URL to a live
// `ws://host:port/api/ws?token=...`; `scripts/live-gateway-test.sh` starts a server
// against a temp HERMES_HOME and runs only this suite.
@Suite("Live `hermes serve` gateway", .serialized)
struct LiveGatewayIntegrationTests {
    static var liveURL: String? {
        let value = ProcessInfo.processInfo.environment["HERMES_GATEWAY_WS_URL"] ?? ""
        return value.isEmpty ? nil : value
    }

    @Test("connects, receives gateway.ready, and round-trips a typed RPC", .enabled(if: liveURL != nil))
    func connectAndCall() async throws {
        let url = try #require(Self.liveURL)
        var options = GatewayClientOptions()
        options.connectTimeout = .seconds(20)
        options.requestTimeout = .seconds(20)
        let client = JsonRpcGatewayClient(options: options)
        defer { client.close() }

        let ready = Recorder<GatewayEvent>()
        let readySub = client.on(.gatewayReady) { ready.append($0) }
        defer { readySub.cancel() }
        let states = Recorder<ConnectionState>()
        let stateSub = client.onState { states.append($0) }
        defer { stateSub.cancel() }

        try await client.connect(url)
        #expect(client.connectionState == .open)
        #expect(await eventually(timeout: .seconds(20)) { !ready.values.isEmpty })

        let list = try await client.call(RPC.SessionList.self, .init(limit: 5))
        #expect(list.sessions.count <= 5)

        let raw = try await client.request("session.list", params: ["limit": 1])
        #expect(raw["sessions"]?.arrayValue != nil)

        let missing = await #expect(throws: JsonRpcGatewayError.self) {
            try await client.request("desktop_mac.no_such_method")
        }
        #expect(missing?.code == jsonRpcMethodNotFound)

        client.close()
        #expect(await eventually { client.connectionState == .closed })
        #expect(states.values.first == .connecting)
        #expect(states.values.contains(.open))
    }

    @Test("a bad token is refused during the handshake", .enabled(if: liveURL != nil))
    func badTokenRefused() async throws {
        let live = try #require(Self.liveURL)
        var components = try #require(URLComponents(string: live))
        components.queryItems = [URLQueryItem(name: "token", value: "definitely-not-the-token")]
        let url = try #require(components.string)

        var options = GatewayClientOptions()
        options.connectTimeout = .seconds(20)
        let client = JsonRpcGatewayClient(options: options)
        defer { client.close() }

        let error = await #expect(throws: GatewayError.self) { try await client.connect(url) }
        if case .connectFailed? = error {} else {
            Issue.record("expected connectFailed, got \(String(describing: error))")
        }
        #expect(client.connectionState != .open)
    }
}
