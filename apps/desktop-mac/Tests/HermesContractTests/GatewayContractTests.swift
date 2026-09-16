import Foundation
import Testing
@testable import HermesContract

private func json(_ text: String) throws -> JSONValue {
    try #require(JSONValue(data: Data(text.utf8)))
}

private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
    try JSONValue(encoding: value).decode(T.self)
}

@Suite("Generated gateway contract")
struct GatewayContractTests {
    @Test("struct fields use the exact snake_case wire keys and omit nil optionals")
    func wireKeys() throws {
        let params = SessionListParams(limit: 20, includeHidden: false)
        let encoded = try JSONValue(encoding: params)
        #expect(encoded == ["limit": 20, "include_hidden": false])

        let decoded = try json(#"{"sessions":[{"id":"abc","started_at":1.5,"message_count":3,"unknown_key":true}]}"#)
            .decode(SessionListResult.self)
        #expect(decoded.sessions.count == 1)
        #expect(decoded.sessions[0].id == "abc")
        #expect(decoded.sessions[0].startedAt == 1.5)
        #expect(decoded.sessions[0].messageCount == 3)
        #expect(decoded.sessions[0].title == nil)
    }

    @Test("extra=allow models keep undeclared keys in additionalProperties and re-emit them")
    func additionalProperties() throws {
        let value = try json(#"{"subagent_id":"sa1","depth":2,"custom":{"n":1},"flag":true}"#)
        let decoded = try value.decode(ActiveSubagent.self)
        #expect(decoded.subagentId == "sa1")
        #expect(decoded.depth == 2)
        #expect(decoded.additionalProperties == ["custom": ["n": 1], "flag": true])
        #expect(try JSONValue(encoding: decoded) == value)
    }

    @Test("string enums are extensible: known values are typed, unknown values survive untouched")
    func extensibleEnums() throws {
        #expect(try json(#""plan""#).decode(UsageBarKind.self) == .plan)
        let unknown = try json(#""future-kind""#).decode(UsageBarKind.self)
        #expect(!unknown.isKnown)
        #expect(unknown.rawValue == "future-kind")
        #expect(try JSONValue(encoding: unknown) == "future-kind")
        let allKnown = UsageBarKind.knownValues.allSatisfy { $0.isKnown }
        #expect(allKnown)
    }

    @Test("discriminated unions dispatch on the discriminator key and reject unknown tags")
    func discriminatedUnions() throws {
        let pid = try json(#"{"type":"pid","target":4242,"reason":"wait"}"#).decode(GoalSnapshotWaitBarrier.self)
        guard case .pid(let target) = pid else {
            Issue.record("expected .pid, got \(pid)")
            return
        }
        #expect(target.target == .int(4242))
        #expect(target.reason == "wait")

        let until = try json(#"{"type":"until","until_at":99.5}"#).decode(GoalSnapshotWaitBarrier.self)
        guard case .until(let value) = until else {
            Issue.record("expected .until, got \(until)")
            return
        }
        #expect(value.untilAt == 99.5)
        #expect(try JSONValue(encoding: until) == ["type": "until", "until_at": 99.5])

        #expect(throws: DecodingError.self) {
            try json(#"{"type":"nope"}"#).decode(GoalSnapshotWaitBarrier.self)
        }
    }

    @Test("untagged scalar unions pick the matching variant")
    func scalarUnions() throws {
        #expect(try json("12.5").decode(BillingChargeParamsAmountUsd.self) == .number(12.5))
        #expect(try json(#""12.50""#).decode(BillingChargeParamsAmountUsd.self) == .string("12.50"))
        #expect(throws: DecodingError.self) { try json("true").decode(BillingChargeParamsAmountUsd.self) }
    }

    @Test("method, event and server-request registries carry the wire names")
    func registries() {
        #expect(RPC.SessionList.name == "session.list")
        #expect(RPCMethodName(rawValue: RPC.SessionList.name) == .sessionList)
        #expect(RPCMethodName.allCases.count > 200)
        #expect(Set(RPCMethodName.allCases.map(\.rawValue)).count == RPCMethodName.allCases.count)

        #expect(ServerRequest.Approval.name == "approval")
        #expect(ServerRequestName(rawValue: "clarify") == .clarify)
        #expect(ServerRequestName.allCases.count == 12)

        #expect(GatewayEventType.messageDelta.rawValue == "message.delta")
        #expect(GatewayEventType.allCases.count > 60)
    }

    @Test("GatewayEventPayload.decode routes a wire type to its typed payload")
    func eventPayloads() throws {
        let delta = try GatewayEventPayload.decode(type: "message.delta", payload: ["text": "hi", "verbose": true])
        guard case .messageDelta(let payload)? = delta else {
            Issue.record("expected .messageDelta, got \(String(describing: delta))")
            return
        }
        #expect(payload.text == "hi")
        #expect(payload.verbose == true)
        #expect(delta?.type == .messageDelta)

        #expect(try GatewayEventPayload.decode(type: "plugin.custom.event", payload: [:]) == nil)
        #expect(throws: DecodingError.self) {
            try GatewayEventPayload.decode(type: "agent.terminal.output", payload: ["chunk": "x"])
        }
    }

    @Test("typed method params/results round-trip through Codable")
    func methodRoundTrip() throws {
        let result = SessionListResult(sessions: [
            SessionListRow(id: "s1", title: "One", startedAt: 1, messageCount: 2, source: "cli"),
        ])
        #expect(try roundTrip(result) == result)
        let clarify = ClarifyResult(answer: nil, answers: ["q1": "yes"])
        #expect(try JSONValue(encoding: clarify) == ["answers": ["q1": "yes"]])
    }
}

@Suite("JSONValue")
struct JSONValueTests {
    @Test("round-trips arbitrary JSON, preserving nulls and nesting")
    func roundTrip() throws {
        let text = #"{"a":[1,2.5,"x",null,true],"b":{"c":{}},"d":"é"}"#
        let value = try json(text)
        #expect(value["a"]?[1] == 2.5)
        #expect(value["a"]?[3] == .null)
        #expect(value["b"]?["c"] == [:])
        #expect(value["missing"] == nil)
        let reencoded = try JSONEncoder.contract.encode(value)
        #expect(JSONValue(data: reencoded) == value)
    }

    @Test("rejects invalid JSON instead of trapping")
    func invalid() {
        #expect(JSONValue(data: Data("not json".utf8)) == nil)
        #expect(JSONValue(data: Data("{".utf8)) == nil)
    }

    @Test("integer accessors only accept whole numbers")
    func integers() {
        #expect(JSONValue.number(3).intValue == 3)
        #expect(JSONValue.number(3.5).intValue == nil)
        #expect(JSONValue.string("3").intValue == nil)
    }
}
