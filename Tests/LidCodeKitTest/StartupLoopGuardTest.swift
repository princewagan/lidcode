import XCTest
@testable import LidCodeKit

/// Amendment 3, review #2, Low — `KeepAlive.SuccessfulExit: false` has no
/// concept of "this keeps crashing before it ever becomes healthy"; left
/// alone, launchd retries every `ThrottleInterval` (10s) forever.
/// `StartupLoopGuard` is the persisted (survives the very relaunches it is
/// counting), testable decision logic behind the crash-loop break.
final class StartupLoopGuardTest: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-startup-loop-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    func testDoesNotFlagACrashLoopBelowTheThreshold() {
        let guardian = StartupLoopGuard(fileURL: fileURL)
        let now = Date()
        for _ in 0..<StartupLoopGuard.maxLaunchesPerWindow {
            XCTAssertFalse(guardian.recordLaunchAndCheckForCrashLoop(now: now))
        }
    }

    func testFlagsACrashLoopPastTheThreshold() {
        let guardian = StartupLoopGuard(fileURL: fileURL)
        let now = Date()
        var flagged = false
        for _ in 0..<(StartupLoopGuard.maxLaunchesPerWindow + 1) {
            flagged = guardian.recordLaunchAndCheckForCrashLoop(now: now)
        }
        XCTAssertTrue(flagged, "more launches than the per-window cap must be flagged as a crash loop")
    }

    func testLaunchesOutsideTheWindowDoNotCountTowardTheThreshold() {
        let guardian = StartupLoopGuard(fileURL: fileURL)
        let longAgo = Date().addingTimeInterval(-(StartupLoopGuard.windowSecond + 60))
        for _ in 0..<(StartupLoopGuard.maxLaunchesPerWindow + 1) {
            _ = guardian.recordLaunchAndCheckForCrashLoop(now: longAgo)
        }
        // A fresh launch now, long after that old burst, must not inherit it.
        XCTAssertFalse(guardian.recordLaunchAndCheckForCrashLoop(now: Date()))
    }

    /// The actual break-the-loop contract: a launch that reaches
    /// `markHealthy()` clears the history, so a later, unrelated single
    /// crash does not inherit count from runs that were actually fine.
    func testMarkHealthyClearsTheHistorySoALaterCrashStartsFresh() {
        let guardian = StartupLoopGuard(fileURL: fileURL)
        let now = Date()
        for _ in 0..<StartupLoopGuard.maxLaunchesPerWindow {
            _ = guardian.recordLaunchAndCheckForCrashLoop(now: now)
        }
        guardian.markHealthy()
        XCTAssertFalse(guardian.recordLaunchAndCheckForCrashLoop(now: now),
                       "a healthy run must reset the count, not let it carry toward a later unrelated crash")
    }

    /// Persists across separate instances at the same path — the whole point
    /// is surviving the very relaunch it is counting.
    func testHistoryPersistsAcrossSeparateGuardInstances() {
        let now = Date()
        for _ in 0..<StartupLoopGuard.maxLaunchesPerWindow {
            _ = StartupLoopGuard(fileURL: fileURL).recordLaunchAndCheckForCrashLoop(now: now)
        }
        XCTAssertTrue(StartupLoopGuard(fileURL: fileURL).recordLaunchAndCheckForCrashLoop(now: now),
                     "a fresh instance at the same path must see the prior launches")
    }
}
