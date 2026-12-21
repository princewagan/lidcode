import Foundation

// MARK: - JSON-RPC 2.0 envelope
//
// Hand-rolled, not a dependency: `lidcode mcp` speaks the same newline-delimited-JSON
// framing `Wire` already uses for the app socket (see `McpServer.runStdio`), so no new
// serialization story is needed for a dozen tools that are one-line forwards to the
// existing `AppRequest`/`AppResponse` protocol.

/// JSON-RPC ids are string OR number OR null. A **notification** (no reply expected)
/// has no `id` key at all, which is distinct from `id: null` — both must round-trip
/// correctly, so `McpRequest.id` is `McpId?` (missing vs. present-but-null) rather than
/// collapsing both into one case. See `McpRequest.init(from:)`.
public enum McpId: Sendable, Equatable {
    case string(String)
    case number(Int)
    case null
}

extension McpId: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Int.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        throw DecodingError.dataCorruptedError(
            in: container, debugDescription: "jsonrpc id must be a string, a number, or null")
    }
}

extension McpId: Encodable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):  try container.encode(value)
        case .number(let value):  try container.encode(value)
        case .null:                try container.encodeNil()
        }
    }
}

/// A minimal untyped-JSON value so a tool's `arguments`/`result` can carry arbitrary
/// shapes without a second JSON library or a giant fixed schema. This solves the same
/// "open-ended JSON" problem `AppRequest`'s `Codable` enum solves for a fixed set of
/// cases — MCP's `params` differ per method, so a value type is used instead.
public indirect enum McpValue: Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([McpValue])
    case object([String: McpValue])
}

extension McpValue: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        // Order matters: a JSON `true`/`false` must not be mistaken for a number, and
        // `JSONDecoder` is strict about cross-type decodes, so trying each shape in turn
        // and keeping the first that succeeds is both correct and the standard
        // "AnyCodable" recipe — no third-party dependency needed for this.
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([McpValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: McpValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
    }
}

extension McpValue: Encodable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value):   try container.encode(value)
        case .null:                try container.encodeNil()
        case .array(let value):  try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// MARK: - Convenience constructors and accessors
//
// Every tool implementation in `McpTools.swift` builds and reads `McpValue` trees
// constantly; these keep that code readable instead of a wall of `.object([...])`
// and `if case` pattern matches.

extension McpValue {
    public init(_ value: String) { self = .string(value) }
    public init(_ value: Int) { self = .number(Double(value)) }
    public init(_ value: Double) { self = .number(value) }
    public init(_ value: Bool) { self = .bool(value) }

    /// `nil` becomes JSON `null` rather than an absent key — useful for building an
    /// object literal where every key should always be present in the result, whether
    /// or not this particular field has a value this time.
    public init(_ value: String?) { self = value.map(McpValue.string) ?? .null }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var intValue: Int? { doubleValue.map { Int($0) } }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [McpValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: McpValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// `nil` both when this is not an object and when the key is absent — callers
    /// never need to unwrap twice to ask "is this argument present".
    public subscript(key: String) -> McpValue? { objectValue?[key] }
}

// MARK: - initialize / tools/list / tools/call shapes

/// One incoming JSON-RPC 2.0 message. `method`-less or malformed lines are rejected
/// by `McpServer.handle` before this type is even reached.
public struct McpRequest: Decodable, Sendable {
    public var jsonrpc: String
    public var id: McpId?
    public var method: String
    public var params: McpValue?

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try container.decodeIfPresent(String.self, forKey: .jsonrpc) ?? "2.0"
        method = try container.decode(String.self, forKey: .method)
        params = try container.decodeIfPresent(McpValue.self, forKey: .params)
        // `decodeIfPresent` on an `Optional<McpId>` would collapse "key absent" and
        // "key present but null" into the same `nil` — exactly the ambiguity a
        // notification (no `id` key) vs. a null-id request must not share. Checked
        // explicitly instead.
        if container.contains(.id) {
            id = container.decodeNilOrNull(McpId.self, forKey: .id)
        } else {
            id = nil
        }
    }
}

extension KeyedDecodingContainer {
    /// Decodes a present key that may legitimately be JSON `null`, returning `.null`
    /// (not Swift `nil`) for that case. Only `McpRequest.id` needs this distinction;
    /// every other optional field in this file is a plain "missing or present" value.
    fileprivate func decodeNilOrNull(_ type: McpId.Type, forKey key: Key) -> McpId? {
        if (try? decodeNil(forKey: key)) == true { return .null }
        return try? decode(McpId.self, forKey: key)
    }
}

/// One outgoing JSON-RPC 2.0 reply. Never both `result` and `error` at once.
public struct McpResponse: Encodable, Sendable {
    public var jsonrpc: String = "2.0"
    public var id: McpId
    public var result: McpValue?
    public var error: McpError?

    public init(id: McpId, result: McpValue? = nil, error: McpError? = nil) {
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct McpError: Encodable, Sendable {
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public static let parseError = McpError(code: -32700, message: "Parse error")
    public static func methodNotFound(_ method: String) -> McpError {
        McpError(code: -32601, message: "Method not found: \(method)")
    }
}
