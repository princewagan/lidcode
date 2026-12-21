import XCTest
@testable import LidCodeKit

extension LidCodeRuntime {
    /// Real arming starts a hold first. Otherwise the first tick turns protection
    /// off and the test depends on a local root helper to turn it back on.
    func armForAutoOffTest(keepUntilTimer: Bool = false) {
        beginHold(second: 3600, mode: .manual)
        setClamshellStateForTest(isArmed: true, isActive: true, keepUntilTimer: keepUntilTimer)
        XCTAssertTrue(isHeldForTest)
    }
}

/// Auto-off-when-done: once closed-lid protection is armed and active, and every
/// tracked session has finished, the setting disarms itself after a grace window —
/// but only when the user explicitly asked for it (`isLidOffWhenDoneOn`), and never
/// for a plain hold with no closed-lid protection involved.
final class AutoOffWhenDoneTest: XCTestCase {
    private var logUrl: URL!

    override func setUp() {
        super.setUp()
        logUrl = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-autooff-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: logUrl)
        super.tearDown()
    }

    private func makeRuntime() -> LidCodeRuntime {
        let runtime = LidCodeRuntime(
            setting: .default,
            log: ActivityLog(url: logUrl),
            helper: HelperClient(path: "/tmp/lidcode-test-\(UUID().uuidString).sock"),
            battery: { BatteryReading(percent: 90, isCharging: true, isOnMain: true) },
            thermal: { ThermalReading(level: .nominal) })
        runtime.disablePersistenceForTest()
        return runtime
    }

    private func runningSession(id: String = "s1") -> AgentSessionSnapshot {
        .init(sessions: [AgentSessionInfo(id: id, agent: "claude", cwd: "/tmp/p", project: "p",
                                          title: "p", titleSource: "cwd-basename", status: .running,
                                          lastEvent: "x", lastSeenAt: Date(), statusChangedAt: Date())])
    }

    private func blockedSession(id: String = "s1") -> AgentSessionSnapshot {
        .init(sessions: [AgentSessionInfo(id: id, agent: "claude", cwd: "/tmp/p", project: "p",
                                          title: "p", titleSource: "cwd-basename", status: .blocked,
                                          lastEvent: "x", lastSeenAt: Date(), statusChangedAt: Date())])
    }

    func testAutoOffDisarmsClamshellAfterGraceWhenAllSessionsFinish() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        XCTAssertTrue(Setting.default.isLidOffWhenDoneOn, "precondition: ships on by default")
        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "still armed while a session is running")

        var alerts: [String] = []
        runtime.onAlert = { alerts.append($0) }

        // All sessions finish — the grace clock starts, but has not elapsed yet.
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "must not disarm before the grace window elapses")

        // Push the grace clock's start far enough into the past that the next tick
        // sees it as elapsed, without a real 90s wait.
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()

        XCTAssertFalse(runtime.snapshot.isClamshellArmed, "auto-off must disarm once the grace window elapses")
        XCTAssertTrue(alerts.contains { $0.contains("All sessions finished") },
                      "the auto-off alert must fire")

        // Review #2, Low: the auto-off disarm alert must also land in the
        // ring, not just fire the live `onAlert` notification above —
        // otherwise `lidcode alerts`/`lidcode_alerts` never list it.
        let recordedAlerts = runtime.recentAlert(limit: 5)
        XCTAssertTrue(recordedAlerts.contains { $0.kind == .lidEnded },
                      "auto-off disarming closed-lid protection must record a .lidEnded alert")
    }

    func testAutoOffDoesNotDisarmDuringGraceWindow() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()

        // Immediately after the first all-finished tick, well inside the grace
        // window — must still be armed.
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "grace window must not fire immediately")
    }

    func testAutoOffNeverEngagesWhenSettingIsOff() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        _ = runtime.updateSetting(SettingPatch(isLidOffWhenDoneOn: false))
        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "auto-off must never engage once the setting has been turned off")
    }

    /// A plain hold (no closed-lid protection armed at all) must never be touched by
    /// this logic.
    func testAutoOffDoesNotFightManualHold() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.beginHold(second: 3600, mode: .manual)
        runtime.setAgentSessionForTest(.empty)
        for _ in 0..<3 { runtime.tickForTest() }
        XCTAssertTrue(runtime.snapshot.isAwakeHeld, "a plain hold with no clamshell armed must be unaffected")
        XCTAssertFalse(runtime.snapshot.isClamshellArmed)
    }

    /// The auto-off disarm notification respects `isLidEndingAlertOn`, same as the
    /// `lidEndingSoon`/`lidEnded` alerts.
    func testAutoOffRespectsLidEndingAlertToggleForItsOwnNotification() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        _ = runtime.updateSetting(SettingPatch(isLidEndingAlertOn: false))
        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()

        var alerts: [String] = []
        runtime.onAlert = { alerts.append($0) }
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()

        XCTAssertFalse(runtime.snapshot.isClamshellArmed, "the disarm itself still happens")
        XCTAssertFalse(alerts.contains { $0.contains("All sessions finished") },
                       "no notification should fire with the toggle off")
    }

    // MARK: - Amendment 2 (review #1, Critical): arm-then-work, leases, blocked
    // sessions, and the "keep until timer" opt-out.

    /// Arming lid mode with nothing running yet, then starting a session a while
    /// later, must never let the grace clock run during the gap before the session
    /// starts — only after a session has actually been seen and then finishes.
    func testArmingWithNoWorkYetDoesNotStartTheGraceClockUntilWorkIsSeen() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(.empty)
        // Several ticks with nothing running yet, long past the grace window if the
        // clock had (incorrectly) started at arm time.
        for _ in 0..<3 { runtime.tickForTest() }
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "must not auto-off before any work has been seen since this arm")

        // Work shows up ("2 minutes later"), then finishes — only now must the real
        // grace window apply.
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed, "grace window must not fire immediately after work ends")
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertFalse(runtime.snapshot.isClamshellArmed, "auto-off fires once real work has finished and the grace window elapses")
    }

    /// A `.blocked` session (Codex/Warp waiting on the user) is real, unfinished work
    /// — it must defer auto-off exactly like a `.running` session.
    func testBlockedSessionDefersAutoOff() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(blockedSession())
        runtime.tickForTest()
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "a session waiting on the user is not 'done' and must defer auto-off")
    }

    /// A live non-process lease (hook lease, `lidcode -- <cmd>`, explicit claim)
    /// defers auto-off even while every tracked session is quiet/demoted.
    func testLiveNonProcessLeaseDefersAutoOff() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        _ = runtime.claim(label: "hook", ttlSecond: 600, key: "hook-key")
        runtime.tickForTest()
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "a live hook lease is real work and must defer auto-off even with a quiet transcript")
    }

    /// An arm with the explicit "keep until timer" opt-out must never auto-off,
    /// regardless of session activity or the grace window.
    func testKeepUntilTimerOptOutNeverAutoOffs() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest(keepUntilTimer: true)
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        runtime.backdateAutoOffSinceForTest(bySecond: LidCodeRuntime.autoOffGraceSecond + 5)
        runtime.tickForTest()
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "an arm that opted out with keep-until-timer must never auto-off")
    }

    /// A session that flaps (briefly drops out and comes back) within the grace
    /// window must not trip auto-off — only a continuous 90s of no work should.
    func testFlappingSessionWithinGraceWindowDoesNotTripAutoOff() {
        let runtime = makeRuntime()
        defer { runtime.shutdown() }

        runtime.armForAutoOffTest()
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        // Briefly empty (grace clock starts)...
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        // ...then work resumes before the grace window elapses, which must reset the
        // clock entirely.
        runtime.setAgentSessionForTest(runningSession())
        runtime.tickForTest()
        runtime.setAgentSessionForTest(.empty)
        runtime.tickForTest()
        // Only ~0s has elapsed since the clock was reset — well under the grace
        // window — so auto-off must not have fired.
        XCTAssertTrue(runtime.snapshot.isClamshellArmed,
                      "a flap within the grace window must reset the clock, not trip auto-off")
    }

    /// Amendment 3, review #2, Medium #3: `start()`'s restore-after-restart
    /// path must restore `isClamshellKeepUntilTimer` alongside
    /// `isClamshellArmed` — exercises the exact code path added in `start()`,
    /// not just the Setting-level round trip (`ClamshellArmedSettingTest`).
    func testStartRestoresKeepUntilTimerOptOutAlongsideArmedIntent() {
        var setting = Setting.default
        setting.isClamshellArmed = true
        setting.isClamshellKeepUntilTimer = true
        setting.activeHoldExpiresAt = Date().addingTimeInterval(3600)

        let runtime = LidCodeRuntime(
            setting: setting,
            log: ActivityLog(url: logUrl),
            helper: HelperClient(path: "/tmp/lidcode-test-\(UUID().uuidString).sock"),
            battery: { BatteryReading(percent: 90, isCharging: true, isOnMain: true) },
            thermal: { ThermalReading(level: .nominal) })
        runtime.disablePersistenceForTest()
        defer { runtime.shutdown() }

        runtime.start()
        // `start()`'s restore logic runs via `queue.async` from inside
        // `start()` itself; `drainForTest()` is a `queue.sync {}`, which —
        // same serial queue, FIFO — only returns once that restore block has
        // already finished. Reading the raw ivars (not `.snapshot`, which is
        // only refreshed by `publish()` — something the restore block itself
        // deliberately does not call) keeps this deterministic rather than
        // depending on the real repeating timer happening to fire first.
        runtime.drainForTest()

        XCTAssertTrue(runtime.isHeldForTest, "a live persisted hold must restore the hold itself")
        XCTAssertTrue(runtime.isClamshellArmedForTest, "a live persisted hold must restore armed intent")
        XCTAssertTrue(runtime.isClamshellKeepUntilTimerForTest,
                      "the keep-until-timer opt-out must be restored alongside armed intent, not lost")
    }
}
