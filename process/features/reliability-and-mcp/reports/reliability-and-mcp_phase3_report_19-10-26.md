# Phase 3 — MCP Server — Completion Report

**Plan:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` (§3.1–§3.5)
**Date:** 2026-10-19
**Gate:** `swift build && swift test` — both exit 0.

## Gate evidence

```
swift build  → Build complete! (0.09s)
swift test   → Test Suite 'All tests' passed at 2026-10-19 11:39:53.811.
               Executed 560 tests, with 0 failures (0 unexpected) in 61.875 (61.916) seconds
```

(560 vs Phase 2's 548 — +12 new `McpServerTest` cases. No existing test was touched or
regressed.)

## §3.1–§3.5 checklist

| Item | Status | Notes |
|---|---|---|
| §3.1 `McpWire.swift` — JSON-RPC envelope | Done, with one resolved ambiguity | `McpId`/`McpValue`/`McpRequest`/`McpResponse`/`McpError`. `McpRequest.id` explicitly distinguishes "key absent" (notification) from "key present as JSON `null`" via `KeyedDecodingContainer.decodeNilOrNull`, which the plan's own comment flagged as needing care but did not fully specify how to resolve for `Codable` synthesis — resolved with a custom `init(from:)` rather than relying on `decodeIfPresent`. |
| §3.1 `McpServer.swift` — dispatcher + stdio loop | Done | `handle(_:) -> Data?` is pure (no stdin/stdout); `runStdio()` is the thin loop around it. Handles `initialize` (echoes the client's `protocolVersion` if sent, else a `supportedProtocolVersion` constant; `serverInfo.name == "lidcode"`, `serverInfo.version == LidCodeVersion.current`), `notifications/initialized` (and every other id-less message) → no reply, `tools/list`, `tools/call`, `ping` → `{}`, unknown method → `-32601`, malformed JSON → `-32700` with `id: null`. stdout carries only JSON-RPC lines; nothing else is printed to it anywhere in this server. |
| §3.1 `McpTools.swift` — 8 tools | Done | `lidcode_status`, `lidcode_lid`, `lidcode_usage`, `lidcode_sessions`, `lidcode_alerts`, `lidcode_guard`, `lidcode_settings`, `lidcode_restart_app`. Each returns an `McpToolResult { summary, json, isError }`; `McpServer` assembles the MCP `content`/`structuredContent`/`isError` result shape from that. |
| `lidcode_status` short-timeout + not-running/not-responding | Done | Uses `timeoutSecond: 3` (not the CLI's default 5s) specifically so a hung app cannot stall the stdio loop beyond a few seconds. `autoRestartIfDown` (default `false`) is opt-in — a plain status read never has a side effect unless explicitly asked. On failure, summary says "not running or not responding" (deliberately not claiming which, since a hung socket times out exactly like a closed one — see `LiveAppControl`'s doc comment) and names `lidcode_restart_app`. |
| Human-readable summary + structured JSON | Done | Every tool returns both; `McpServer.toolsCallResponse` puts the summary first in `content[0].text`, followed by pretty-printed JSON, and duplicates the same JSON under `structuredContent` for a caller that wants to parse rather than read. |
| Absolute + relative times | Done | `McpTools.timeFields(_:now:)` returns `{at: "<local time>", relative: "in 42m"/"42m ago"}` for `lidcode_status`'s `expiresAt`, `lidcode_usage`'s `fiveHourResetsAt`/`sevenDayResetsAt`, `lidcode_sessions`'s `lastSeenAt`, and `lidcode_alerts`'s `at`. |
| Tool descriptions written for Claude as reader | Done | Each description states what the tool returns and when to use it (e.g. `lidcode_status`: "Use this to answer 'is my Mac staying awake', 'how much time is left on the lid timer'..."); every input has a JSON Schema type, and enums/ranges where they apply (`mode: ["manual","smart"]`, `minutes: 1...180`, `lidEndingLeadMinute: 1...60`, etc.). |
| §3.2 CLI wiring | Done | `case "mcp": McpServer.runStdio()` added after `case "doctor":`, before `case "--version"`, matching the plan's placement. One help-text line added. |
| §3.3 Registration | **Deferred to Phase 4, as planned** | Per the task's explicit instruction, `~/.claude.json` and `~/.claude-advo` were **not** touched in this phase. See "Registration — prepared, not executed" below for the exact commands Phase 4 should run. |
| §3.4 Tests | Done | `Tests/LidCodeKitTest/McpServerTest.swift`, 12 cases (8 required + 4 extra) — see below. |
| §3.5 Touchpoints | Matches plan | `Sources/LidCodeKit/Mcp/{McpWire,McpServer,McpTools}.swift` (new), `Sources/LidCodeCli/main.swift` (new `mcp` case + help line), `Tests/LidCodeKitTest/McpServerTest.swift` (new). |

## Deviations from the plan text

1. **`LineSocketClient` exists as named in the plan** — the plan's sketch referenced
   `LineSocketClient`/`AppRequest`/`AppResponse` as if confirming them; checked the real
   file (`Sources/LidCodeKit/Ipc/UnixSocket.swift`) and the names/signatures match
   exactly (`LineSocketClient(path:)`, `.connect(timeoutSecond:)`,
   `.roundTrip(_:expecting:)`). No deviation needed; noted because the plan's own
   sketch-vs-code distinction matters per the task's instructions.
2. **`McpRequest`/`McpResponse` are not literally `Codable`** — the plan's sketch marks
   both `Codable`. Implemented `McpRequest` as `Decodable`-only (the server never needs
   to *encode* a request — it only ever decodes one from stdin) and `McpResponse`/
   `McpError` as `Encodable`-only (the server only ever encodes a response). This is a
   stricter version of the same shape, not a behavioral difference; nothing outside
   this file touches these types, so the public-contract blast radius is unchanged from
   the plan's claim that this phase is "purely additive, zero risk to Phases 1–2".
3. **`AppControlling.send` keeps its `timeoutSecond: Int` parameter required (no
   default) at the protocol level** — Swift does not allow a default argument value on
   a protocol requirement; `LiveAppControl.send` keeps the convenience default
   (`= 5`) on the concrete type for direct callers, but every call site in
   `McpTools.swift` passes an explicit timeout anyway (3s for `lidcode_status`, 5s for
   everything else, matching the CLI's own conventions), so this has no observable
   effect.
4. **`lidcode_alerts` forwards directly, no stub** — the plan's §3.1 item 5 anticipated
   a possible ordering where Phase 3 ships before Phase 2's `AppRequest.alerts` case
   exists, and asked for a graceful "not available" stub in that case. Phase 2 landed
   first (per the plan's own required execution order), so `AppRequest.alerts(limit:)`
   and `AppResponse.alertLog` already exist; `lidcode_alerts` forwards to them directly
   with no stub path. Documented rather than silently skipped, since the plan explicitly
   called out this contingency.
5. **Response shape for a tool-level failure** — the plan's sketch did not specify the
   exact `tools/call` result shape. Implemented the common MCP convention: `tools/call`
   always succeeds at the JSON-RPC layer (`result`, never `error`, for a known method
   with valid top-level shape); a tool's own failure (bad arguments, app unreachable,
   unknown tool name) is reported via `result.isError: true` with an explanatory
   `content[0].text`, not a JSON-RPC-level error. This is the standard MCP pattern and
   was not contradicted by anything in the plan.

## Tests added (§3.4)

`Tests/LidCodeKitTest/McpServerTest.swift`, 12 cases against a `FakeAppControl`
(`AppControlling` fake, no real Unix socket):

- `testInitializeHandshake` — asserts `protocolVersion`/`capabilities`/`serverInfo`
  (`name == "lidcode"`, `version == LidCodeVersion.current`).
- `testInitializeEchoesClientProtocolVersion` — extra, beyond the plan's list.
- `testNotificationsInitializedProducesNoReply` — `handle(_:)` returns `nil` for an
  id-less request.
- `testPingReturnsAnEmptyResult` — extra.
- `testToolsListReturnsAllEightTools` — asserts all 8 names, and that each has a
  non-empty `description` and a non-nil `inputSchema`.
- `testToolsCallStatusForwardsToAppControllingAndShapesResult` — injects a canned
  `.snapshot(...)`, asserts the fake received a `.status` request and the result's
  `structuredContent` fields match (`isRunning`, `isClamshellActive`), plus the text
  summary contains the expected "Lid mode ON" phrase.
- `testToolsCallLidForwardsClamshellRequestWithCorrectArguments` — asserts the fake
  receives `AppRequest.clamshell(isOn: true, second: 600, mode: .manual)` for
  `{on: true, minutes: 10}`.
- `testToolsCallWhenAppUnreachableReturnsIsRunningFalseWithoutCrashing` — fake returns
  `.failed(...)`; asserts the graceful shape and that exactly one request was sent (no
  auto-restart side effect without `autoRestartIfDown: true`).
- `testToolsCallSessionsShapesRunningAndFinishedSessions` — extra, beyond the plan's
  list; exercises `lidcode_sessions`' shaping of `AgentSessionInfo` into JSON.
- `testUnknownMethodReturnsJsonRpcMethodNotFoundError` — `-32601`.
- `testMalformedJsonLineIsIgnoredNotCrashing` — a garbage line produces a `-32700`
  response with `id: null`, not a crash.
- `testToolsCallWithUnknownToolNameReportsErrorWithoutCrashing` — unknown tool name
  inside a well-formed `tools/call` reports `isError: true` without crashing.

## Manual stdio smoke test (debug build)

Ran against `.build/debug/lidcode mcp` directly (the app was **not** running at the
time — `ps aux | grep -i lidcode` showed only the root helper daemon — so the
`lidcode_status` "not reachable" response below is the correct, expected outcome for
this environment, not a bug):

**Input** (4 lines piped to stdin):
```
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"lidcode_status","arguments":{}}}
```

**stdout** (3 lines — the notification correctly produced no reply):
```
{"id":1,"result":{"capabilities":{"tools":{}},"serverInfo":{"version":"0.2.1","name":"lidcode"},"protocolVersion":"2024-11-05"},"jsonrpc":"2.0"}
{"id":2,"result":{"tools":[ ...8 tool definitions, each with name/description/inputSchema... ]},"jsonrpc":"2.0"}
{"id":3,"result":{"isError":false,"structuredContent":{"isRunning":false,"detail":"LidCode app is not reachable: cannot connect: No such file or directory"},"content":[{"text":"LidCode app is not running or not responding (LidCode app is not reachable: cannot connect: No such file or directory). Call lidcode_restart_app to relaunch it, then try again.\n\n{\n  \"detail\" : \"...\",\n  \"isRunning\" : false\n}","type":"text"}]},"jsonrpc":"2.0"}
```

**stderr**: empty.

This confirms: the notification produced no reply line (3 replies for 4 inputs);
`initialize` echoed the requested `protocolVersion` and reported the correct
`serverInfo`; `tools/list` returned all 8 tools with descriptions and schemas;
`tools/call` for `lidcode_status` against a genuinely down app returned the
graceful "not reachable" shape with `isError: false` (a successful *query* that
happens to report "down", not a tool failure) and no auto-restart side effect; and
stdout carried nothing but the three JSON-RPC reply lines.

## Registration — prepared, not executed (§3.3, deferred to Phase 4)

Not run in this phase, per the task's explicit scope boundary. For Phase 4:

1. Resolve the installed CLI path: `readlink -f ~/.local/bin/lidcode` (do not assume;
   confirm live).
2. Default account: `claude mcp add --scope user lidcode -- <resolved-path> mcp`
3. Second account: `CLAUDE_CONFIG_DIR=~/.claude-advo claude mcp add --scope user lidcode -- <resolved-path> mcp`
4. Verify: `claude mcp list` and `CLAUDE_CONFIG_DIR=~/.claude-advo claude mcp list`,
   confirming the exact installed Claude Code version's "connected" wording live
   rather than assuming it (per the plan's own open question #4).

`~/.claude.json` and `~/.claude-advo` were not read, written, or otherwise touched
during this phase's execution.

## Touched files

- `Sources/LidCodeKit/Mcp/McpWire.swift` — new file.
- `Sources/LidCodeKit/Mcp/McpServer.swift` — new file.
- `Sources/LidCodeKit/Mcp/McpTools.swift` — new file.
- `Sources/LidCodeCli/main.swift` — new `mcp` case; one help-text line.
- `Tests/LidCodeKitTest/McpServerTest.swift` — new file.

No commits were made; the worktree is left uncommitted per instruction.
`/Applications/LidCode.app` was not touched, `~/.claude.json`/`~/.claude-advo` were not
touched — all Phase 4 scope, untouched as instructed.
