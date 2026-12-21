import XCTest
@testable import LidCodeKit

/// The session-read half of the freeze fix. `AgentSessionReader.readAgentSession` can
/// wedge on real I/O (a locked `warp.sqlite`, a stuck `FileHandle`, a network-mounted
/// `~/.claude/projects`), and that call used to run synchronously on the runtime's
/// serial `queue` with no deadline — one slow disk and every subsequent `queue.sync`
/// (lease claim/renew/release, settings writes) queues up behind it forever. This is
/// the test the plan's DECISIONS section calls out by name: a fake reader that blocks
/// must not stall the tick.
final class BoundedSessionReadTest: XCTestCase {
    private var logUrl: URL!

    override func setUp() {
        super.setUp()
        logUrl = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-boundedread-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: logUrl)
        super.tearDown()
    }

    /// A reader whose `readAgentSession` blocks for `blockSecond` on every call. The
    /// duration is mutable so a later call (after the field is set to 0) can return
    /// immediately, without affecting a call already in flight — `blockSecond` is
    /// captured fresh at the start of each call, under its own lock.
    /// Always-running reader: returns a `.running` session on every call,
    /// optionally blocking first. Used to prove that session data which has been
    /// stale for a while stops counting toward keep-awake (review #3).
    private final class AlwaysRunningReader: AgentSessionReading, @unchecked Sendable {
        private let lock = NSLock()
        private var _blockSecond: TimeInterval
        private var _hasSession: Bool = true

        var blockSecond: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return _blockSecond }
            set { lock.lock(); _blockSecond = newValue; lock.unlock() }
        }

        /// Toggles whether the next read reports a `.running` session or none
        /// at all — lets a test simulate "the reader recovers AND genuinely
        /// shows no work", distinct from "the reader recovers but the old
        /// session carries forward".
        var hasSession: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _hasSession }
            set { lock.lock(); _hasSession = newValue; lock.unlock() }
        }

        init(blockSecond: TimeInterval) { self._blockSecond = blockSecond }

        func readAgentSession(asOf now: Date, isWarpEnabled: Bool) -> AgentSessionSnapshot {
            lock.lock()
            let sleep = _blockSecond
            let hasSession = _hasSession
            lock.unlock()
            if sleep > 0 { Thread.sleep(forTimeInterval: sleep) }
            guard hasSession else { return .empty }
            return .init(sessions: [AgentSessionInfo(
                id: "s1", agent: "claude", cwd: "/tmp/p", project: "p", title: "p",
                titleSource: "cwd-basename", status: .running, lastEvent: "x",
                lastSeenAt: now, statusChangedAt: now)])
        }
    }

    private final class BlockingReader: AgentSessionReading, @unchecked Sendable {
        private let lock = NSLock()
        private var _blockSecond: TimeInterval
        private(set) var callCount = 0

        var blockSecond: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return _blockSecond }
            set { lock.lock(); _blockSecond = newValue; lock.unlock() }
        }

        init(blockSecond: TimeInterval) { self._blockSecond = blockSecond }

        func readAgentSession(asOf now: Date, isWarpEnabled: Bool) -> AgentSessionSnapshot {
            lock.lock()
            callCount += 1
            let sleep = _blockSecond
            lock.unlock()
            if sleep > 0 { Thread.sleep(forTimeInterval: sleep) }
            return .empty
        }
    }

    private func makeRuntime(sessionReader: AgentSessionReading) -> LidCodeRuntime {
        let runtime = LidCodeRuntime(
            setting: .default,
            log: ActivityLog(url: logUrl),
            helper: HelperClient(path: "/tmp/lidcode-test-\(UUID().uuidString).sock"),
            battery: { BatteryReading(percent: 80, isCharging: true, isOnMain: true) },
            thermal: { ThermalReading(level: .nominal) },
            sessionReader: sessionReader)
        runtime.disablePersistenceForTest()
        return runtime
    }

    /// A reader that blocks past `sessionReadTimeoutSecond` must not stall the tick:
    /// `tick()` has to come back within the bound, carrying the prior (empty)
    /// snapshot forward and marking it stale, rather than waiting out the reader's
    /// full sleep.
    func testBlockingReaderDoesNotStallTick() {
        let blocker = BlockingReader(blockSecond: LidCodeRuntime.sessionReadTimeoutSecond + 2)
        let runtime = makeRuntime(sessionReader: blocker)
        defer { runtime.shutdown() }

        let start = Date()
        runtime.tickForTest()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(
            elapsed, LidCodeRuntime.sessionReadTimeoutSecond + 5,
            "a blocked reader must not hold the tick for its own full sleep duration")
        XCTAssertEqual(
            runtime.snapshot.agentSession, .empty,
            "no fresh read landed in time, so the prior (empty) snapshot carries forward")
        XCTAssertTrue(runtime.snapshot.isSessionReadStale)
    }

    /// Once the in-flight read actually lands — even after its own tick already
    /// gave up waiting — the NEXT tick picks up that late result and clears the
    /// staleness flag, rather than discarding it and starting yet another read
    /// (review #3: "a late result is stored under a lock for the next tick").
    func testSessionReadRecoversAfterTimeout() {
        let blocker = BlockingReader(blockSecond: LidCodeRuntime.sessionReadTimeoutSecond + 1)
        let runtime = makeRuntime(sessionReader: blocker)
        defer { runtime.shutdown() }

        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isSessionReadStale)

        // Let the in-flight read actually finish (it keeps running on
        // `fileReaderQueue` past the tick's own bounded wait) and hand its
        // result back to `queue`.
        Thread.sleep(forTimeInterval: LidCodeRuntime.sessionReadTimeoutSecond + 0.5)
        runtime.drainForTest()

        runtime.tickForTest()
        XCTAssertFalse(
            runtime.snapshot.isSessionReadStale,
            "the next tick must pick up the late-arriving result rather than staying stale")
        XCTAssertEqual(runtime.snapshot.agentSession, .empty)
        XCTAssertEqual(blocker.callCount, 1,
                       "the late result must be consumed, not thrown away and re-read")
    }

    /// Review #3's actual defect: the previous version's in-flight guard was only
    /// a doc comment — every tick whose wait timed out started ANOTHER read on
    /// top of the still-running one. A sustained wedge must start at most ONE
    /// read and simply report stale on every tick until it lands, not one read
    /// per tick.
    func testInFlightReadIsNeverDuplicatedAcrossMultipleStalledTicks() {
        let blocker = BlockingReader(blockSecond: 5)
        let runtime = makeRuntime(sessionReader: blocker)
        defer { runtime.shutdown() }

        for _ in 0..<4 { runtime.tickForTest() }

        XCTAssertEqual(blocker.callCount, 1,
                       "a read still in flight must not be duplicated by subsequent ticks")
    }

    /// Review #3: once session data has been stale for longer than
    /// `sessionStaleKeepAwakeThresholdSecond`, its `.running` sessions must stop
    /// counting toward keep-awake — a frozen `.running` snapshot from before a
    /// read wedge must not hold the Mac awake (or auto-arm a new hold) on
    /// nothing but stale data.
    func testStaleSessionDataStopsCountingTowardKeepAwakeAfterThreshold() {
        let reader = AlwaysRunningReader(blockSecond: 0)
        let runtime = makeRuntime(sessionReader: reader)
        defer { runtime.shutdown() }

        // Fresh tick: `agentSession` now holds a real `.running` session.
        runtime.tickForTest()
        XCTAssertFalse(runtime.snapshot.isSessionReadStale)

        // The reader wedges — every subsequent read times out, carrying the
        // existing `.running` agentSession forward while marking it stale.
        reader.blockSecond = LidCodeRuntime.sessionReadTimeoutSecond + 1
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isSessionReadStale)
        XCTAssertEqual(runtime.snapshot.agentSession.activeCount, 1,
                       "the frozen .running session carries forward even though the data is now stale")

        // Still within the trust window: a watched process can still auto-arm
        // on the strength of that (briefly stale) `.running` session.
        runtime.applyScanForTest(["claude"])
        XCTAssertTrue(runtime.snapshot.isAwakeHeld, "briefly stale data must still count toward keep-awake")
        runtime.endHold(reason: .workFinished)  // does not set isUserPaused, unlike .userStopped
        runtime.drainForTest()

        // Push the staleness clock past the 3-minute trust window.
        runtime.backdateSessionStaleSinceForTest(bySecond: LidCodeRuntime.sessionStaleKeepAwakeThresholdSecond + 5)

        runtime.applyScanForTest(["claude"])
        XCTAssertFalse(runtime.snapshot.isAwakeHeld,
                       "session data stale past the trust window must not auto-arm a hold")
    }

    /// Review #2, Medium #4: the actual defect introduced by the review #1
    /// staleness exclusion — a reader wedged on a locked `warp.sqlite` mid-job
    /// made `hasWorkForAutoOff` read `false` (the exact thing the exclusion
    /// was designed to produce for the keep-awake predicate), which the
    /// auto-off-when-done block then misread as "the job finished", started
    /// the 90s grace clock, and disarmed closed-lid protection while the job
    /// was still actually running. The fix: freeze the clock (never start or
    /// advance it, never disarm) while the data is untrustworthy stale.
    func testStaleSessionDataFreezesAutoOffClockRatherThanDisarming() {
        let reader = AlwaysRunningReader(blockSecond: 0)
        let runtime = makeRuntime(sessionReader: reader)
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        // Fresh `.running` session seen while armed — `hasSeenWorkSinceArm`
        // becomes true, same precondition every other auto-off test needs.
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed)

        // The reader wedges.
        reader.blockSecond = LidCodeRuntime.sessionReadTimeoutSecond + 1
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isSessionReadStale)

        // Push staleness past BOTH the 3-minute trust window and the 90s
        // auto-off grace window — if the clock were running (the bug), this
        // is already well past when it would have disarmed.
        runtime.backdateSessionStaleSinceForTest(bySecond: LidCodeRuntime.sessionStaleKeepAwakeThresholdSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "must not disarm while session data is stale — the reader is wedged, not the job finished")

        // Several more ticks while still stale must not accumulate toward a
        // delayed disarm either — the clock stays frozen, not merely slow.
        for _ in 0..<3 { runtime.tickForTest() }
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "repeated stale ticks must not eventually disarm — the clock never started")
    }

    /// The mirror image: once a fresh read lands and genuinely shows no work,
    /// auto-off must still work normally — the freeze is scoped to staleness,
    /// not a general-purpose suppression of auto-off.
    func testAutoOffResumesNormallyOnceStaleDataClears() {
        let reader = AlwaysRunningReader(blockSecond: 0)
        let runtime = makeRuntime(sessionReader: reader)
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed)

        // Go stale, then recover with a real "no work" reading.
        reader.blockSecond = LidCodeRuntime.sessionReadTimeoutSecond + 1
        runtime.tickForTest()
        runtime.backdateSessionStaleSinceForTest(bySecond: LidCodeRuntime.sessionStaleKeepAwakeThresholdSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "still frozen while stale")

        // Let the originally-wedged read actually land (it captured
        // `hasSession == true` before this flag flips, same as any real
        // in-flight read would), then let a fresh, fast, genuinely-empty read
        // follow it.
        reader.hasSession = false
        Thread.sleep(forTimeInterval: LidCodeRuntime.sessionReadTimeoutSecond + 1.5)
        runtime.drainForTest()
        runtime.tickForTest()  // consumes the now-landed (still "running") pending result
        reader.blockSecond = 0  // the NEXT read must be fast, not another wedge
        runtime.tickForTest()  // starts and completes a fresh, fast, empty read
        XCTAssertFalse(runtime.snapshot.isSessionReadStale, "a fresh read clears staleness")
        XCTAssertEqual(runtime.snapshot.agentSession.activeCount, 0)
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "grace window has not elapsed yet")

        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertFalse(runtime.snapshot.isClamshellArmed,
                       "auto-off must still work normally once staleness clears and there is genuinely no work")
    }
}
