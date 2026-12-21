import XCTest
@testable import LidCodeKit

final class AIUsageCollectorTest: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// `collectBounded`'s in-flight guard (review #2, Low) is process-wide
    /// static state by necessity — it exists specifically to survive across
    /// separate calls. Several tests in this file deliberately leave an
    /// operation outliving its own bounded wait (that is what they are
    /// testing), which would otherwise leak `isOperationInFlight == true`
    /// into whichever test happens to run next. Resetting before every test
    /// makes each one independent of execution order.
    override func setUp() {
        super.setUp()
        AIUsageCollector.resetInFlightGuardForTest()
    }

    func testEmptyDefaultLoginFindsSingleAuthenticatedCustomAccount() {
        let profile = AIProfile(id: "default-claude", provider: .claude, name: "Claude")
        let result = AIUsageCollector.resolveClaudeCredential(profile, activeDirectory: nil,
            customDirectories: ["/tmp/work", "/tmp/unused"]) { candidate in
                ["claudeAiOauth": ["accessToken": candidate.directory == "/tmp/work" ? "fixture" : ""]]
            }
        XCTAssertEqual(result.0.directory, "/tmp/work")
        XCTAssertEqual(result.0.id, profile.id)
    }

    func testAmbiguousAccountsRequireActiveAccountAndExplicitProfilesNeverSwitch() {
        let profile = AIProfile(provider: .claude, name: "Claude")
        let read: (AIProfile) -> [String: Any]? = { candidate in
            ["claudeAiOauth": ["accessToken": candidate.directory.isEmpty ? "" : "fixture"]]
        }
        let ambiguous = AIUsageCollector.resolveClaudeCredential(profile, activeDirectory: nil,
            customDirectories: ["/tmp/a", "/tmp/b"], read: read)
        XCTAssertEqual(ambiguous.0.directory, "")
        let active = AIUsageCollector.resolveClaudeCredential(profile, activeDirectory: "/tmp/b",
            customDirectories: ["/tmp/a", "/tmp/b"], read: read)
        XCTAssertEqual(active.0.directory, "/tmp/b")
        let explicit = AIProfile(provider: .claude, name: "Work", directory: "/tmp/work")
        let unchanged = AIUsageCollector.resolveClaudeCredential(explicit, activeDirectory: "/tmp/b",
            customDirectories: ["/tmp/b"]) { _ in nil }
        XCTAssertEqual(unchanged.0, explicit)
    }

    func testClaudeMissingWindowDoesNotBecomeZeroUsage() throws {
        let profile = AIProfile(provider: .claude, name: "Work")
        let data = Data(#"{"five_hour":{"utilization":37,"resets_at":"2027-01-15T12:00:00Z"},"seven_day":null}"#.utf8)
        let account = try XCTUnwrap(AIUsageCollector.parseClaude(data, profile: profile, now: now))
        XCTAssertEqual(account.fiveHour?.utilization, 37)
        XCTAssertNil(account.sevenDay)
        XCTAssertEqual(account.key, profile.id)
        XCTAssertNil(AIUsageCollector.parseClaude(Data("{}".utf8), profile: profile))
    }

    func testCodexTailSkipsPartialRecordAndRetainsOriginalAge() throws {
        let profile = AIProfile(provider: .codex, name: "Personal")
        let data = Data("""
        partial head
        {"timestamp":"2027-01-01T00:00:00Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":120,"resets_at":1800001000},"secondary":{"used_percent":23,"resets_at":1800100000}}}}
        {"payload":
        """.utf8)
        let account = try XCTUnwrap(AIUsageCollector.parseCodexTail(data, profile: profile, fallbackDate: now, now: now))
        XCTAssertEqual(account.fiveHour?.utilization, 100)
        XCTAssertEqual(account.sevenDay?.utilization, 23)
        XCTAssertEqual(account.asOf, ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z"))
        XCTAssertTrue(account.isCarried)
        XCTAssertEqual(account.provider, "codex")
    }

    func testCodexUnknownAndMalformedEventsDoNotCreateReadings() {
        let profile = AIProfile(provider: .codex, name: "Codex")
        for value in ["broken", #"{"payload":{"type":"token_count","rate_limits":{"primary":{}}}}"#, #"{"payload":{"type":"other","rate_limits":{"primary":{"used_percent":12}}}}"#] {
            XCTAssertNil(AIUsageCollector.parseCodexTail(Data(value.utf8), profile: profile, fallbackDate: now))
        }
    }

    func testNativeSnapshotRoundTripsThroughRuntimeReaderWithoutCredentials() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let account = ClaudeAccountUsage(key: "work", label: "Work", provider: "codex", status: "ok",
                                        fiveHour: UsageWindow(utilization: 21, resetsAt: now.addingTimeInterval(3600)),
                                        asOf: now.addingTimeInterval(-2000), isCarried: true)
        let usage = ClaudeUsage(fiveHour: account.fiveHour!, sevenDay: UsageWindow(utilization: 0, resetsAt: nil),
                                severity: "normal", fetchedAt: now, isStale: false, accounts: [account])
        try AIUsageCollector.write(usage, to: url)
        let data = try Data(contentsOf: url)
        let parsed = try XCTUnwrap(ClaudeUsageReader.parse(data, asOf: now))
        XCTAssertEqual(parsed.accounts.first?.fiveHour?.utilization, 21)
        XCTAssertNil(parsed.accounts.first?.sevenDay)
        XCTAssertEqual(parsed.accounts.first?.asOf, account.asOf)
        XCTAssertTrue(parsed.accounts.first?.isCarried == true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["fetched_at", "accounts", "five_hour", "seven_day", "severity"])
        let serialized = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(serialized.contains("accessToken"))
        XCTAssertFalse(serialized.contains("refreshToken"))
    }

    func testDisabledAndEmptyProfilesDoNotReadOrReappear() async {
        let disabled = AIProfile(provider: .claude, name: "Disabled", isEnabled: false)
        let usage = await AIUsageCollector.collect([disabled], previous: nil, now: now)
        XCTAssertTrue(usage.accounts.isEmpty)
    }

    // MARK: - collectBounded (Phase 1: the stuck isRefreshingUsage flag fix)

    /// A pass that does not finish inside the deadline must be treated exactly like
    /// a failed pass — `nil` — rather than hanging whatever flag the caller uses to
    /// track "a refresh is in flight". This is the fake-slow-operation seam: a real
    /// Codex session directory large enough to genuinely hang `FileHandle` reads is
    /// not reproducible in a unit test, but the race itself (operation vs. deadline)
    /// is, and that race is the entire fix.
    func testCollectBoundedReturnsNilWhenOperationExceedsDeadline() async {
        let result = await AIUsageCollector.collectBounded(timeoutSecond: 0) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return ClaudeUsage(fiveHour: UsageWindow(utilization: 1, resetsAt: nil),
                               sevenDay: UsageWindow(utilization: 1, resetsAt: nil),
                               severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }
        XCTAssertNil(result)
    }

    /// An operation that finishes comfortably inside the deadline is returned as-is.
    func testCollectBoundedReturnsResultWhenOperationFinishesInTime() async {
        let expected = ClaudeUsage(fiveHour: UsageWindow(utilization: 5, resetsAt: nil),
                                   sevenDay: UsageWindow(utilization: 5, resetsAt: nil),
                                   severity: "normal", fetchedAt: now, isStale: false, accounts: [])
        let result = await AIUsageCollector.collectBounded(timeoutSecond: 5) { expected }
        XCTAssertEqual(result?.fetchedAt, now)
    }

    /// The production entry point (`collect` wrapped in the same race) behaves
    /// identically for the ordinary, fast-returning case — profiles that are all
    /// disabled resolve in well under any reasonable deadline.
    func testCollectBoundedProductionEntryPointReturnsFastEmptyResult() async {
        let disabled = AIProfile(provider: .claude, name: "Disabled", isEnabled: false)
        let result = await AIUsageCollector.collectBounded([disabled], previous: nil, timeoutSecond: 5, now: now)
        XCTAssertEqual(result?.accounts.isEmpty, true)
    }

    /// Review #4, the actual defect: `withTaskGroup` awaits every remaining
    /// child task when its closure's scope exits, and `cancelAll()` does not
    /// make a synchronous, non-cooperating call (a blocking `Thread.sleep`,
    /// standing in for Codex's real unbounded `FileHandle` reads) return any
    /// sooner — so the previous implementation's `await withTaskGroup { ... }`
    /// call itself did not return until the blocking operation finished, even
    /// though the timeout had already "won" the race internally. The earlier
    /// test above only used `Task.sleep`, which IS cooperative and therefore
    /// never exercised this at all. This test is the one that would have
    /// caught it: the overall call must return promptly once the timeout
    /// fires, never waiting out the blocking operation's full duration.
    func testCollectBoundedDoesNotWaitOutABlockingNonCooperatingOperation() async {
        let start = Date()
        let result = await AIUsageCollector.collectBounded(timeoutSecond: 0) {
            Thread.sleep(forTimeInterval: 3)  // simulates a blocking FileHandle read
            return ClaudeUsage(fiveHour: UsageWindow(utilization: 1, resetsAt: nil),
                               sevenDay: UsageWindow(utilization: 1, resetsAt: nil),
                               severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 1.0,
                          "must return once the timeout fires, not after the blocking operation's full 3s")
        // The 3s `Thread.sleep` above is still orphaned and running in the
        // background at this point (that is the entire point of the test) —
        // wait it out and reset the in-flight guard so it cannot leak into a
        // later, unrelated test in this same process.
        try? await Task.sleep(nanoseconds: 3_200_000_000)
        AIUsageCollector.resetInFlightGuardForTest()
    }

    // MARK: - In-flight guard (Amendment 3, review #2, Low)
    //
    // The 20s/0s bound only ever protected the CALLER's "is a refresh in
    // flight" flag. It never stopped the real, non-cooperating work
    // underneath from being started again, on top of a copy that is still
    // running, on every retry during a sustained hang — each retry stranded
    // one more cooperative-thread-pool thread. The in-flight guard is what
    // actually stops a second real operation from starting at all while a
    // first one (whose own bounded wait may have already given up) is still
    // physically running.

    func testSecondCallIsSkippedWhileAFirstOperationIsStillPhysicallyRunning() async {
        AIUsageCollector.resetInFlightGuardForTest()
        defer { AIUsageCollector.resetInFlightGuardForTest() }

        let firstStarted = XCTestExpectation(description: "first operation started")
        let releaseFirst = Lock()

        async let first: ClaudeUsage? = AIUsageCollector.collectBounded(timeoutSecond: 10) {
            firstStarted.fulfill()
            while !releaseFirst.isReleased { Thread.sleep(forTimeInterval: 0.02) }
            return ClaudeUsage(fiveHour: UsageWindow(utilization: 1, resetsAt: nil),
                               sevenDay: UsageWindow(utilization: 1, resetsAt: nil),
                               severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }

        await fulfillment(of: [firstStarted], timeout: 2.0)

        // A second call, while the first is still physically running, must be
        // skipped entirely — not start a second real operation.
        var secondOperationRan = false
        let second = await AIUsageCollector.collectBounded(timeoutSecond: 10) {
            secondOperationRan = true
            return ClaudeUsage(fiveHour: UsageWindow(utilization: 2, resetsAt: nil),
                               sevenDay: UsageWindow(utilization: 2, resetsAt: nil),
                               severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }
        XCTAssertNil(second, "a call arriving while a previous real operation is in flight must be skipped")
        XCTAssertFalse(secondOperationRan, "the second call's operation must never even start")

        releaseFirst.release()
        let firstResult = await first
        XCTAssertNotNil(firstResult, "the first, legitimate operation must still complete normally")
    }

    /// Once the first operation finishes, the guard must clear — a later
    /// call must not be permanently locked out.
    func testGuardClearsOnceTheFirstOperationFinishes() async {
        AIUsageCollector.resetInFlightGuardForTest()
        defer { AIUsageCollector.resetInFlightGuardForTest() }

        _ = await AIUsageCollector.collectBounded(timeoutSecond: 5) {
            ClaudeUsage(fiveHour: UsageWindow(utilization: 1, resetsAt: nil),
                       sevenDay: UsageWindow(utilization: 1, resetsAt: nil),
                       severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }

        let result = await AIUsageCollector.collectBounded(timeoutSecond: 5) {
            ClaudeUsage(fiveHour: UsageWindow(utilization: 2, resetsAt: nil),
                       sevenDay: UsageWindow(utilization: 2, resetsAt: nil),
                       severity: "normal", fetchedAt: self.now, isStale: false, accounts: [])
        }
        XCTAssertNotNil(result, "the guard must clear once the first operation finishes, not stay locked")
    }
}

/// A tiny thread-safe flag, used only to coordinate the in-flight-guard test
/// above without a real hang.
private final class Lock: @unchecked Sendable {
    private let lock = NSLock()
    private var _isReleased = false
    var isReleased: Bool { lock.lock(); defer { lock.unlock() }; return _isReleased }
    func release() { lock.lock(); _isReleased = true; lock.unlock() }
}
