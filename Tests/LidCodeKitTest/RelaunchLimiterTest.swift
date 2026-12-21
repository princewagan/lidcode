import XCTest
@testable import LidCodeKit

/// `RelaunchLimiter` caps automatic watchdog relaunches to N/hour, persisted on
/// disk (review #7) so the cap survives the very relaunch it is throttling.
final class RelaunchLimiterTest: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-relaunch-limiter-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    func testAllowsUpToMaxPerHourThenDenies() {
        let limiter = RelaunchLimiter(fileURL: fileURL)
        let now = Date()
        for _ in 0..<RelaunchLimiter.maxPerHour {
            XCTAssertTrue(limiter.tryRecordRelaunch(now: now))
        }
        XCTAssertFalse(limiter.tryRecordRelaunch(now: now), "the 4th relaunch within the hour must be denied")
    }

    func testDeniedAttemptsAreNotRecorded() {
        let limiter = RelaunchLimiter(fileURL: fileURL)
        let now = Date()
        for _ in 0..<RelaunchLimiter.maxPerHour { _ = limiter.tryRecordRelaunch(now: now) }
        _ = limiter.tryRecordRelaunch(now: now)  // denied
        _ = limiter.tryRecordRelaunch(now: now)  // denied again
        XCTAssertEqual(limiter.recentCount(now: now), RelaunchLimiter.maxPerHour,
                       "denied attempts must not themselves count toward the cap")
    }

    func testEntriesOlderThanAnHourDoNotCountTowardTheCap() {
        let limiter = RelaunchLimiter(fileURL: fileURL)
        let now = Date()
        let longAgo = now.addingTimeInterval(-3700)
        for _ in 0..<RelaunchLimiter.maxPerHour { _ = limiter.tryRecordRelaunch(now: longAgo) }
        // All three recorded relaunches are now outside the trailing hour.
        XCTAssertTrue(limiter.tryRecordRelaunch(now: now), "stale entries must not keep the cap engaged")
    }

    func testCapPersistsAcrossSeparateLimiterInstancesAtTheSamePath() {
        let now = Date()
        for _ in 0..<RelaunchLimiter.maxPerHour {
            _ = RelaunchLimiter(fileURL: fileURL).tryRecordRelaunch(now: now)
        }
        // A brand-new instance (simulating a fresh process after a relaunch) must
        // still see the cap — the whole point is that it survives the relaunch.
        XCTAssertFalse(RelaunchLimiter(fileURL: fileURL).tryRecordRelaunch(now: now))
    }
}
