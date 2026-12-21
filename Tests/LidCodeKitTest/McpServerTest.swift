import XCTest
@testable import LidCodeKit

/// A fake `AppControlling` so `McpServer`/`McpTools` can be tested without a real
/// Unix socket or a running app — mirrors the pattern `AgentSessionReading` fakes
/// already use elsewhere in this test target.
private final class FakeAppControl: AppControlling, @unchecked Sendable {
    /// Every request this fake received, in order, for assertions on what a tool
    /// actually sent across the wire.
    var received: [AppRequest] = []
    var responses: [AppResponse] = [.failed("no response queued")]

    func send(_ request: AppRequest, timeoutSecond: Int) -> AppResponse {
        received.append(request)
        guard !responses.isEmpty else { return .failed("no response queued") }
        return responses.count > 1 ? responses.removeFirst() : responses[0]
    }
}

final class McpServerTest: XCTestCase {
    private func line(_ json: String) -> Data { Data(json.utf8) }

    private func decodeResponse(_ data: Data?) -> [String: Any] {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("reply was not a JSON object")
            return [:]
        }
        return object
    }

    // MARK: - Protocol core

    func testInitializeHandshake() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)))
        XCTAssertEqual(reply["id"] as? Int, 1)
        guard let result = reply["result"] as? [String: Any] else { return XCTFail("missing result") }
        XCTAssertNotNil(result["protocolVersion"])
        XCTAssertNotNil(result["capabilities"])
        guard let serverInfo = result["serverInfo"] as? [String: Any] else { return XCTFail("missing serverInfo") }
        XCTAssertEqual(serverInfo["name"] as? String, "lidcode")
        XCTAssertEqual(serverInfo["version"] as? String, LidCodeVersion.current)
    }

    func testInitializeEchoesClientProtocolVersion() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#)))
        let result = reply["result"] as? [String: Any]
        XCTAssertEqual(result?["protocolVersion"] as? String, "2099-01-01")
    }

    func testNotificationsInitializedProducesNoReply() {
        let server = McpServer(app: FakeAppControl())
        XCTAssertNil(server.handle(line(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)))
    }

    func testPingReturnsAnEmptyResult() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#)))
        XCTAssertEqual(reply["id"] as? String, "p1")
        XCTAssertNotNil(reply["result"])
    }

    func testToolsListReturnsAllEightTools() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)))
        guard let result = reply["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else { return XCTFail("missing tools array") }
        XCTAssertEqual(tools.count, 8)
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, Set([
            "lidcode_status", "lidcode_lid", "lidcode_usage", "lidcode_sessions",
            "lidcode_alerts", "lidcode_guard", "lidcode_settings", "lidcode_restart_app",
        ]))
        for tool in tools {
            XCTAssertFalse((tool["description"] as? String ?? "").isEmpty, "\(tool["name"] ?? "?") needs a description")
            XCTAssertNotNil(tool["inputSchema"], "\(tool["name"] ?? "?") needs an inputSchema")
        }
    }

    // MARK: - tools/call

    func testToolsCallStatusForwardsToAppControllingAndShapesResult() {
        let fake = FakeAppControl()
        let snapshot = RuntimeSnapshot(isAwakeHeld: true, isClamshellActive: true)
        fake.responses = [.snapshot(snapshot)]
        let server = McpServer(app: fake)
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"lidcode_status","arguments":{}}}"#)))
        guard case .status = fake.received.first else { return XCTFail("expected a .status request") }
        guard let result = reply["result"] as? [String: Any] else { return XCTFail("missing result") }
        XCTAssertEqual(result["isError"] as? Bool, false)
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["isRunning"] as? Bool, true)
        XCTAssertEqual(structured?["isClamshellActive"] as? Bool, true)
        guard let content = result["content"] as? [[String: Any]], let first = content.first else {
            return XCTFail("missing content")
        }
        XCTAssertEqual(first["type"] as? String, "text")
        XCTAssertTrue((first["text"] as? String ?? "").contains("Lid mode ON"))
    }

    func testToolsCallLidForwardsClamshellRequestWithCorrectArguments() {
        let fake = FakeAppControl()
        fake.responses = [.ok("closed-lid on")]
        let server = McpServer(app: fake)
        _ = server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"lidcode_lid","arguments":{"on":true,"minutes":10}}}"#))
        guard case .clamshell(let isOn, let second, let mode, let keepUntilTimer) = fake.received.first else {
            return XCTFail("expected a .clamshell request")
        }
        XCTAssertEqual(isOn, true)
        XCTAssertEqual(second, 600)
        XCTAssertEqual(mode, .manual)
        // Default (no `keep_until_timer` argument): MCP's default is auto-off applies.
        XCTAssertEqual(keepUntilTimer, false)
    }

    func testToolsCallWhenAppUnreachableReturnsIsRunningFalseWithoutCrashing() {
        let fake = FakeAppControl()
        fake.responses = [.failed("connection refused")]
        let server = McpServer(app: fake)
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"lidcode_status","arguments":{}}}"#)))
        let result = reply["result"] as? [String: Any]
        let structured = result?["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["isRunning"] as? Bool, false)
        // Read-only status must never trigger a restart on its own.
        XCTAssertEqual(fake.received.count, 1)
    }

    func testToolsCallSessionsShapesRunningAndFinishedSessions() {
        let fake = FakeAppControl()
        let now = Date()
        let running = AgentSessionInfo(id: "a", agent: "claude", cwd: "/tmp/a", project: "a",
                                        title: "a", titleSource: "cwd-basename", status: .running,
                                        lastEvent: "x", lastSeenAt: now, statusChangedAt: now)
        var snapshot = RuntimeSnapshot()
        snapshot.agentSession = AgentSessionSnapshot(sessions: [running])
        fake.responses = [.snapshot(snapshot)]
        let server = McpServer(app: fake)
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"lidcode_sessions","arguments":{}}}"#)))
        let structured = (reply["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        let sessions = structured?["sessions"] as? [[String: Any]]
        XCTAssertEqual(sessions?.count, 1)
        XCTAssertEqual(sessions?.first?["status"] as? String, "running")
    }

    func testUnknownMethodReturnsJsonRpcMethodNotFoundError() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(#"{"jsonrpc":"2.0","id":1,"method":"not/a/real/method"}"#)))
        guard let error = reply["error"] as? [String: Any] else { return XCTFail("expected an error") }
        XCTAssertEqual(error["code"] as? Int, -32601)
    }

    func testMalformedJsonLineIsIgnoredNotCrashing() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line("{ this is not json")))
        guard let error = reply["error"] as? [String: Any] else { return XCTFail("expected a parse error") }
        XCTAssertEqual(error["code"] as? Int, -32700)
        XCTAssertNil(reply["id"] as? Int)
    }

    func testToolsCallWithUnknownToolNameReportsErrorWithoutCrashing() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"not_a_real_tool","arguments":{}}}"#)))
        let result = reply["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
    }

    /// Review #9: `structuredContent` must be OMITTED entirely when a tool has
    /// nothing structured to report, not sent as the literal JSON `null` —
    /// those are different things to an MCP client that distinguishes "no
    /// structured content" from "structured content is null".
    func testStructuredContentKeyIsOmittedWhenToolHasNoJson() {
        let server = McpServer(app: FakeAppControl())
        let reply = decodeResponse(server.handle(line(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"not_a_real_tool","arguments":{}}}"#)))
        let result = reply["result"] as? [String: Any]
        XCTAssertNil(result?["structuredContent"], "the key itself must be absent, not present-with-null")
    }
}
