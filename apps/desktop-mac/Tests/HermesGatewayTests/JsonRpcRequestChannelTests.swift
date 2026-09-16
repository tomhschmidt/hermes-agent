import Foundation
import HermesContract
import Testing
@testable import HermesGateway

// Port of apps/shared/src/json-rpc-channel.test.ts.
@Suite("JsonRpcRequestChannel")
struct JsonRpcRequestChannelTests {
    private func makeChannel(
        _ configure: (inout JsonRpcRequestChannelOptions) -> Void = { _ in }
    ) -> (JsonRpcRequestChannel, SpyTransport, ManualScheduler) {
        let scheduler = ManualScheduler()
        var options = JsonRpcRequestChannelOptions()
        options.scheduler = scheduler
        configure(&options)
        let channel = JsonRpcRequestChannel(options: options)
        let transport = SpyTransport()
        channel.attach(transport)
        return (channel, transport, scheduler)
    }

    @Test("routes responses to the pending call and keeps JSON-RPC code/data on errors")
    func routesResponses() async throws {
        let events = Recorder<String>()
        let (channel, transport, _) = makeChannel {
            $0.requestIdPrefix = "x"
            $0.onEvent = { events.append($0.type) }
        }

        let ok = Task { try await channel.request("session.create", params: ["cols": 80]) }
        #expect(await eventually { transport.sent.count == 1 })
        let okId = try #require(transport.last?["id"]?.stringValue)
        #expect(okId == "x1")

        let failing = Task { try await channel.request("projects.create") }
        #expect(await eventually { transport.sent.count == 2 })
        let failId = try #require(transport.last?["id"]?.stringValue)

        channel.handleFrame(#"{"id":"\#(okId)","jsonrpc":"2.0","result":{"ok":true}}"#)
        channel.handleFrame(
            #"{"error":{"code":-32601,"data":{"method":"projects.create"},"message":"unknown method: projects.create"},"id":"\#(failId)","jsonrpc":"2.0"}"#
        )
        channel.handleFrame(#"{"jsonrpc":"2.0","method":"event","params":{"type":"session.info","payload":{}}}"#)
        #expect(channel.handleFrame("not json") == nil)
        channel.handleFrame(#"{"id":"never-sent","jsonrpc":"2.0","result":1}"#)

        #expect(try await ok.value == ["ok": true])
        let error = await #expect(throws: JsonRpcGatewayError.self) { try await failing.value }
        #expect(error?.code == -32601)
        #expect(error?.data == ["method": "projects.create"])
        #expect(events.values == ["session.info"])
    }

    @Test("ignores non-object JSON lines without throwing", arguments: ["null", "42", "\"str\"", "true"])
    func ignoresNonObjectJSON(text: String) {
        let events = Recorder<String>()
        let (channel, _, _) = makeChannel { $0.onEvent = { events.append($0.type) } }

        #expect(channel.handleFrame(text) == nil)
        #expect(events.values.isEmpty)
    }

    @Test("detach fails every in-flight call and a per-call timeout names the method")
    func detachAndTimeout() async throws {
        let (channel, transport, scheduler) = makeChannel { $0.requestTimeout = .seconds(60) }

        let slow = Task { try await channel.request("a.slow", timeout: .seconds(1)) }
        let untilDetach = Task { try await channel.request("b.wait") }
        #expect(await eventually { transport.sent.count == 2 && scheduler.pendingCount == 2 })

        scheduler.advance(.seconds(1))
        let timeout = await #expect(throws: GatewayError.self) { try await slow.value }
        #expect(timeout?.message == "request timed out after 1s: a.slow")

        channel.detach(GatewayError.transport("gateway exited (1)"))
        let detached = await #expect(throws: GatewayError.self) { try await untilDetach.value }
        #expect(detached?.message == "gateway exited (1)")

        let after = await #expect(throws: GatewayError.self) { try await channel.request("c.after") }
        #expect(after?.message == "gateway not connected")
    }

    @Test("'any-inbound' liveness: pings while frames keep arriving and reports a silent transport")
    func anyInboundLiveness() {
        let failures = Recorder<String>()
        let (channel, transport, scheduler) = makeChannel {
            $0.heartbeatDeadline = .milliseconds(300)
            $0.heartbeatInterval = .milliseconds(100)
            $0.heartbeatLiveness = .anyInbound
            $0.onHeartbeatFailure = { failures.append($0.message) }
        }
        channel.startHeartbeat()

        for _ in 0..<6 {
            scheduler.advance(.milliseconds(100))
            channel.handleFrame(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update"}}"#)
        }
        #expect(transport.sent.filter { $0.contains("gateway.ping") }.count >= 5)
        #expect(failures.values.isEmpty)

        scheduler.advance(.milliseconds(400))
        #expect(failures.values == ["WebSocket heartbeat acknowledgement timed out"])

        let pings = transport.sent.count
        scheduler.advance(.milliseconds(500))
        #expect(transport.sent.count == pings)
    }

    @Test("'response' liveness (default): unanswered pings fail the heartbeat even while deltas stream")
    func responseLiveness() async throws {
        let failures = Recorder<String>()
        let (channel, transport, scheduler) = makeChannel {
            $0.heartbeatDeadline = .milliseconds(300)
            $0.heartbeatInterval = .milliseconds(100)
            $0.onHeartbeatFailure = { failures.append($0.message) }
        }
        channel.startHeartbeat()

        func pingIds() -> [String] {
            transport.sentJSON.filter { $0["method"]?.stringValue == "gateway.ping" }.compactMap { $0["id"]?.stringValue }
        }

        for _ in 0..<6 {
            scheduler.advance(.milliseconds(100))
            let id = try #require(pingIds().last)
            channel.handleFrame(#"{"id":"\#(id)","jsonrpc":"2.0","result":{"ok":true}}"#)
        }
        #expect(failures.values.isEmpty)

        let before = transport.sent.count
        let call = Task { try await channel.request("session.list") }
        #expect(await eventually { transport.sent.count == before + 1 })
        let callId = try #require(transport.last?["id"]?.stringValue)

        scheduler.advance(.milliseconds(250))
        channel.handleFrame(#"{"id":"\#(callId)","jsonrpc":"2.0","result":[]}"#)
        _ = try await call.value
        scheduler.advance(.milliseconds(100))
        #expect(failures.values.isEmpty)

        for _ in 0..<4 {
            scheduler.advance(.milliseconds(100))
            channel.handleFrame(#"{"jsonrpc":"2.0","method":"event","params":{"type":"message.delta","payload":{}}}"#)
        }
        #expect(failures.values == ["WebSocket heartbeat acknowledgement timed out"])
    }

    @Test("routes a server request to the first accepting handler and answers -32601 when nobody accepts")
    func serverRequestRouting() throws {
        let unhandled = Recorder<String>()
        let (channel, transport, _) = makeChannel { $0.onUnhandledRequest = { unhandled.append($0.method) } }

        _ = channel.onRequest { request in
            guard request.method == "clarify" else { return false }
            request.respond(["answer": "yes"])
            return true
        }

        channel.handleFrame(#"{"id":"srq-1","jsonrpc":"2.0","method":"clarify","params":{"session_id":"s1"}}"#)
        channel.handleFrame(#"{"id":"srq-2","jsonrpc":"2.0","method":"tour","params":{"session_id":"s1"}}"#)

        let frames = transport.sentJSON
        #expect(frames.count == 2)
        #expect(frames[0] == ["id": "srq-1", "jsonrpc": "2.0", "result": ["answer": "yes"]])
        #expect(frames[1]["id"] == "srq-2")
        #expect(frames[1]["error"]?["code"]?.intValue == -32601)
        #expect(unhandled.values == ["tour"])
    }

    @Test("a server request reply is idempotent: only the first respond/fail reaches the wire")
    func idempotentReply() {
        let (channel, transport, _) = makeChannel()
        _ = channel.onRequest { request in
            request.respond(["answer": "first"])
            request.fail(code: -1, message: "late")
            request.respond(["answer": "third"])
            return true
        }
        channel.handleFrame(#"{"id":"srq-1","jsonrpc":"2.0","method":"clarify","params":{}}"#)
        #expect(transport.sentJSON == [["id": "srq-1", "jsonrpc": "2.0", "result": ["answer": "first"]]])
    }

    @Test("re-delivers open_requests from a response before the caller sees the result, tagged replayed")
    func openRequestsRedelivery() async throws {
        let delivered = Recorder<(id: String, replayed: Bool)>()
        let (channel, transport, _) = makeChannel()
        _ = channel.onRequest { request in
            delivered.append((id: request.id, replayed: request.replayed))
            return true
        }

        let resume = Task { try await channel.request("session.resume", params: ["session_id": "s1"]) }
        #expect(await eventually { transport.sent.count == 1 })
        let rid = try #require(transport.last?["id"]?.stringValue)

        channel.handleFrame(
            #"{"id":"\#(rid)","jsonrpc":"2.0","result":{"open_requests":[{"id":"srq-9","method":"sudo","params":{"session_id":"s1"}}],"session_id":"s1"}}"#
        )
        let result = try await resume.value
        #expect(result["session_id"] == "s1")
        #expect(delivered.values.map(\.id) == ["srq-9"])
        #expect(delivered.values.map(\.replayed) == [true])
    }

    @Test("integer request ids round-trip through the response path")
    func integerRequestIds() async throws {
        let (channel, transport, _) = makeChannel { $0.createRequestId = { .int($0) } }
        let call = Task { try await channel.request("session.list") }
        #expect(await eventually { transport.sent.count == 1 })
        #expect(transport.last?["id"] == 1)
        channel.handleFrame(#"{"id":1,"jsonrpc":"2.0","result":[]}"#)
        #expect(try await call.value == [])
    }
}
