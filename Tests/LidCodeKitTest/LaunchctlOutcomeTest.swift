import XCTest
@testable import LidCodeKit

/// Amendment 3, review #2 Critical #1 — the actual bug: `AppRelaunchAgent`
/// treated `ShellCommand.run(...) != nil` as "the launchctl call succeeded",
/// but `run` returns non-nil stdout even for a command that ran and FAILED.
/// `launchctl kickstart` against an unloaded job exits 113 with empty stdout,
/// which is still `!= nil` — so the hand-off "succeeded" against a job that
/// did not exist, and every launch exited into nothing: zero copies forever.
///
/// `LaunchctlOutcome` is the extracted, pure decision logic — this is the
/// regression coverage for the actual bug class, independent of any real
/// `launchctl`, LaunchAgent, or `AppRelaunchAgent` (which lives in
/// `LidCodeApp` and has no test target).
final class LaunchctlOutcomeTest: XCTestCase {
    // MARK: - confirmedPid (kickstart -p)

    func testConfirmedPidParsesAPlainPidOnSuccess() {
        XCTAssertEqual(LaunchctlOutcome.confirmedPid(exitStatus: 0, stdout: "12345\n"), 12345)
    }

    /// The exact defect this type exists to prevent: a non-zero exit status
    /// (e.g. 113, "No such process" for an unloaded job) must never be
    /// treated as a confirmed PID, regardless of what landed on stdout.
    func testConfirmedPidReturnsNilOnNonZeroExitEvenWithPidLookingOutput() {
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: 113, stdout: "12345\n"),
                    "a failed launchctl call must never be mistaken for a confirmed PID")
    }

    func testConfirmedPidReturnsNilOnTimeout() {
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: nil, stdout: nil))
    }

    func testConfirmedPidReturnsNilOnEmptyOrGarbageStdout() {
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: 0, stdout: ""))
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: 0, stdout: "not a pid"))
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: 0, stdout: "0"))
        XCTAssertNil(LaunchctlOutcome.confirmedPid(exitStatus: 0, stdout: "-5"))
    }

    // MARK: - bootstrapSucceeded

    func testBootstrapSucceededOnlyOnZeroExit() {
        XCTAssertTrue(LaunchctlOutcome.bootstrapSucceeded(exitStatus: 0))
        XCTAssertFalse(LaunchctlOutcome.bootstrapSucceeded(exitStatus: 1))
        XCTAssertFalse(LaunchctlOutcome.bootstrapSucceeded(exitStatus: 113))
        XCTAssertFalse(LaunchctlOutcome.bootstrapSucceeded(exitStatus: nil), "a timeout must not read as success")
    }
}
