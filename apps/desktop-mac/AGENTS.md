# apps/desktop-mac — native macOS Hermes Desktop (Swift)

Applies on top of the root `AGENTS.md` and `apps/desktop/AGENTS.md`. This is the staged native
replacement for the Electron app in `apps/desktop/`: a Swift/AppKit shell that talks to the same
`hermes serve` backend over the same JSON-RPC contract. macOS 14+, arm64. The backend, the wire
contract, `~/.hermes` and the JS plugin ABI stay where they are — nothing agent-side is rewritten in
Swift.

## Packages (SwiftPM, `Package.swift`)

| Target | Owns | Mirrors |
|---|---|---|
| `HermesContract` | `JSONValue`, `GatewayMethod` / `GatewayServerRequest` protocols, and **generated** `GatewayContract.generated.swift` (every RPC `Params`/`Result`, server-request and event payload, plus `RPC.*`, `ServerRequest.*`, `GatewayEventType`, `GatewayEventPayload`) | `apps/shared/src/gateway-contract.generated.ts` |
| `HermesGateway` | `JsonRpcRequestChannel` (ids, timeouts, heartbeat, server requests, `open_requests` redelivery), `JsonRpcGatewayClient` (socket generations, seq watermarks, `session.events.since` replay, epoch reset), `WebSocketURL` (OAuth fresh-ticket rule, token/local cached fallback), `ReconnectBackoff` | `apps/shared/src/json-rpc-*.ts`, `reconnect-backoff.ts`, `apps/desktop/electron/connection-config.ts` |

**Never edit `GatewayContract.generated.swift` by hand.** It is rendered from
`tui_gateway/contracts/` by `scripts/gen_gateway_contracts.py` (Swift emitter:
`scripts/gen_gateway_contracts_swift.py`) alongside the TS/OpenRPC outputs;
`tests/tui_gateway/contracts/test_generated.py` fails when any of the three is stale. Wire keys are
exact (`CodingKeys`), string enums are extensible (unknown values round-trip), `extra="allow"`
models keep undeclared keys in `additionalProperties`, and an unsupported schema construct makes the
emitter raise rather than emit `JSONValue`.

Behavioural rules the Swift code must keep in lockstep with the TypeScript client (the TUI, dashboard
and Electron app share them): OAuth dials always mint a fresh ticket and never fall back to a cached
URL; token/local dials prefer a fresh URL and use the cached one only when minting fails; a
superseded socket generation's frames are dropped; unhandled server requests get `-32601`; a server
request is answered at most once; replay frames that are envelope-shaped are rejected; watermarks
never regress and reset on a backend epoch change.

## Tests

```bash
cd apps/desktop-mac
swift build --build-tests
swift test --skip LiveGatewayIntegrationTests   # deterministic unit suites (Linux or macOS)
scripts/live-gateway-test.sh                     # real `hermes serve` over /api/ws (macOS only)
```

Unit suites are ports of `apps/shared/src/*.test.ts` and drive a `ManualScheduler` + `FakeSocket`
(`Tests/HermesGatewayTests/TestSupport.swift`) — no sleeps. The live suite exercises the exact
connection leg the app uses (`URLSessionWebSocketTask` → `/api/ws?token=`) against a throwaway
`HERMES_HOME`; it is `.enabled(if:)` `HERMES_GATEWAY_WS_URL` is set. Linux's swift-corelibs
`URLSession` has no WebSocket support, so CI runs it on the macOS lane only
(`.github/workflows/swift-tests.yml`; classifier lane `swift`).
