import Foundation

/// Everything the MCP server needs from the running app, abstracted so tests can
/// inject a fake instead of a real `LineSocketClient` against a real socket.
public protocol AppControlling: Sendable {
    func send(_ request: AppRequest, timeoutSecond: Int) -> AppResponse
}

/// Adapts the existing CLI socket client to `AppControlling`. Lives here, not in
/// `LidCodeCli`, so `McpServer`/`McpTools` stay testable at the `LidCodeKit` level
/// without the CLI target.
public struct LiveAppControl: AppControlling {
    public init() {}

    public func send(_ request: AppRequest, timeoutSecond: Int = 5) -> AppResponse {
        let client = LineSocketClient(path: LidCodePath.appSocket.path)
        do {
            try client.connect(timeoutSecond: timeoutSecond)
            return try client.roundTrip(request, expecting: AppResponse.self)
        } catch {
            // Connect/round-trip failure covers both "app is down" and "app is hung
            // and never answers inside the deadline" — `lidcode_status` is the one
            // caller that cares about telling those apart from a crashed process, and
            // it cannot, by construction: a hung socket times out exactly like a
            // closed one. Both report the same way here; `lidcode_status`'s own text
            // summary is deliberately worded to cover both ("not running or not
            // responding") rather than claim a certainty this layer does not have.
            return .failed("LidCode app is not reachable: \(error.localizedDescription)")
        }
    }
}

/// Hand-rolled MCP server: `initialize`, `notifications/initialized`, `tools/list`,
/// `tools/call`, `ping`. One JSON object per line on stdin, one per line on stdout —
/// the same newline framing `Wire` already uses for the app socket.
///
/// stdout carries **only** JSON-RPC response lines. Every other message (startup,
/// decode failures that cannot even be answered, anything diagnostic) goes to
/// stderr — an MCP client reads stdout as a strict protocol stream, and one stray
/// log line there breaks every reply after it.
public final class McpServer {
    private let app: AppControlling
    /// The MCP protocol version this server was last asked to speak. Defaults to the
    /// server's own supported version until a real `initialize` call negotiates one.
    public static let supportedProtocolVersion = "2024-11-05"

    public init(app: AppControlling = LiveAppControl()) {
        self.app = app
    }

    /// Pure request→response mapping. No stdin/stdout here — `runStdio()` (the only
    /// non-testable part) is a thin loop around this. Returns `nil` for a
    /// notification (no `id`), which per JSON-RPC 2.0 gets no reply at all.
    public func handle(_ requestData: Data) -> Data? {
        guard let request = try? decoder.decode(McpRequest.self, from: requestData) else {
            // A malformed line has no `id` to reply with either — JSON-RPC 2.0 says to
            // use `null` for a parse error specifically, since the id could not even be
            // read.
            return encode(McpResponse(id: .null, error: .parseError))
        }
        guard let id = request.id else {
            // A notification. `notifications/initialized` is the one MCP sends in
            // practice; any other id-less message is still, by the spec, not owed a
            // reply.
            return nil
        }
        switch request.method {
        case "initialize":
            return encode(McpResponse(id: id, result: initializeResult(params: request.params)))
        case "ping":
            return encode(McpResponse(id: id, result: .object([:])))
        case "tools/list":
            return encode(McpResponse(id: id, result: toolsListResult()))
        case "tools/call":
            return encode(toolsCallResponse(id: id, params: request.params))
        default:
            return encode(McpResponse(id: id, error: .methodNotFound(request.method)))
        }
    }

    private func initializeResult(params: McpValue?) -> McpValue {
        // Echo the client's requested version when one was sent — most real MCP
        // clients send the version they support and expect it echoed back verbatim
        // when the server is willing to speak it, which this hand-rolled server
        // always is (there is exactly one wire shape here, no negotiation needed).
        let version = params?["protocolVersion"]?.stringValue ?? Self.supportedProtocolVersion
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": .object([
                "name": .string("lidcode"),
                "version": .string(LidCodeVersion.current),
            ]),
        ])
    }

    private func toolsListResult() -> McpValue {
        .object(["tools": .array(McpTools.all.map { tool in
            .object([
                "name": .string(tool.name),
                "description": .string(tool.description),
                "inputSchema": tool.inputSchema,
            ])
        })])
    }

    private func toolsCallResponse(id: McpId, params: McpValue?) -> McpResponse {
        guard let name = params?["name"]?.stringValue else {
            return McpResponse(id: id, error: McpError(code: -32602, message: "tools/call requires a string 'name'"))
        }
        let arguments = params?["arguments"]
        let result = McpTools.call(name: name, arguments: arguments, app: app)
        var text = result.summary
        let json = result.json
        if json != .null {
            text += "\n\n" + prettyPrinted(json)
        }
        let content: McpValue = .array([.object(["type": .string("text"), "text": .string(text)])])
        // `structuredContent` is omitted entirely when there is nothing
        // structured to report (review #9) — sending the literal JSON `null`
        // for it is a different thing from the key being absent to an MCP
        // client that distinguishes "no structured content" from "structured
        // content is null".
        var object: [String: McpValue] = [
            "content": content,
            "isError": .bool(result.isError),
        ]
        if json != .null { object["structuredContent"] = json }
        return McpResponse(id: id, result: .object(object))
    }

    private func prettyPrinted(_ value: McpValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    private let decoder = JSONDecoder()

    private func encode(_ response: McpResponse) -> Data? {
        try? JSONEncoder().encode(response)
    }

    /// The process's stdio loop. `readLine` blocks waiting for the next line, which
    /// is correct here: an MCP stdio server is meant to live for the duration of the
    /// client's process and simply has nothing to do between requests. It returns
    /// `nil` at EOF (the client closed stdin, e.g. on its own shutdown), at which
    /// point this loop — and the process — exits cleanly.
    public static func runStdio(app: AppControlling = LiveAppControl()) {
        let server = McpServer(app: app)
        while let line = Swift.readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8), !data.isEmpty else { continue }
            guard let replyData = server.handle(data) else { continue }
            FileHandle.standardOutput.write(replyData)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }
}
