import XCTest
@testable import LidCodeKit

/// `SingleInstanceLock` replaces an `NSRunningApplication` enumeration (a read
/// that two near-simultaneous launches can both pass) with a kernel-arbitrated
/// `flock(2)` decision (review #6).
final class SingleInstanceLockTest: XCTestCase {
    private var path: String!

    override func setUp() {
        super.setUp()
        path = NSTemporaryDirectory() + "lidcode-instance-lock-\(UUID().uuidString).lock"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: path)
        super.tearDown()
    }

    func testFirstAcquirerSucceedsAndSecondIsRefused() {
        let first = SingleInstanceLock(path: path)
        XCTAssertTrue(first.acquire(retryForSecond: 0.1), "the first instance must acquire the lock")

        let second = SingleInstanceLock(path: path)
        XCTAssertFalse(second.acquire(retryForSecond: 0.3),
                       "a second instance must be refused while the first still holds the lock")
    }

    func testSecondAcquirerSucceedsAfterTheFirstReleases() {
        let first = SingleInstanceLock(path: path)
        XCTAssertTrue(first.acquire(retryForSecond: 0.1))

        let second = SingleInstanceLock(path: path)
        // Release the first lock slightly after the second starts retrying, to
        // exercise the retry-not-single-shot behavior the handoff case depends on.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { first.release() }
        XCTAssertTrue(second.acquire(retryForSecond: 1.0),
                      "a retrying acquirer must succeed once the holder releases, not just on its first attempt")
    }

    func testReleaseIsIdempotentAndSafeWithoutAPriorAcquire() {
        let lock = SingleInstanceLock(path: path)
        lock.release()  // never acquired — must not crash
        XCTAssertTrue(lock.acquire(retryForSecond: 0.1))
        lock.release()
        lock.release()  // double release — must not crash
    }
}
