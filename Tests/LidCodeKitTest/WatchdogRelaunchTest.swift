import XCTest
@testable import LidCodeKit

/// The second recovery layer, on top of the bounded readers: if the runtime queue
/// ever wedges on something those bounds did not catch (a future regression, a
/// syscall that genuinely never returns), the watchdog must confirm the stall on
/// three consecutive 15s sweeps (~90s of no completed tick) and fire
/// `onConfirmedStall` exactly once per episode — never before the third sweep, and
/// never again until the runtime recovers and stalls afresh.
final class WatchdogRelaunchTest: XCTestCase {
    private var logUrl: URL!
    /// A scratch path, never the real `~/.lidcode/relaunch-history.json` — these
    /// tests deliberately confirm stalls over and over, and sharing the real cap
    /// file would make test N+1's assertions depend on how many times test N
    /// happened to relaunch (and would pollute the developer's own machine state).
    private var relaunchHistoryUrl: URL!

    override func setUp() {
        super.setUp()
        logUrl = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-watchdog-\(UUID().uuidString).jsonl")
        relaunchHistoryUrl = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-relaunch-history-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: logUrl)
        try? FileManager.default.removeItem(at: relaunchHistoryUrl)
        super.tearDown()
    }

    private func makeRuntime(
        mainScheduler: @escaping (@escaping () -> Void) -> Void = { _ in },
        relaunchLimiter: RelaunchLimiter? = nil
    ) -> LidCodeRuntime {
        let runtime = LidCodeRuntime(
            setting: .default,
            log: ActivityLog(url: logUrl),
            battery: { BatteryReading(percent: 80, isCharging: true, isOnMain: true) },
            thermal: { ThermalReading(level: .nominal) },
            mainScheduler: mainScheduler,
            relaunchLimiter: relaunchLimiter ?? RelaunchLimiter(fileURL: relaunchHistoryUrl))
        runtime.disablePersistenceForTest()
        return runtime
    }

    func testConfirmedStallFiresOnceAfterThreeSweeps() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.tickForTest()
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedCount = 0
        runtime.onConfirmedStall = { confirmedCount += 1 }

        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "first sweep only reports the stall; not yet confirmed")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "second consecutive sweep: still not confirmed")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1, "third consecutive sweep: fires exactly once")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1, "does not keep firing on every subsequent sweep of the same episode")
    }

    /// A tick that lands between sweeps resets the confirmation count — only a
    /// *continuously* stalled queue should ever reach the relaunch threshold.
    func testRecoveredTickResetsTheConfirmationCount() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.tickForTest()
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedCount = 0
        runtime.onConfirmedStall = { confirmedCount += 1 }

        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0)

        // A real tick lands, clearing the stall before the third sweep would have
        // confirmed it.
        runtime.tickForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "recovery before the third sweep must not fire the callback")

        // Stall again from scratch: a fresh episode needs its own three sweeps.
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0)
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1)
    }

    // MARK: - Main-thread heartbeat (Phase 1 amendment, added in Phase 2)
    //
    // The queue-stall watchdog above cannot see "click the menu bar item and nothing
    // opens" — that is the main run loop wedged, not `queue`. These tests inject a
    // `mainScheduler` that never calls back (the production default is
    // `DispatchQueue.main.async`), which simulates a main thread that never answers
    // its heartbeat ping, without needing a real wedged run loop or a real 90s wait.

    func testMainThreadStallFiresOnceAfterThreeSweepsWhenHeartbeatNeverAnswers() {
        // mainScheduler is a no-op: the heartbeat this file posts every sweep never
        // lands, so the backdated stamp below is never overwritten.
        let runtime = makeRuntime(mainScheduler: { _ in })
        defer { runtime.shutdown() }

        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "first sweep only; not yet confirmed")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "second consecutive sweep: still not confirmed")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1, "third consecutive sweep: fires exactly once")
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1, "does not keep firing on every subsequent sweep of the same episode")
    }

    func testMainThreadStallNeverFiresWhenHeartbeatAlwaysAnswers() {
        // The default-shaped scheduler calls back immediately, simulating a healthy
        // main thread — every sweep's ping lands before the next sweep's staleness
        // check runs, so `lastMainBeatAt` never ages past the threshold.
        let runtime = makeRuntime(mainScheduler: { $0() })
        defer { runtime.shutdown() }

        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        for _ in 0..<5 { runtime.checkForStallForTest() }
        XCTAssertEqual(confirmedCount, 0, "a main thread that always answers must never be reported stalled")
    }

    func testMainThreadStallRecoveryResetsTheConfirmationCount() {
        var isMainHung = true
        let runtime = makeRuntime(mainScheduler: { completion in
            if !isMainHung { completion() }
        })
        defer { runtime.shutdown() }

        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0)

        // Main thread "recovers" before the third sweep would have confirmed it.
        isMainHung = false
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0, "recovery before the third sweep must not fire the callback")

        // Stall again from scratch — a fresh episode needs its own three sweeps.
        isMainHung = true
        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 0)
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1)
    }

    /// The safety net: a confirmed queue stall normally relies on a `@MainActor` hop
    /// to run the graceful AppKit restart. If 15s later the tick is STILL stalled —
    /// proof that hop never ran — the no-main-thread-needed path must fire too.
    func testQueueStallEscalatesToMainThreadRelaunchWhenGracefulRestartNeverTookEffect() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.tickForTest()
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedStallCount = 0
        runtime.onConfirmedStall = { confirmedStallCount += 1 }
        var mainThreadRelaunchCount = 0
        runtime.onConfirmedMainThreadStall = { mainThreadRelaunchCount += 1 }

        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedStallCount, 1, "the graceful path fires first, same as before")
        XCTAssertEqual(mainThreadRelaunchCount, 0, "escalation has not been checked yet")

        // The tick is still stalled 15s later (as it would be if the `@MainActor` hop
        // never ran) — the escalation path must force the direct relaunch.
        runtime.performQueueStallEscalationCheckForTest()
        XCTAssertEqual(mainThreadRelaunchCount, 1)
    }

    /// If the graceful restart DID take effect (the tick is ticking again by the time
    /// the escalation check runs), the forced relaunch must not fire — escalating on a
    /// process that already recovered would be a spurious extra relaunch.
    func testQueueStallEscalationDoesNotFireWhenTickHasRecovered() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.tickForTest()
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var mainThreadRelaunchCount = 0
        runtime.onConfirmedMainThreadStall = { mainThreadRelaunchCount += 1 }

        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()

        // The queue recovers before the 15s escalation check runs.
        runtime.tickForTest()
        runtime.performQueueStallEscalationCheckForTest()
        XCTAssertEqual(mainThreadRelaunchCount, 0, "a recovered tick must not trigger the forced relaunch")
    }

    // MARK: - Amendment 2 (review #2, #7): relaunch cap, lid-closed defer.

    /// A persistent, unfixable root cause confirming the stall over and over must
    /// not relaunch more than `RelaunchLimiter.maxPerHour` times inside an hour — it
    /// must log and alert once instead, past the cap.
    func testRelaunchCapStopsFiringPastMaxPerHour() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        var confirmedCount = 0
        runtime.onConfirmedStall = { confirmedCount += 1 }
        var alerts: [String] = []
        runtime.onAlert = { alerts.append($0) }

        func confirmOneStallEpisode() {
            runtime.tickForTest()
            // Let the watchdog observe the recovered tick first, so `isStallReported`
            // and `stallConfirmCount` reset before this episode's own three sweeps —
            // otherwise a prior episode's "already reported" state would suppress
            // the edge-triggered log/count reset this episode needs to fire again.
            runtime.checkForStallForTest()
            runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
            runtime.checkForStallForTest()
            runtime.checkForStallForTest()
            runtime.checkForStallForTest()
        }

        for _ in 0..<RelaunchLimiter.maxPerHour { confirmOneStallEpisode() }
        XCTAssertEqual(confirmedCount, RelaunchLimiter.maxPerHour, "every relaunch up to the cap must fire")

        // One more confirmed episode, past the cap within the same hour.
        confirmOneStallEpisode()
        XCTAssertEqual(confirmedCount, RelaunchLimiter.maxPerHour, "must not relaunch past the cap")
        XCTAssertTrue(alerts.contains { $0.contains("capped") || $0.contains("Automatic relaunch") },
                      "a capped episode must alert once instead of relaunching")
    }

    /// A confirmed main-thread stall while closed-lid protection is active and the
    /// lid is physically closed must defer the relaunch rather than firing it —
    /// relaunching would revert `disablesleep` for the few seconds the restart
    /// takes, sleeping a Mac the user is actively protecting.
    func testMainThreadStallDefersRelaunchWhileClosedLidProtectionIsActive() {
        let runtime = makeRuntime(mainScheduler: { _ in })
        defer { runtime.shutdown() }

        runtime.setClamshellStateForTest(isArmed: true, isActive: true)
        runtime.setPhysicalLidForTest(.closed)

        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        for _ in 0..<5 { runtime.checkForStallForTest() }
        XCTAssertEqual(confirmedCount, 0,
                      "must defer the main-thread relaunch while the lid is closed and protection is active")
    }

    /// Once the lid opens (or protection ends), a previously-deferred main-thread
    /// stall relaunch must fire — the defer re-checks every sweep, it does not
    /// permanently suppress the relaunch.
    func testMainThreadStallFiresOnceDeferConditionClears() {
        let runtime = makeRuntime(mainScheduler: { _ in })
        defer { runtime.shutdown() }

        runtime.setClamshellStateForTest(isArmed: true, isActive: true)
        runtime.setPhysicalLidForTest(.closed)

        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        for _ in 0..<3 { runtime.checkForStallForTest() }
        XCTAssertEqual(confirmedCount, 0, "deferred while the lid is closed")

        // The lid opens — the defer condition clears.
        runtime.setPhysicalLidForTest(.open)
        runtime.checkForStallForTest()
        XCTAssertEqual(confirmedCount, 1, "the deferred relaunch fires once the lid opens")
    }

    /// Review #2, Medium #6: a genuine double stall (runtime queue AND main
    /// thread both wedged at once) must only ever cost ONE relaunch-cap slot
    /// for the one relaunch episode — not two (one for `fireConfirmedStall`'s
    /// `@MainActor` hop, which cannot run while main is wedged, and a second
    /// for the escalation that actually relaunches 15s later).
    func testDoubleStallConsumesOnlyOneRelaunchCapSlot() {
        let limiter = RelaunchLimiter(fileURL: relaunchHistoryUrl)
        let runtime = makeRuntime(mainScheduler: { _ in }, relaunchLimiter: limiter)
        defer { runtime.shutdown() }

        runtime.tickForTest()
        runtime.backdateTickForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)

        var confirmedStallCount = 0
        runtime.onConfirmedStall = { confirmedStallCount += 1 }
        var mainThreadRelaunchCount = 0
        runtime.onConfirmedMainThreadStall = { mainThreadRelaunchCount += 1 }

        // Three sweeps confirm BOTH the queue stall and the main-thread stall
        // in the same episode.
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        runtime.checkForStallForTest()
        XCTAssertGreaterThanOrEqual(confirmedStallCount + mainThreadRelaunchCount, 1,
                                    "at least one relaunch path must have fired")

        // The 15s escalation safety net also fires (the queue is still stalled).
        runtime.performQueueStallEscalationCheckForTest()

        XCTAssertEqual(limiter.recentCount(), 1,
                       "a double stall within one episode must consume exactly one relaunch-cap slot")
    }

    /// `pauseMainThreadWatchdog` (wired around `HelperInstaller`'s synchronous admin
    /// prompt) must suppress a confirmed main-thread stall even though the
    /// heartbeat never answers during the pause, and `resumeMainThreadWatchdog`
    /// must let detection resume immediately.
    func testPauseMainThreadWatchdogSuppressesConfirmationUntilResumed() {
        let runtime = makeRuntime(mainScheduler: { _ in })
        defer { runtime.shutdown() }

        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        var confirmedCount = 0
        runtime.onConfirmedMainThreadStall = { confirmedCount += 1 }

        runtime.pauseMainThreadWatchdog(forSecond: 600)
        for _ in 0..<5 { runtime.checkForStallForTest() }
        XCTAssertEqual(confirmedCount, 0, "a knowingly-blocked main thread must not be confirmed stalled while paused")

        runtime.resumeMainThreadWatchdog()
        runtime.backdateMainBeatForTest(bySecond: LidCodeRuntime.stallAfterSecond + 5)
        for _ in 0..<3 { runtime.checkForStallForTest() }
        XCTAssertEqual(confirmedCount, 1, "detection must resume immediately once the pause ends")
    }
}
