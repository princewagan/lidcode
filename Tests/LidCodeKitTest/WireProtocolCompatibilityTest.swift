import XCTest
@testable import LidCodeKit

/// Amendment 3, review #2 High #2 — the installed `~/.local/bin/lidcode` is a
/// real copy (not a symlink), so an app-side schema change does not
/// automatically reach it. Two defects stacked: (1) `AppRequest.clamshell`
/// gained a non-optional `keepUntilTimer` field, so an old CLI's payload
/// (missing that key) failed to decode entirely; (2) the socket handler's
/// fallback for an undecodable request was `.status` — a silent, misleading
/// "success" that printed a real snapshot while the actual request (e.g.
/// `lidcode lid on --timer 8h`) never happened.
final class WireProtocolCompatibilityTest: XCTestCase {
    // MARK: - Tolerant decode: missing `keepUntilTimer` must still decode

    /// The exact legacy payload shape: `clamshell` with `isOn`/`second`/`mode`
    /// but no `keepUntilTimer` key at all — what an old CLI binary sends.
    func testClamshellRequestDecodesWithoutKeepUntilTimerKey() throws {
        let legacyJSON = #"{"clamshell":{"isOn":true,"second":28800,"mode":"manual"}}"#
        let decoded = try Wire.decode(AppRequest.self, from: Data(legacyJSON.utf8))
        guard case .clamshell(let isOn, let second, let mode, let keepUntilTimer) = decoded else {
            return XCTFail("expected a .clamshell request")
        }
        XCTAssertEqual(isOn, true)
        XCTAssertEqual(second, 28800)
        XCTAssertEqual(mode, .manual)
        XCTAssertNil(keepUntilTimer, "a missing key must decode to nil, not throw")
    }

    /// A current CLI/MCP always sends an explicit value — must still round-trip.
    func testClamshellRequestStillDecodesWithExplicitKeepUntilTimer() throws {
        let json = #"{"clamshell":{"isOn":true,"second":600,"mode":"manual","keepUntilTimer":false}}"#
        let decoded = try Wire.decode(AppRequest.self, from: Data(json.utf8))
        guard case .clamshell(_, _, _, let keepUntilTimer) = decoded else {
            return XCTFail("expected a .clamshell request")
        }
        XCTAssertEqual(keepUntilTimer, false)
    }

    // MARK: - decodeRequestOrFailure

    func testDecodeRequestOrFailureReturnsTheRequestOnValidInput() {
        let json = #"{"status":{}}"#
        switch Wire.decodeRequestOrFailure(from: Data(json.utf8)) {
        case .request(.status): break
        default: XCTFail("expected a decoded .status request")
        }
    }

    /// The actual regression: a genuinely undecodable payload (not just a
    /// missing-optional-field one) must produce an explicit `.failed`
    /// response, never a silent `.status` that masks the failure as success.
    func testDecodeRequestOrFailureReturnsFailedForGarbageInput() {
        let garbage = Data(#"{"notARealRequestCase":{"x":1}}"#.utf8)
        switch Wire.decodeRequestOrFailure(from: garbage) {
        case .failure(.failed): break
        case .failure(let other): XCTFail("expected .failed, got \(other)")
        case .request: XCTFail("garbage input must never decode as a real request")
        }
    }

    func testDecodeRequestOrFailureReturnsFailedForEmptyInput() {
        switch Wire.decodeRequestOrFailure(from: Data()) {
        case .failure(.failed): break
        default: XCTFail("empty input must be an explicit failure, not a default .status")
        }
    }
}
