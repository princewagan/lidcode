import XCTest
@testable import LidCodeKit

/// Pure unit tests against `AlertMonitor` directly — no `LidCodeRuntime` needed, by
/// design, since the monitor is a transition detector over plain inputs.
final class AlertMonitorTest: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var dedupeFileURL: URL!

    override func setUp() {
        super.setUp()
        dedupeFileURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidcode-alert-dedupe-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dedupeFileURL)
        super.tearDown()
    }

    /// Every test constructs its own `AlertMonitor` against a scratch file —
    /// never the real `~/.lidcode/alert-usage-dedupe.json` — since the
    /// persisted de-duplication state (review #8) would otherwise leak between
    /// test runs and pollute the developer's own machine state.
    private func makeMonitor() -> AlertMonitor { AlertMonitor(usageDedupeFileURL: dedupeFileURL) }

    private func session(
        id: String = "s1", status: AgentStatus, title: String = "my-project", isTimedOutFinish: Bool = false
    ) -> AgentSessionInfo {
        AgentSessionInfo(id: id, agent: "claude", cwd: "/tmp/my-project", project: "my-project",
                         title: title, titleSource: "cwd-basename", status: status,
                         lastEvent: "x", lastSeenAt: now, statusChangedAt: now,
                         isTimedOutFinish: isTimedOutFinish)
    }

    private func account(key: String = "a", fiveHour: Double? = nil, sevenDay: Double? = nil,
                          resetsAt: Date? = nil) -> ClaudeAccountUsage {
        ClaudeAccountUsage(key: key, label: key.uppercased(), status: "ok",
                          fiveHour: fiveHour.map { UsageWindow(utilization: $0, resetsAt: resetsAt) },
                          sevenDay: sevenDay.map { UsageWindow(utilization: $0, resetsAt: resetsAt) })
    }

    private func usage(_ accounts: [ClaudeAccountUsage]) -> ClaudeUsage {
        ClaudeUsage(fiveHour: UsageWindow(utilization: 0, resetsAt: nil),
                   sevenDay: UsageWindow(utilization: 0, resetsAt: nil),
                   severity: "normal", fetchedAt: now, isStale: false, accounts: accounts)
    }

    // MARK: - Session transitions

    func testSessionCompletedFiresOnRunningToFinishedOnly() {
        let monitor = makeMonitor()
        // First call seeds `previousStatusBySession` — a session appearing for the
        // first time, already `.finished`, must not fire (there is no "previous
        // running" to transition from).
        XCTAssertTrue(monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                                       usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now).isEmpty)

        // running -> finished: fires.
        var fired = monitor.evaluate(sessions: .init(sessions: [session(status: .finished)]),
                                      usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertEqual(fired.map(\.kind), [.sessionCompleted])

        // finished -> finished (no change): does not fire again.
        fired = monitor.evaluate(sessions: .init(sessions: [session(status: .finished)]),
                                  usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty)

        // blocked -> finished: does NOT count as "completed" (spec: only running -> finished).
        _ = monitor.evaluate(sessions: .init(sessions: [session(status: .blocked)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        fired = monitor.evaluate(sessions: .init(sessions: [session(status: .finished)]),
                                  usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty, "blocked -> finished must not be reported as sessionCompleted")
    }

    /// Review #8: both session readers set `lastEvent = "stop"` — the same
    /// string a real finish uses — on their own 10-minute running timeout
    /// demotion. `isTimedOutFinish` is the only signal that tells that case
    /// apart from a genuine completion, and a session-completed alert must not
    /// fire for it.
    func testSessionCompletedDoesNotFireForATimeoutDemotion() {
        let monitor = makeMonitor()
        _ = monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)

        let fired = monitor.evaluate(
            sessions: .init(sessions: [session(status: .finished, isTimedOutFinish: true)]),
            usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty, "a 10-minute-timeout demotion must not be reported as the agent finishing")
    }

    /// The mirror image: a REAL finish (not a timeout demotion) must still fire
    /// normally — the fix must not just suppress every completion.
    func testSessionCompletedStillFiresForARealFinish() {
        let monitor = makeMonitor()
        _ = monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)

        let fired = monitor.evaluate(
            sessions: .init(sessions: [session(status: .finished, isTimedOutFinish: false)]),
            usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertEqual(fired.map(\.kind), [.sessionCompleted])
    }

    func testSessionWaitingAndErroredFireOnce() {
        let monitor = makeMonitor()
        _ = monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)

        var fired = monitor.evaluate(sessions: .init(sessions: [session(status: .blocked)]),
                                      usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertEqual(fired.map(\.kind), [.sessionWaiting])
        // Still blocked next tick: no repeat.
        fired = monitor.evaluate(sessions: .init(sessions: [session(status: .blocked)]),
                                  usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty)

        fired = monitor.evaluate(sessions: .init(sessions: [session(status: .error)]),
                                  usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertEqual(fired.map(\.kind), [.sessionErrored])
        fired = monitor.evaluate(sessions: .init(sessions: [session(status: .error)]),
                                  usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty)
    }

    /// A session that disappears from `sessions` (pruned upstream) must also
    /// disappear from the monitor's own de-dup map — otherwise it leaks memory over
    /// a long uptime with constant session churn.
    func testAlertMonitorPrunesStaleSessionKeys() {
        let monitor = makeMonitor()
        _ = monitor.evaluate(sessions: .init(sessions: [session(id: "gone", status: .running)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        // The session vanishes entirely (pruned) rather than transitioning.
        _ = monitor.evaluate(sessions: .init(sessions: []), usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        // If it reappears fresh as `.finished`, there is no "previous running" for it
        // any more — it must be treated as new, not as a running->finished transition.
        let fired = monitor.evaluate(sessions: .init(sessions: [session(id: "gone", status: .finished)]),
                                      usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        XCTAssertTrue(fired.isEmpty, "a session that was pruned and reappears must not be treated as still being tracked")
    }

    // MARK: - Usage thresholds

    func testUsageWarningThenCriticalBothFireOnceAcrossRisingUtilization() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(usageWarnPercent: 80, usageCriticalPercent: 95)
        let resetsAt = now.addingTimeInterval(3600)

        var fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 70, resetsAt: resetsAt)]),
                                      expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty, "70% must not fire anything")

        fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 82, resetsAt: resetsAt)]),
                                  expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.usageWarning])

        fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 96, resetsAt: resetsAt)]),
                                  expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.usageCritical])

        fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 97, resetsAt: resetsAt)]),
                                  expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty, "already warned at both levels this window — must not refire")

        // A new reset period (new `resetsAt`) re-arms both thresholds.
        let nextReset = resetsAt.addingTimeInterval(3600)
        fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 96, resetsAt: nextReset)]),
                                  expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.usageCritical], "a rolled-over window re-arms the thresholds")
    }

    func testUsageThresholdsDoNotRefireWithinSameWindow() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(usageWarnPercent: 80, usageCriticalPercent: 95)
        let resetsAt = now.addingTimeInterval(3600)
        _ = monitor.evaluate(sessions: .init(), usage: usage([account(sevenDay: 85, resetsAt: resetsAt)]),
                             expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        let fired = monitor.evaluate(sessions: .init(), usage: usage([account(sevenDay: 88, resetsAt: resetsAt)]),
                                      expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty, "still above warn, same window — must not refire the warn alert")
    }

    /// Review #8, the actual defect: usage first OBSERVED already at/above
    /// critical (not crossed gradually) must not then fire warn separately on
    /// the very next tick — the critical branch has to insert the warn key
    /// too, since critical crossing implies warn's lower threshold was also
    /// crossed.
    func testCriticalFiringAlsoSuppressesASubsequentWarnFiring() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(usageWarnPercent: 80, usageCriticalPercent: 95)
        let resetsAt = now.addingTimeInterval(3600)

        var fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 96, resetsAt: resetsAt)]),
                                      expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.usageCritical], "first seen already above critical fires critical only")

        // Next tick, still above warn (but say briefly below critical): must NOT
        // fire warn, because critical already implied it this window.
        fired = monitor.evaluate(sessions: .init(), usage: usage([account(fiveHour: 90, resetsAt: resetsAt)]),
                                  expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty, "warn must not fire after critical already fired this window")
    }

    /// Review #8: the usage de-duplication state must survive a relaunch — a
    /// brand-new `AlertMonitor` instance pointed at the same file must not
    /// re-fire a warning that already fired before.
    func testUsageDedupeStatePersistsAcrossSeparateMonitorInstances() {
        let setting = AlertMonitor.Setting(usageWarnPercent: 80, usageCriticalPercent: 95)
        let resetsAt = now.addingTimeInterval(3600)

        let first = AlertMonitor(usageDedupeFileURL: dedupeFileURL)
        let fired1 = first.evaluate(sessions: .init(), usage: usage([account(fiveHour: 85, resetsAt: resetsAt)]),
                                    expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertEqual(fired1.map(\.kind), [.usageWarning])

        // A fresh instance — as if the app relaunched — at the SAME file path.
        let second = AlertMonitor(usageDedupeFileURL: dedupeFileURL)
        let fired2 = second.evaluate(sessions: .init(), usage: usage([account(fiveHour: 86, resetsAt: resetsAt)]),
                                     expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        XCTAssertTrue(fired2.isEmpty, "a relaunch must not re-fire a warning that already fired before")
    }

    // MARK: - Lid-ending-soon

    func testLidEndingSoonFiresOnceAtLeadWindowAndResetsWhenExpiresAtClears() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(leadMinutesBeforeLidEnds: 10)
        // A STABLE deadline — in real use `expiresAt` is a fixed `Date` and only
        // `now` advances tick to tick, never the other way around.
        let deadline = now.addingTimeInterval(9 * 60)

        // Far from the deadline: no fire.
        var fired = monitor.evaluate(sessions: .init(), usage: nil,
                                      expiresAt: now.addingTimeInterval(3600), isLidProtectionActive: true, setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty)

        // Inside the lead window: fires once.
        fired = monitor.evaluate(sessions: .init(), usage: nil,
                                  expiresAt: deadline, isLidProtectionActive: true, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.lidEndingSoon])

        // Still the SAME deadline, a little later: does not refire.
        fired = monitor.evaluate(sessions: .init(), usage: nil,
                                  expiresAt: deadline, isLidProtectionActive: true, setting: setting,
                                  now: now.addingTimeInterval(60))
        XCTAssertTrue(fired.isEmpty)

        // `expiresAt` clears (hold ended) — the next armed deadline gets its own warning.
        _ = monitor.evaluate(sessions: .init(), usage: nil, expiresAt: nil, isLidProtectionActive: true, setting: setting, now: now)
        fired = monitor.evaluate(sessions: .init(), usage: nil,
                                  expiresAt: now.addingTimeInterval(5 * 60), isLidProtectionActive: true, setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.lidEndingSoon], "a fresh deadline after a clear re-arms the warning")
    }

    /// Review #8: every ordinary timed hold has a deadline too, so without
    /// gating on `isLidProtectionActive`, "Lid-closed protection ends in N
    /// minutes" fired on a plain hold that never had lid-closed protection
    /// armed at all.
    func testLidEndingSoonNeverFiresWhenLidProtectionIsNotActive() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(leadMinutesBeforeLidEnds: 10)
        let fired = monitor.evaluate(sessions: .init(), usage: nil,
                                      expiresAt: now.addingTimeInterval(9 * 60), isLidProtectionActive: false,
                                      setting: setting, now: now)
        XCTAssertTrue(fired.isEmpty, "a plain hold with no closed-lid protection armed must never warn about lid-ending")
    }

    /// Review #8: the message must say the REAL remaining time, not the
    /// configured lead minutes — a restored hold with only 3 minutes left
    /// must not say "ends in 10 minutes".
    func testLidEndingSoonMessageUsesRealRemainingMinutesNotConfiguredLead() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(leadMinutesBeforeLidEnds: 10)
        let fired = monitor.evaluate(sessions: .init(), usage: nil,
                                      expiresAt: now.addingTimeInterval(3 * 60), isLidProtectionActive: true,
                                      setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.lidEndingSoon])
        XCTAssertTrue(fired.first?.message.contains("3 minute") ?? false,
                     "message must reflect the real ~3 minutes remaining, not the configured 10-minute lead: \(fired.first?.message ?? "")")
    }

    /// Review #8: extending a live hold's deadline (without it ever clearing to
    /// `nil`) must re-arm the warning for the new deadline, rather than staying
    /// "already warned" against a timestamp that no longer describes anything
    /// real.
    func testLidEndingSoonReArmsWhenDeadlineIsExtendedWithoutClearing() {
        let monitor = makeMonitor()
        let setting = AlertMonitor.Setting(leadMinutesBeforeLidEnds: 10)

        var fired = monitor.evaluate(sessions: .init(), usage: nil,
                                      expiresAt: now.addingTimeInterval(5 * 60), isLidProtectionActive: true,
                                      setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.lidEndingSoon])

        // Extended — deadline moves further out, but still inside a NEW lead
        // window relative to the original firing. Never passed through `nil`.
        fired = monitor.evaluate(sessions: .init(), usage: nil,
                                  expiresAt: now.addingTimeInterval(9 * 60), isLidProtectionActive: true,
                                  setting: setting, now: now)
        XCTAssertEqual(fired.map(\.kind), [.lidEndingSoon], "an extended deadline must re-arm the warning")
    }

    func testRecentReturnsMostRecentWithinRingLimit() {
        let monitor = makeMonitor()
        for index in 0..<5 {
            _ = monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                                 usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
            _ = monitor.evaluate(sessions: .init(sessions: [session(status: index % 2 == 0 ? .finished : .running)]),
                                 usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        }
        XCTAssertFalse(monitor.recent(limit: 2).isEmpty)
        XCTAssertLessThanOrEqual(monitor.recent(limit: 2).count, 2)
    }

    /// Review #9: every tool/CLI description documents "most recent first",
    /// but the previous implementation returned the ring's natural (oldest
    /// first) order.
    func testRecentReturnsMostRecentEventFirst() {
        let monitor = makeMonitor()
        // Three distinct, separately-timed usage-critical events across three
        // different accounts, so the ring holds three ordered, distinguishable
        // entries.
        let setting = AlertMonitor.Setting(usageWarnPercent: 80, usageCriticalPercent: 95)
        for key in ["a", "b", "c"] {
            _ = monitor.evaluate(sessions: .init(), usage: usage([account(key: key, fiveHour: 96, resetsAt: now)]),
                                 expiresAt: nil, isLidProtectionActive: false, setting: setting, now: now)
        }
        let recent = monitor.recent(limit: 3)
        XCTAssertEqual(recent.map(\.message).first?.contains("C"), true,
                      "the most recently fired alert (account C) must be first")
        XCTAssertEqual(recent.map(\.message).last?.contains("A"), true,
                      "the earliest of the three must be last")
    }

    /// Review #2, Low: `.lidEnded` was declared on `AlertEvent.Kind` but
    /// nothing ever constructed one — `record(_:)` is what `LidCodeRuntime`
    /// uses (from `stopLocked` and the auto-off-when-done block, neither of
    /// which goes through `evaluate()`) to make that event show up in
    /// `recent(limit:)` at all.
    func testRecordAddsAnEventDirectlyToTheRingMostRecentFirst() {
        let monitor = makeMonitor()
        _ = monitor.evaluate(sessions: .init(sessions: [session(status: .running)]),
                             usage: nil, expiresAt: nil, isLidProtectionActive: false, setting: .init(), now: now)
        monitor.record(AlertEvent(kind: .lidEnded, message: "Lid-closed protection has ended"))
        let recent = monitor.recent(limit: 5)
        XCTAssertEqual(recent.first?.kind, .lidEnded)
        XCTAssertEqual(recent.first?.message, "Lid-closed protection has ended")
    }
}
