import Foundation
import HermesContract
import Testing
@testable import HermesGateway

// Port of apps/shared/src/json-rpc-gateway-replay.test.ts.
@Suite("JsonRpcGatewayClient event-seq tracking + replay resume")
struct JsonRpcGatewayClientReplayTests {
    private func makeClient(scheduler: any GatewayScheduler = SystemGatewayScheduler()) -> (JsonRpcGatewayClient, SocketPool) {
        let pool = SocketPool()
        var options = GatewayClientOptions()
        options.socketFactory = pool.factory
        options.heartbeatInterval = .zero
        options.heartbeatDeadline = .zero
        options.connectTimeout = .seconds(1)
        options.scheduler = scheduler
        return (JsonRpcGatewayClient(options: options), pool)
    }

    private func connect(_ client: JsonRpcGatewayClient, _ pool: SocketPool) async throws -> FakeSocket {
        let before = pool.all.count
        let task = Task { try await client.connect("ws://x") }
        #expect(await eventually { pool.all.count == before + 1 })
        let socket = pool.last
        socket.serverOpens()
        try await task.value
        return socket
    }

    private func awaitReplayRequest(_ socket: FakeSocket) async throws -> JSONValue {
        #expect(await eventually { socket.lastRequest?["method"]?.stringValue == "session.events.since" })
        return try #require(socket.lastRequest)
    }

    @Test("rejects non-WebSocket URLs before dialling")
    func rejectsBadURLs() async {
        let (client, pool) = makeClient()
        for bad in ["http://x", "ws://", "[object Object]", ""] {
            let error = await #expect(throws: GatewayError.self) { try await client.connect(bad) }
            if case .invalidURL? = error {} else { Issue.record("expected invalidURL for \(bad)") }
        }
        #expect(pool.all.isEmpty)
        #expect(client.connectionState == .idle)
    }

    @Test("records per-session seq watermarks from live events")
    func recordsWatermarks() async throws {
        let (client, pool) = makeClient()
        let socket = try await connect(client, pool)

        socket.serverEvent("message.delta", sessionId: "s1", seq: 4)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 2)
        socket.serverEvent("tool.start", sessionId: "s2", seq: 9)
        socket.serverEvent("skin.changed")

        #expect(client.seqWatermarks() == ["s1": 4, "s2": 9])
        client.close()
        #expect(client.connectionState == .closed)
    }

    @Test("fetches replay on reconnect for sessions it has watermarks for")
    func fetchesReplay() async throws {
        let (client, pool) = makeClient()
        var socket = try await connect(client, pool)
        socket.serverEvent("message.start", sessionId: "s1", seq: 1)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 5)

        client.invalidate("drop")
        socket = try await connect(client, pool)

        let request = try await awaitReplayRequest(socket)
        #expect(request["params"]?["session_id"] == "s1")
        #expect(request["params"]?["last_seen"] == 5)
        client.close()
    }

    @Test("dispatches replayed events through the normal handler path")
    func dispatchesReplayed() async throws {
        let (client, pool) = makeClient()
        let seen = Recorder<String>()
        _ = client.on("tool.complete") { seen.append("live:\(String(describing: $0.payload?["n"]?.intValue))") }

        var socket = try await connect(client, pool)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 3)

        client.invalidate("drop")
        socket = try await connect(client, pool)
        let request = try await awaitReplayRequest(socket)

        socket.serverFrame([
            "jsonrpc": "2.0",
            "id": request["id"]!,
            "result": [
                "events": [
                    ["type": "tool.complete", "session_id": "s1", "seq": 4, "payload": ["n": 1]],
                    ["type": "tool.complete", "session_id": "s1", "seq": 5, "payload": ["n": 2]],
                ],
                "latest_seq": 5, "truncated": false, "count": 2,
            ],
        ])
        #expect(await eventually { seen.values == ["live:Optional(1)", "live:Optional(2)"] })
        #expect(client.seqWatermarks()["s1"] == 5)
        client.close()
    }

    @Test("does not attempt replay when nothing was ever observed")
    func noReplayWithoutWatermarks() async throws {
        let (client, pool) = makeClient()
        _ = try await connect(client, pool)
        client.invalidate("drop")
        let socket = try await connect(client, pool)
        try await Task.sleep(for: .milliseconds(50))
        #expect(socket.sent.isEmpty)
        client.close()
    }

    @Test("replayed seqs advance watermarks but never regress them")
    func watermarksNeverRegress() async throws {
        let (client, pool) = makeClient()
        var socket = try await connect(client, pool)
        socket.serverEvent("status.update", sessionId: "s1", seq: 10)

        client.invalidate("drop")
        socket = try await connect(client, pool)
        let request = try await awaitReplayRequest(socket)
        socket.serverFrame([
            "jsonrpc": "2.0", "id": request["id"]!,
            "result": ["events": [["type": "status.update", "session_id": "s1", "seq": 2]], "latest_seq": 10, "truncated": false, "count": 1],
        ])
        try await Task.sleep(for: .milliseconds(50))
        #expect(client.seqWatermarks()["s1"] == 10)
        client.close()
    }

    @Test("rejects envelope-shaped replay elements (the #94219 server-shape bug)")
    func rejectsEnvelopeShapedReplay() async throws {
        let (client, pool) = makeClient()
        let seen = Recorder<String>()
        _ = client.on("message.delta") { _ in seen.append("delta") }

        var socket = try await connect(client, pool)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 1)
        #expect(seen.values == ["delta"])

        client.invalidate("drop")
        socket = try await connect(client, pool)
        let request = try await awaitReplayRequest(socket)
        socket.serverFrame([
            "jsonrpc": "2.0", "id": request["id"]!,
            "result": [
                "events": [["jsonrpc": "2.0", "method": "event", "params": ["type": "message.delta", "session_id": "s1", "seq": 2]]],
                "latest_seq": 2, "truncated": false, "count": 1,
            ],
        ])
        try await Task.sleep(for: .milliseconds(50))
        #expect(seen.values == ["delta"])
        client.close()
    }

    @Test("holds live frames racing the replay fetch — no double dispatch, no skipped gap")
    func holdsRacingLiveFrames() async throws {
        let (client, pool) = makeClient()
        let seen = Recorder<Int>()
        _ = client.on("message.delta") { if let seq = $0.seq { seen.append(seq) } }

        var socket = try await connect(client, pool)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 2)
        #expect(seen.values == [2])

        client.invalidate("drop")
        socket = try await connect(client, pool)
        let request = try await awaitReplayRequest(socket)

        socket.serverEvent("message.delta", sessionId: "s1", seq: 5)
        socket.serverEvent("message.delta", sessionId: "s1", seq: 6)
        #expect(seen.values == [2])

        socket.serverFrame([
            "jsonrpc": "2.0", "id": request["id"]!,
            "result": [
                "events": [
                    ["type": "message.delta", "session_id": "s1", "seq": 3],
                    ["type": "message.delta", "session_id": "s1", "seq": 4],
                    ["type": "message.delta", "session_id": "s1", "seq": 5],
                ],
                "latest_seq": 5, "truncated": false, "count": 3,
            ],
        ])
        #expect(await eventually { seen.values == [2, 3, 4, 5, 6] })
        #expect(client.seqWatermarks()["s1"] == 6)
        client.close()
    }

    @Test("clears stale watermarks when the backend epoch changes (restart poisoning)")
    func epochReset() async throws {
        let (client, pool) = makeClient()
        var socket = try await connect(client, pool)
        socket.serverEvent("gateway.ready", payload: ["replay_epoch": "epoch-A"])
        socket.serverEvent("message.delta", sessionId: "s1", seq: 97)
        #expect(client.seqWatermarks() == ["s1": 97])

        client.invalidate("drop")
        socket = try await connect(client, pool)
        let request = try await awaitReplayRequest(socket)
        socket.serverFrame([
            "jsonrpc": "2.0", "id": request["id"]!,
            "result": ["events": [], "latest_seq": 0, "truncated": false, "count": 0, "epoch": "epoch-B"],
        ])
        #expect(await eventually { client.seqWatermarks().isEmpty })

        socket.serverEvent("message.delta", sessionId: "s1", seq: 3)
        #expect(client.seqWatermarks() == ["s1": 3])
        client.close()
    }

    @Test("frames from a superseded socket generation are ignored")
    func staleGenerationIgnored() async throws {
        let (client, pool) = makeClient()
        let seen = Recorder<String>()
        _ = client.onAny { seen.append($0.type) }
        let states = Recorder<ConnectionState>()
        _ = client.onState { states.append($0) }

        let stale = try await connect(client, pool)
        client.invalidate("drop")
        let fresh = try await connect(client, pool)

        stale.serverEvent("message.delta", sessionId: "s1", seq: 1)
        stale.close()
        fresh.serverEvent("skin.changed")

        #expect(seen.values == ["skin.changed"])
        #expect(client.connectionState == .open)
        #expect(states.values == [.idle, .connecting, .open, .closed, .connecting, .open])
        client.close()
    }

    @Test("connect fails with connectFailed when the server closes during the handshake or the timeout elapses")
    func connectFailures() async throws {
        let scheduler = ManualScheduler()
        let (client, pool) = makeClient(scheduler: scheduler)

        let closed = Task { try await client.connect("ws://x") }
        #expect(await eventually { pool.all.count == 1 })
        pool.last.close()
        let closeError = await #expect(throws: GatewayError.self) { try await closed.value }
        if case .connectFailed? = closeError {} else { Issue.record("expected connectFailed, got \(String(describing: closeError))") }
        // The permanent close path drops the generation to `.closed` first (same as the TS client).
        #expect(client.connectionState == .closed)

        let timedOut = Task { try await client.connect("ws://x") }
        #expect(await eventually { pool.all.count == 2 && scheduler.pendingCount == 1 })
        scheduler.advance(.seconds(1))
        let timeoutError = await #expect(throws: GatewayError.self) { try await timedOut.value }
        if case .connectFailed? = timeoutError {} else { Issue.record("expected connectFailed, got \(String(describing: timeoutError))") }
        #expect(!pool.last.isOpen)
    }

    @Test("request() refuses while not connected and routes typed calls through the generated contract")
    func typedCalls() async throws {
        let (client, pool) = makeClient()
        let notConnected = await #expect(throws: GatewayError.self) { try await client.request("session.list") }
        #expect(notConnected?.message == "gateway not connected")

        let socket = try await connect(client, pool)
        let list = Task { try await client.call(RPC.SessionList.self, .init(limit: 5, includeHidden: true)) }
        #expect(await eventually { socket.lastRequest?["method"]?.stringValue == "session.list" })
        let request = try #require(socket.lastRequest)
        #expect(request["params"] == ["limit": 5, "include_hidden": true])
        socket.serverFrame(["jsonrpc": "2.0", "id": request["id"]!, "result": ["sessions": []]])
        let result = try await list.value
        #expect(result.sessions.isEmpty)
        client.close()
    }
}
