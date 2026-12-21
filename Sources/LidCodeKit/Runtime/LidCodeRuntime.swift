import Foundation

/// The brain. Owns every piece of hold state and is the only thing allowed to decide
/// that the Mac may sleep again.
///
/// Shape of the loop, once every `tickIntervalSecond`:
///   read battery + thermal → ask the governor → apply the verdict → check the timer
///   → in smart mode, check whether every lease has been gone long enough to release.
///
/// `@unchecked Sendable` states the invariant the whole class already runs on and
/// that `AppModel` already depends on with its `nonisolated` handle: every mutable
/// field is touched only from `queue`, and the two callbacks are set once at init
/// before `start()`. The health sweep is the first path that makes the compiler ask
/// — it awaits an actor and comes back on a different thread — but the rule it has
/// to obey is the same one every other path here obeys.
///
/// # Why nothing the main thread calls touches `queue`
///
/// Every read the UI performs used to be `queue.sync`, and `setClamshell` did blocking
/// socket I/O to a root daemon *inside* one. That is the freeze users reported: the
/// menu bar icon stays drawn but stops responding. The mechanism is not subtle — if
/// anything ever blocks this serial queue, the very next `queue.sync` from the main
/// thread never returns, and AppKit has no way to draw a menu for a thread that is
/// parked in `dispatch_sync`.
///
/// The structural answer is the lock-guarded cache below. `snapshot`, `currentSetting`,
/// `currentPattern`, `activeLease` and `currentHealth` are reads of a mirror that the
/// queue refreshes on every `publish()`. They are O(1), they take an uncontended lock
/// held for a handful of instructions, and they *cannot* wait on the runtime queue —
/// so a wedged queue now costs stale data instead of a dead app.
///
/// Timeouts (see `ShellCommand` and `UnixSocket`) are the second half of the same fix.
/// They stop the queue wedging in the first place; the cache stops a wedge being fatal.
/// Neither is sufficient alone: a deadline only shortens a hang, and a cache of a queue
/// that never runs again is just a frozen picture — which is what `isStalled` exists to
/// say out loud.
///
/// The rules for anything added here:
///
/// - Public API the **main thread** can reach: lock read, or `queue.async`. Never
///   `queue.sync`, and never blocking I/O on the caller's thread.
/// - Public API only the **CLI socket handler** reaches (`claim`/`renew`/`release`/
///   `healthNow`): `queue.sync` is allowed, because that handler runs on its own
///   per-connection queue and blocking it delays one command rather than the UI.
/// - Anything already running **on** the queue must never call a `queue.sync` API.
///   `dispatch_sync` onto the serial queue you are already on is an instant, permanent
///   deadlock with no diagnostic. The two escape hatches are `onChange`, which is
///   dispatched to the main queue, and `onAlert`, which is invoked synchronously — so
///   an `onAlert` handler must not call back into a blocking runtime API.
public final class LidCodeRuntime: @unchecked Sendable {
    public static let tickIntervalSecond = 5
    /// Health is checked far less often than state is published: the local half is
    /// cheap but spawns `pmset`, and the remote half puts packets on the wire. Every
    /// six ticks is frequent enough to catch a dropped network inside half a minute.
    public static let healthEveryTick = 6

    /// A tick this far behind schedule means the runtime queue is wedged, not busy.
    /// Twelve times the tick interval — comfortably past any legitimate stall, including
    /// a machine coming back from sleep.
    public static let stallAfterSecond: TimeInterval = 60

    private let queue = DispatchQueue(label: "com.lidcode.runtime")
    private var timer: DispatchSourceTimer?

    /// Deliberately a *different* queue from `queue`. A watchdog that runs on the thing
    /// it is watching reports nothing at exactly the moment it matters.
    private let watchdogQueue = DispatchQueue(label: "com.lidcode.runtime.watchdog")
    private var watchdogTimer: DispatchSourceTimer?
    /// Watchdog-owned, so a stall is announced once rather than every 15 seconds.
    private var isStallReported = false
    /// How many consecutive 15s watchdog sweeps have found the runtime stalled.
    /// Reset to 0 the moment a sweep finds it not stalled. `onConfirmedStall` fires
    /// once per episode, at the third consecutive stalled sweep.
    private var stallConfirmCount = 0
    /// Set once per queue-stall episode, right after `onConfirmedStall` fires, so the
    /// 15s-later safety-net check (`scheduleQueueStallEscalation`) is only ever
    /// scheduled once per episode rather than once per sweep.
    private var queueStallEscalationScheduled = false
    /// Set once a main-thread-stall relaunch has actually been attempted for the
    /// current episode, so a lid-closed deferral (which re-checks every sweep) does
    /// not fire the callback more than once once the defer condition finally clears.
    private var isMainStallFired = false
    /// Set once the "main-thread relaunch deferred: lid-closed protection is
    /// active" log line has run for the current deferral episode, so a sweep
    /// every 15s does not flood the 200-entry activity log overnight with the
    /// same line (review #2, Low).
    private var hasLoggedMainThreadDeferThisEpisode = false
    /// True once a `RelaunchLimiter` slot has already been recorded for the
    /// CURRENT stall episode — reset only once both the queue and the main
    /// thread have recovered. Review #2, Medium #6: a genuine double stall
    /// (runtime queue AND main thread both wedged at once) used to consume
    /// TWO slots for what is really one relaunch episode — `fireConfirmedStall`
    /// records one for its (silently useless, since main cannot run the
    /// `@MainActor` hop) attempt, then 15s later
    /// `performQueueStallEscalationCheck` records a SECOND one for the
    /// relaunch that actually runs. A second genuine stall within the same
    /// hour was then denied by the cap while the first one was still wedged.
    /// `fireConfirmedStall`/`fireConfirmedMainThreadStall` now share this one
    /// flag, so only the first of them to run for a given episode consumes
    /// the limiter's slot.
    private var hasConsumedRelaunchSlotThisEpisode = false
    /// Caps automatic relaunches to `RelaunchLimiter.maxPerHour` so a persistent,
    /// unfixable root cause cannot relaunch the app every ~90s forever. Injectable so
    /// a test can point it at a scratch file instead of the real `~/.lidcode`.
    private let relaunchLimiter: RelaunchLimiter
    /// So the "relaunch capped" log line and notification fire once per capped
    /// episode rather than on every watchdog sweep while still capped.
    private var isRelaunchCappedReported = false

    /// When the main thread last answered a watchdog heartbeat. Written only from the
    /// main thread (inside `recordMainBeat`, scheduled via `mainScheduler`); read only
    /// from `watchdogQueue`. The lock is what makes that cross-thread read/write safe —
    /// the same reason `cacheLock` exists for `cachedTickAt`.
    private let mainBeatLock = NSLock()
    private var lastMainBeatAt: Date?
    /// The same heartbeat timestamp as `lastMainBeatAt`, in `ProcessInfo.systemUptime`
    /// terms rather than wall-clock `Date`. `systemUptime` does not advance while the
    /// machine is asleep, so a sleep that spans several watchdog sweeps cannot read as
    /// "the main thread didn't answer for 90s" the way a `Date`-based age would
    /// (review #7). This is the value the stall-confirmation math actually uses;
    /// `lastMainBeatAt` is kept only for log-line readability.
    private var lastMainBeatUptime: TimeInterval?
    /// While non-nil and in the future (in `systemUptime` terms), the main-thread
    /// watchdog is told to treat the main thread as healthy regardless of whether it
    /// is actually answering. Sole purpose: `HelperInstaller.install()` runs a
    /// synchronous admin-authorization `NSAppleScript` call on the main thread, which
    /// can legitimately sit for 90-100+s with a password prompt up — exactly the
    /// window the watchdog would otherwise call a confirmed stall and kill the app
    /// mid-install (review #2). Capped by `pauseMainThreadWatchdog` itself.
    private var mainThreadWatchdogPausedUntilUptime: TimeInterval?
    /// How many consecutive 15s sweeps have found the main thread unresponsive to its
    /// heartbeat ping. Mirrors `stallConfirmCount`'s shape exactly, for the same reason:
    /// one slow-but-real main-thread hiccup must not trip this, only a thread that is
    /// genuinely wedged for ~90s straight.
    private var mainStallConfirmCount = 0
    private var isMainStallReported = false
    /// Posts a heartbeat ping to "the main thread" and injectable so a test can simulate
    /// a main thread that never answers (a plain no-op closure) without needing a real
    /// wedged run loop. Production always posts to the real main queue.
    private let mainScheduler: (@escaping () -> Void) -> Void

    /// Where session/title/warp.sqlite/usage file I/O actually runs. Deliberately
    /// concurrent, not serial: if one read wedges on a locked file, the NEXT tick's
    /// read must still be able to start and finish on a different thread, or the
    /// stall becomes permanent instead of merely stale. `queue` never blocks here —
    /// see `readSessionBounded`/`readUsageBounded`.
    private let fileReaderQueue = DispatchQueue(label: "com.lidcode.runtime.filereader", attributes: .concurrent)
    /// Longest a SINGLE tick will wait for a fresh session or usage read before
    /// reusing the last one. Two seconds, not a whole tick interval (review #3's
    /// "wait 1-2s not 20s") — how long a slow-but-real read is allowed to keep
    /// running is now governed separately by the in-flight guard below, which
    /// lets the read itself keep going on `fileReaderQueue` past this tick's own
    /// wait without a second tick piling a second read on top of it.
    public static let sessionReadTimeoutSecond: TimeInterval = 2
    /// True while the most recent session read did not complete inside
    /// `sessionReadTimeoutSecond` and the tick is showing the last known-good value.
    private var isSessionReadStale = false
    /// True while a session read is still running on `fileReaderQueue` from an
    /// earlier tick. Queue-confined (only ever touched from `queue`, including
    /// from the completion handoff below, which re-enters `queue` to flip it).
    /// Review #3: the previous version's doc comment claimed "one read in flight"
    /// but never actually tracked it — every tick whose wait timed out still
    /// started ANOTHER read underneath the still-running one, and at ~3
    /// reads/minute during a sustained wedge this starved `ShellCommand`'s
    /// constrained-thread pool within about 20 minutes.
    private var isSessionReadInFlight = false
    /// A result that finished on `fileReaderQueue` AFTER the tick that started it
    /// already gave up waiting. Consumed by the NEXT tick's `readSessionBounded`
    /// call, rather than being silently discarded the way the previous version
    /// discarded it (review #3's "a late result is stored under a lock for the
    /// next tick" — stored here under `queue`-confinement rather than a separate
    /// lock, since the write is hopped onto `queue` specifically so it needs no
    /// lock of its own).
    private var pendingSessionResult: AgentSessionSnapshot?
    /// When the most recent CONSECUTIVE run of failed/timed-out/in-flight session
    /// reads began. `nil` whenever the last read actually landed. This is
    /// deliberately a different concept from `isSessionReadStale` (which just
    /// means "this tick's read did not land") — it tracks how long the data has
    /// been unreliable continuously, which is what the keep-awake exclusion below
    /// needs to decide "has this gone on long enough to stop trusting it".
    private var sessionDataStaleSince: Date?
    /// Once session data has been stale for longer than this, its `.running`
    /// (and `.blocked`) sessions stop counting toward keep-awake and auto-off
    /// entirely (review #3: a frozen `.running` snapshot could otherwise keep the
    /// Mac awake on nothing but stale data for up to the multi-hour session cap).
    /// Three minutes: comfortably past one merely-slow read, short enough that a
    /// genuinely wedged reader cannot hold the Mac awake for long on stale data.
    public static let sessionStaleKeepAwakeThresholdSecond: TimeInterval = 180
    /// Same in-flight tracking as `isSessionReadInFlight`, for the usage reader.
    private var isUsageReadInFlight = false
    /// Same late-result handoff as `pendingSessionResult`, for the usage reader.
    /// A nested optional: `.some(nil)` is a real result ("usage is unavailable"),
    /// distinct from `.none` ("no pending result at all").
    private var pendingUsageResult: ClaudeUsage??

    private let assertion = PowerAssertion()
    private let registry = LeaseRegistry()
    private let helper: HelperClient
    private let log: ActivityLog
    private var watcher: ProcessWatcher
    private let history = MetricHistory()
    /// Session-complete/waiting/errored, usage-threshold, and lid-ending-soon alert
    /// detection — `evaluate()` is called once per tick, only from `queue`.
    /// `recent(limit:)` (reached via `recentAlert`) is the one exception, and
    /// has its own internal lock around the ring buffer rather than going
    /// through `queue.sync` (review #9) — a stalled queue must never be able
    /// to block the one CLI command most likely to be reached for while
    /// suspecting exactly that.
    private let alertMonitor: AlertMonitor
    private let networkPath = NetworkPathObserver()
    /// `lazy` only because it needs `networkPath`, which is not available to a stored
    /// initializer. Touched exclusively from `queue`.
    private lazy var probe = HealthProbe(path: networkPath)
    private var health: HealthReport?
    private var isProbeRunning = false
    private var isProbeQueued = false
    /// Callers blocked on a fresh sweep. Drained on `queue` when one lands.
    private var healthWaiter: [(HealthReport) -> Void] = []
    private var tickCount = 0
    private var lastHealthProblem: Set<String> = []
    /// Checks already notified about, so a sustained outage alerts once rather than
    /// every 30 seconds until it clears.
    private var alertedProblem: Set<String> = []
    private var isSocketBound = false

    private var setting: Setting
    private var governor: SafetyGovernor
    /// Whether a mutated `Setting` is written back to `~/.lidcode/setting.json`.
    ///
    /// Only a test turns this off, and it exists because of a mistake worth recording:
    /// the first version of the settings tests drove `updateSetting` against a real
    /// runtime and quietly rewrote the developer's own settings file. A test that
    /// mutates the machine it runs on is a test nobody can trust twice.
    private var isPersistenceOn = true

    private var isHeld = false
    private var isClamshellActive = false
    /// The user's intent: "protect me when the lid shuts". Distinct from
    /// `isClamshellActive`, which is whether `disablesleep` is actually 1 right now.
    /// The reconcile invariant: disablesleep == 1  <=>  isClamshellArmed && isHeld && safetyLock == nil
    private var isClamshellArmed = false
    private var isAutoWatchOn = true
    private var mode: HoldMode = .smart
    private var startedAt: Date?
    private var expiresAt: Date?
    private var lastLeaseSeenAt: Date?
    private var lastStopReason: StopReason?
    private var lastWarning: String?
    /// Set when the governor forces a stop, and held until conditions genuinely
    /// recover. See `beginHoldLocked` for what this exists to prevent.
    private var safetyLock: StopReason?
    /// Set when the user turns the hold off by hand.
    ///
    /// Without it, "Keep awake" off is meaningless whenever auto-watch is on: the
    /// watched processes are still running, so the next scan re-acquires within ten
    /// seconds and the switch flips itself back on while you are looking at it. Off has
    /// to stay off until *you* say otherwise.
    private var isUserPaused = false
    /// When the machine first reached `setting.thermalCeiling` and stayed there.
    ///
    /// The accumulator for the sustained-heat rule. It lives here rather than in
    /// `SafetyGovernor` because the governor is a pure function — readings in, verdict
    /// out — and a rule that depends on *elapsed* time needs somebody holding a clock.
    /// Set on the first tick at or above the ceiling, cleared the moment the level
    /// drops below it, so a machine that cools down starts the fifteen minutes over.
    private var hotSince: Date?

    /// Live agent activity and Claude's rate-limit windows, refreshed once per tick.
    ///
    /// Both readers are internally cached and cost ~0.05 ms on a cache hit, but both
    /// touch the filesystem — so they are read here, on the queue, and never from the
    /// main thread. The results ride out through the snapshot like everything else.
    private let sessionReader: AgentSessionReading
    private var agentSession: AgentSessionSnapshot = .empty
    /// A deterministic session source for runtime tests. Production always reads the
    /// live session log; a test that explicitly injects a snapshot must retain it across
    /// ticks instead of being silently replaced by the runner's empty log.
    private var agentSessionForTest: AgentSessionSnapshot?
    private var usage: ClaudeUsage?

    /// Most recent memory reading. nil until the first tick, or when shell commands time out.
    /// Refreshed once per tick alongside other readers; carried in the snapshot for the UI.
    private var memoryReading: MemoryReading?

    // MARK: - New ivars (W1)

    /// After a `.timerExpired` stop, nothing auto-re-arms until this clears.
    /// Cleared when the user explicitly re-enables the mode, or when all sessions
    /// go to `.finished` and a new `.running` session begins.
    private var cooldownUntil: Date?

    /// When every tracked session most recently went from "at least one running" to
    /// "none running", while closed-lid mode was armed and active. `nil` whenever a
    /// session is running, or auto-off is not currently eligible to engage at all.
    /// See the auto-off-when-done block in `tick()`.
    private var allSessionsFinishedSince: Date?
    /// How long every session must stay finished before auto-off disarms closed-lid
    /// mode. Longer than one `activityWindow + activityGrace` cycle (75s,
    /// `AgentSessionReader.swift`) so a session that is merely between turns — not
    /// actually finished — cannot trip this; short enough to still be useful.
    public static let autoOffGraceSecond: TimeInterval = 90

    /// Previous `agentSession.activeCount` — used to detect "zero → nonzero" transitions
    /// that clear the post-timer cooldown.
    private var previousActiveCount: Int = 0

    /// Set `false` on every arm (menu toggle, `lidcode lid on`, or `lidcode_lid`) and
    /// flipped `true` the first time real work (a `.running`/`.blocked` session or a
    /// non-process lease) is observed while armed. Auto-off-when-done's grace clock is
    /// never allowed to start until this is `true` — otherwise arming lid mode and
    /// starting a session two minutes later would already be eligible to auto-off
    /// during those first two minutes, which is exactly the false-disarm the review
    /// (Critical #1) reported. See the auto-off block in `tick()`.
    private var hasSeenWorkSinceArm = false
    /// Set at arm time from the caller's explicit "keep until timer" opt-out. When
    /// `true`, auto-off-when-done never applies to this arm regardless of the
    /// `isLidOffWhenDoneOn` setting — the user asked for a fixed-duration hold.
    private var isClamshellKeepUntilTimer = false

    /// Timestamp of the last tick in which `readThermal()` returned a non-nil `celsius`.
    /// Used to compute `isCelsiusStale` in `makeSnapshot()`.
    private var lastThermalAt: Date?

    /// Cached count of foreign sleep assertions (those NOT owned by LidCode).
    /// Updated every 6 ticks (same cadence as health).
    private var cachedForeignBlockerCount: Int = 0

    /// When true, the user has explicitly asked to override the thermal/battery guard
    /// (F1-F4 button cycle). The guard is bypassed for hold decisions, but warnings
    /// are still shown. Does NOT bypass the hard battery floor or critical-heat-lid-closed
    /// forced sleep. Cleared when the user disables the hold or guard conditions resolve.
    private var isGuardOverrideOn: Bool = false

    /// The brightness we captured just before dimming, so we can put it back exactly.
    /// nil means we have not dimmed — the reconcile uses this as the "is-dimmed" flag.
    private var savedBrightness: Float?

    /// How many more times the fast wake-path restore should retry before giving up and
    /// leaving it to the ordinary five-second reconcile.
    ///
    /// Opening the lid makes the built-in panel addressable again, but not instantly:
    /// `CGGetActiveDisplayList` keeps omitting it for a beat after the wake notification
    /// fires, and `DisplayBrightness.set` is a no-op while it does. One attempt at the
    /// moment of waking therefore loses the race often enough to look broken.
    private var brightnessRetryLeft = 0

    /// The most recent lid reading, so a single tick asks `ioreg` once rather than twice.
    /// `makeSnapshot` used to run its own `read()`, which — with a cache TTL equal to the
    /// tick interval — meant a second subprocess on most passes.
    private var lastLid: ClamshellReading?

    /// Rate-limits the on-direction clamshell reconcile when the helper is unavailable.
    /// After each failed attempt the retry is deferred by 60s. The off-direction is
    /// never rate-limited — failing to turn disablesleep off must always be acted on.
    private var clamshellRetryAfter: Date = .distantPast
    /// Deduplicate the helper-failure alert for the on-direction. A 6h hold against a
    /// dead helper would otherwise generate thousands of notifications, training the
    /// user to ignore the channel that carries real safety warnings.
    private var hasWarnedClamshellFailure: Bool = false

    // MARK: - The lock-guarded mirror
    //
    // Written only from `publish()` (which runs on `queue`) plus the two synchronous
    // setting writes below, and read from any thread. See the class comment for why
    // this exists rather than a `queue.sync` accessor.

    private let cacheLock = NSLock()
    private var cachedSnapshot = RuntimeSnapshot()
    private var cachedSetting: Setting
    private var cachedLease: [WorkLease] = []
    private var cachedHealth: HealthReport?
    /// When the last tick *completed*. The watchdog's only input, and the reason
    /// `isStalled` is computed by the reader rather than stored: a queue that has
    /// stopped running cannot set a flag saying it has stopped running.
    private var cachedTickAt: Date?
    /// Same moment as `cachedTickAt`, in `ProcessInfo.systemUptime` terms. The
    /// watchdog's stall-confirmation math (`isStalledByUptime`) reads this one, not
    /// `cachedTickAt`, specifically because `systemUptime` does not advance during
    /// sleep — a `Date`-based age can make three separate short DarkWakes separated
    /// by real sleep look like one continuous 90s stall (review #7). `cachedTickAt`
    /// is kept for the public `lastTickAt`/`isStalled` API and log-line readability.
    private var cachedTickUptime: TimeInterval?

    /// Fired on every state change so the menu bar can redraw.
    public var onChange: ((RuntimeSnapshot) -> Void)?
    /// Fired for user-visible safety events. The app turns these into notifications.
    public var onAlert: ((String) -> Void)?
    /// Fired at most once per stall episode, after the stall has been confirmed on
    /// three consecutive watchdog sweeps (~90s of no completed tick in total — well
    /// past every bounded reader's own timeout, so a slow-but-real tick never trips
    /// this). The caller is expected to relaunch the process; `LidCodeKit` has no
    /// AppKit dependency and cannot do that itself.
    ///
    /// This path assumes the main thread is still able to run queued work (the queue
    /// that is stalled here is the runtime's own `queue`, not the main run loop) — a
    /// caller normally hops to the main actor to run a graceful AppKit-level restart.
    /// See `onConfirmedMainThreadStall` for the case where that assumption is false.
    public var onConfirmedStall: (() -> Void)?

    /// Fired at most once per stall episode when the **main thread itself** has not
    /// answered a heartbeat ping for ~90s (three confirmed 15s watchdog sweeps) — the
    /// "click the menu bar item and nothing opens" freeze, which the runtime-queue
    /// stall check above cannot see at all, since `queue` can be ticking away fine
    /// while AppKit's run loop is the thing that is wedged.
    ///
    /// Fired synchronously on `watchdogQueue`. The handler **must not** assume the
    /// main thread can run anything — including a `Task { @MainActor }` hop — because
    /// that is exactly the thing this callback exists to route around. It is also
    /// fired as a safety net for a confirmed *queue* stall whose graceful restart
    /// (via `onConfirmedStall`) did not actually take effect within 15s, on the theory
    /// that the only way that restart could silently fail is if the main thread was
    /// also wedged. `LidCodeKit` has no AppKit dependency and cannot relaunch anything
    /// itself; the caller is expected to spawn a detached relaunch and exit.
    public var onConfirmedMainThreadStall: (() -> Void)?

    /// Injected so the loop can be driven deterministically in a test. The safety
    /// rules are the whole product, and "release, then let auto-watch re-acquire two
    /// seconds later" was a bug that no amount of governor-level testing could catch —
    /// it only exists in the interaction between the governor, the watcher and the
    /// hold. Testing that requires being able to say what the battery is.
    private let readBattery: () -> BatteryReading
    private let readThermal: () -> ThermalReading
    /// Injected so a hung usage read can be driven deterministically in a test, the
    /// same way `readBattery`/`readThermal` are. Production always reads the live
    /// `~/.lidcode/usage.json`.
    private let readUsage: () -> ClaudeUsage?

    public init(
        setting: Setting = .load(),
        log: ActivityLog = ActivityLog(),
        helper: HelperClient = HelperClient(),
        battery: @escaping () -> BatteryReading = BatteryReader.read,
        thermal: @escaping () -> ThermalReading = ThermalReader.read,
        sessionReader: AgentSessionReading = AgentSessionReader(),
        usage: @escaping () -> ClaudeUsage? = { ClaudeUsageReader.read() },
        mainScheduler: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        relaunchLimiter: RelaunchLimiter = RelaunchLimiter(),
        alertMonitor: AlertMonitor = AlertMonitor()
    ) {
        let normalized = setting.normalized()
        self.readBattery = battery
        self.readThermal = thermal
        self.readUsage = usage
        self.mainScheduler = mainScheduler
        self.relaunchLimiter = relaunchLimiter
        self.alertMonitor = alertMonitor
        self.setting = normalized
        self.cachedSetting = normalized
        self.governor = SafetyGovernor(setting: normalized)
        self.log = log
        self.helper = helper
        self.sessionReader = sessionReader
        self.watcher = ProcessWatcher(pattern: normalized.watchPattern)

        self.watcher.onScan = { [weak self] label in
            self?.queue.async { self?.applyScan(label) }
        }
        self.helper.onDisconnect = { [weak self] in
            self?.queue.async { self?.handleHelperLoss() }
        }
        // Seeded before anything can read it, so the first `snapshot` from the app's
        // `start()` returns real battery and thermal readings rather than the empty
        // placeholder the panel would otherwise draw for a whole tick.
        self.cachedSnapshot = makeSnapshot()
    }

    // MARK: - Lifecycle

    public func start() {
        networkPath.start()
        startWatchdog()
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }

            // Crash-safe brightness restore. If this file exists, the previous run was
            // interrupted after dimming but before restoring — so we put it back now,
            // before the tick loop can dim again. This is unconditional: it runs even
            // when there is no live hold to restore.
            if let data = try? Data(contentsOf: LidCodePath.brightnessRestore),
               let point = try? JSONDecoder().decode(BrightnessRestorePoint.self, from: data) {
                if DisplayBrightness.shared.set(point.level) {
                    try? FileManager.default.removeItem(at: LidCodePath.brightnessRestore)
                    self.log.append(LogEntry(kind: .note,
                        detail: "crash-safe restore: display brightness put back to \(Int(point.level * 100))%"))
                } else {
                    // The display panel is not enumerable yet — common at login or when
                    // the machine booted with the lid shut. Seed savedBrightness so the
                    // per-tick reconcile retries every 5s until the display becomes
                    // addressable, rather than consuming the one recovery attempt now.
                    self.savedBrightness = point.level
                    self.log.append(LogEntry(kind: .note,
                        detail: "crash-safe restore: deferred — display not available yet, will retry"))
                }
            }

            // Restore a persisted hold expiry if it is still in the future (plan step 1.8).
            if let saved = self.setting.activeHoldExpiresAt, saved > Date() {
                self.expiresAt = saved
                // Re-acquire the IOPMAssertion to continue the hold.
                if self.assertion.acquire(reason: "LidCode is protecting a running job") {
                    self.isHeld = true
                    self.startedAt = Date()  // session start from perspective of this process
                    self.log.append(LogEntry(kind: .holdStarted,
                        detail: "restored hold after restart, expires at \(saved)"))
                    // Armed intent is restored only when the assertion succeeded. Restoring
                    // it outside this branch leaves isClamshellArmed=true with isHeld=false,
                    // and the next beginHoldLocked then fires `if isClamshellArmed {
                    // setClamshellLocked(true) }` for a session the user never armed.
                    self.isClamshellArmed = self.setting.isClamshellArmed
                    // Review #2, Medium #3: restored alongside isClamshellArmed,
                    // from the same persisted setting — otherwise an opted-out
                    // arm's exemption from auto-off-when-done was silently lost
                    // across this exact restart path.
                    self.isClamshellKeepUntilTimer = self.setting.isClamshellKeepUntilTimer
                }
            }

            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now(), repeating: .seconds(Self.tickIntervalSecond))
            source.setEventHandler { [weak self] in self?.tick() }
            self.timer = source
            source.resume()
            if self.isAutoWatchOn { self.watcher.start() }
        }
    }

    /// Called on quit. Everything this tool turns on must be turned back off here.
    ///
    /// The one remaining main-thread `queue.sync`, and it stays: quit has to finish the
    /// revert before the process exits, and an async teardown races `exit()`. It is
    /// bounded now — every call inside it has a deadline — and the worst case is a
    /// couple of seconds on the way out rather than a live app that stops responding.
    public func shutdown() {
        networkPath.stop()
        stopWatchdog()
        queue.sync {
            timer?.cancel(); timer = nil
            watcher.stop()
            restoreBrightnessLocked()
            isClamshellArmed = false
            // Write the cleared intent to disk even when nothing is held. Without this,
            // a quit with isHeld=false skips stopLocked (which calls persistLocked), so
            // armed=true written by a previous session stays on disk and the next launch
            // silently re-arms disablesleep for a session the user never started.
            persistLocked()
            if isClamshellActive { setClamshellLocked(false) }
            if isHeld { stopLocked(reason: .appQuit) }
            helper.disconnect()
        }
    }

    // MARK: - Watchdog

    /// Makes a wedge visible instead of silent.
    ///
    /// Runs on its own queue so it keeps reporting when the runtime queue is the thing
    /// that has stopped. It does not attempt a recovery: there is no safe way to break
    /// a serial queue out of a blocked syscall, and a watchdog that lies about having
    /// fixed something is worse than one that only tells the truth.
    private func startWatchdog() {
        watchdogQueue.async { [weak self] in
            guard let self, self.watchdogTimer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: self.watchdogQueue)
            source.schedule(deadline: .now() + .seconds(15), repeating: .seconds(15))
            source.setEventHandler { [weak self] in self?.checkForStall() }
            self.watchdogTimer = source
            source.resume()
        }
    }

    private func stopWatchdog() {
        watchdogQueue.sync {
            watchdogTimer?.cancel()
            watchdogTimer = nil
        }
    }

    /// Clears every watchdog confirm-counter and escalation flag, on the watchdog's
    /// own queue. Called after a sleep/wake cycle (review #7) so confirm-count
    /// progress accumulated before the sleep — which the systemUptime-based math
    /// already mostly neutralizes, but a sweep landing right at the sleep/wake
    /// boundary could still partially count — cannot carry into the post-wake state
    /// and produce a false "confirmed" stall on the next sweep or two.
    private func resetWatchdogAfterWake() {
        watchdogQueue.async { [weak self] in
            guard let self else { return }
            self.stallConfirmCount = 0
            self.isStallReported = false
            self.queueStallEscalationScheduled = false
            self.mainStallConfirmCount = 0
            self.isMainStallReported = false
            self.isMainStallFired = false
        }
    }

    private func checkForStall() {
        // Ping the main thread every sweep. On a healthy run loop this lands within
        // microseconds; on a wedged one it simply never runs, and `lastMainBeatAt`
        // keeps aging — that aging IS the detection mechanism, and posting it costs
        // nothing on the common (healthy) path.
        mainScheduler { [weak self] in self?.recordMainBeat() }

        let stalled = isStalledByUptime
        if stalled {
            stallConfirmCount += 1
        } else {
            stallConfirmCount = 0
            queueStallEscalationScheduled = false
        }

        // The shared relaunch-cap slot (review #2, Medium #6) resets only once
        // BOTH the queue and the main thread are confirmed healthy again — not
        // on either one alone, so a still-ongoing stall on one side cannot get
        // a second slot just because the other side briefly looked fine on one
        // sweep.
        if !stalled && !isMainThreadStalled {
            hasConsumedRelaunchSlotThisEpisode = false
        }

        if isMainThreadWatchdogPaused {
            // Main is knowingly blocked (e.g. `HelperInstaller`'s synchronous admin
            // prompt) — treat it as healthy for the duration rather than confirming a
            // stall against code that is blocked on purpose. See
            // `pauseMainThreadWatchdog`.
            mainStallConfirmCount = 0
            isMainStallReported = false
            isMainStallFired = false
        } else {
            let mainStalled = isMainThreadStalled
            if mainStalled {
                mainStallConfirmCount += 1
            } else {
                mainStallConfirmCount = 0
            }
            if mainStalled, mainStallConfirmCount >= 3 {
                if !isMainStallReported {
                    isMainStallReported = true
                    log.append(LogEntry(
                        kind: .note,
                        detail: "main thread unresponsive: no heartbeat answered for ~\(Int(Self.stallAfterSecond))s"))
                }
                if !isMainStallFired {
                    if isClosedLidProtectionActive {
                        // Deferred, not skipped: re-checked every sweep below via the
                        // same `!isMainStallFired` guard, so the relaunch fires the
                        // instant the lid opens or protection ends. Relaunching here
                        // would revert `disablesleep` for the few seconds the old
                        // process takes to exit and the new one takes to re-arm it —
                        // and the runtime queue plus the helper's own heartbeat
                        // deadman switch still protect the job in the meantime, so
                        // sleeping (the alternative to deferring) is strictly worse
                        // than staying wedged a little longer. (Review #2.)
                        //
                        // Logged once per deferral episode, not every 15s sweep
                        // (review #2, Low) — a deferral can legitimately last for
                        // hours (the whole time the lid stays shut), and the
                        // activity log is a bounded 200-entry ring; one repeated
                        // line would be the only thing left in it by morning.
                        if !hasLoggedMainThreadDeferThisEpisode {
                            hasLoggedMainThreadDeferThisEpisode = true
                            log.append(LogEntry(
                                kind: .note,
                                detail: "main-thread relaunch deferred: lid-closed protection is active"))
                        }
                    } else {
                        isMainStallFired = true
                        hasLoggedMainThreadDeferThisEpisode = false
                        fireConfirmedMainThreadStall()
                    }
                }
            } else if !mainStalled {
                isMainStallReported = false
                isMainStallFired = false
                hasLoggedMainThreadDeferThisEpisode = false
            }
        }

        guard stalled != isStallReported else {
            // Already reported; check the relaunch threshold separately so it can
            // fire once even though the "just became stalled" log line already ran.
            // Unlike the main-thread path above, a confirmed QUEUE stall relaunches
            // regardless of the lid or closed-lid protection: the safety governor
            // cannot run on a wedged queue at all, so sleeping (the worst case of a
            // relaunch) is the safe failure, not the one to avoid. (Review #2.)
            if stalled, stallConfirmCount == 3 {
                fireConfirmedStall()
                scheduleQueueStallEscalation()
            }
            return
        }
        isStallReported = stalled
        if stalled {
            let since = lastTickAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            log.append(LogEntry(
                kind: .note,
                detail: "runtime stalled: no tick for \(since)s. The menu bar will stop updating"))
        } else {
            stallConfirmCount = 0
            log.append(LogEntry(kind: .note, detail: "runtime recovered, ticking again"))
        }
    }

    /// Records a relaunch attempt against `relaunchLimiter` and either fires
    /// `onConfirmedStall` or, if the N-per-hour cap has been reached, logs and alerts
    /// once instead of relaunching (review #7).
    private func fireConfirmedStall() {
        guard tryConsumeRelaunchSlotForThisEpisode() else { return }
        onConfirmedStall?()
    }

    /// Same cap as `fireConfirmedStall`, for the main-thread-independent relaunch
    /// path (`onConfirmedMainThreadStall`) — and the SAME per-episode slot
    /// (review #2, Medium #6): a genuine double stall (queue and main thread
    /// both wedged) can reach both `fireConfirmedStall` (whose `@MainActor`
    /// hop silently cannot run) and, 15s later via
    /// `performQueueStallEscalationCheck`, this function, for what is really
    /// one relaunch episode. Only the first of the two to actually run
    /// consumes `relaunchLimiter`'s slot; the second reuses that same
    /// decision rather than asking the limiter again.
    private func fireConfirmedMainThreadStall() {
        guard tryConsumeRelaunchSlotForThisEpisode() else { return }
        onConfirmedMainThreadStall?()
    }

    /// Records one relaunch-cap slot for the current stall episode — but only
    /// the FIRST time it is called within that episode (`checkForStall`
    /// resets `hasConsumedRelaunchSlotThisEpisode` once both the queue and
    /// the main thread are confirmed healthy again). Returns whether the
    /// caller may proceed to actually fire its relaunch callback.
    private func tryConsumeRelaunchSlotForThisEpisode() -> Bool {
        guard !hasConsumedRelaunchSlotThisEpisode else {
            // Already decided for this episode — whatever that decision was
            // (granted or capped) applies again rather than asking the
            // limiter a second time for one episode.
            return !isRelaunchCappedReported
        }
        hasConsumedRelaunchSlotThisEpisode = true
        guard relaunchLimiter.tryRecordRelaunch() else {
            reportRelaunchCappedOnce()
            return false
        }
        isRelaunchCappedReported = false
        return true
    }

    private func reportRelaunchCappedOnce() {
        guard !isRelaunchCappedReported else { return }
        isRelaunchCappedReported = true
        log.append(LogEntry(
            kind: .note,
            detail: "automatic relaunch capped at \(RelaunchLimiter.maxPerHour)/hour — not relaunching"))
        onAlert?("LidCode has stalled repeatedly. Automatic relaunch is temporarily capped — consider quitting and reopening it by hand.")
    }

    /// Updates the main-thread heartbeat. Must only ever be invoked by the closure
    /// handed to `mainScheduler` — i.e. it runs ON the thread being measured.
    private func recordMainBeat() {
        mainBeatLock.lock()
        lastMainBeatAt = Date()
        lastMainBeatUptime = ProcessInfo.processInfo.systemUptime
        mainBeatLock.unlock()
    }

    /// The main thread has not answered a heartbeat ping in `stallAfterSecond`,
    /// measured in `ProcessInfo.systemUptime` terms (does not advance during sleep —
    /// see `lastMainBeatUptime`). `nil` (no beat ever recorded yet — true for the
    /// first sweep or two after launch) reads as "not stalled".
    private var isMainThreadStalled: Bool {
        mainBeatLock.lock()
        let at = lastMainBeatUptime
        mainBeatLock.unlock()
        guard let at else { return false }
        return ProcessInfo.processInfo.systemUptime - at > Self.stallAfterSecond
    }

    /// Tells the main-thread watchdog to treat the main thread as healthy for up to
    /// `second` (capped at 600s = 10 minutes) regardless of whether it actually
    /// answers its heartbeat. For code that knowingly blocks the main thread on
    /// purpose — today, only `HelperInstaller.install()`'s synchronous admin-prompt
    /// `NSAppleScript` call, which can legitimately sit for 90-100+s with a password
    /// prompt up. Call `resumeMainThreadWatchdog()` as soon as the blocking call
    /// returns. (Review #2.)
    public func pauseMainThreadWatchdog(forSecond second: TimeInterval = 600) {
        mainBeatLock.lock()
        mainThreadWatchdogPausedUntilUptime = ProcessInfo.processInfo.systemUptime + min(second, 600)
        mainBeatLock.unlock()
    }

    /// Ends an earlier `pauseMainThreadWatchdog` call. Safe to call even if no pause
    /// is active.
    public func resumeMainThreadWatchdog() {
        mainBeatLock.lock()
        mainThreadWatchdogPausedUntilUptime = nil
        mainBeatLock.unlock()
    }

    private var isMainThreadWatchdogPaused: Bool {
        mainBeatLock.lock()
        let until = mainThreadWatchdogPausedUntilUptime
        mainBeatLock.unlock()
        guard let until else { return false }
        return ProcessInfo.processInfo.systemUptime < until
    }

    /// Whether closed-lid protection is actively applied right now — read from the
    /// lock-guarded cache (never the queue-confined ivars directly, since this runs
    /// on `watchdogQueue`). Used only to decide whether a main-thread-stall relaunch
    /// should be deferred (review #2); the queue-stall relaunch path deliberately
    /// does not consult this.
    private var isClosedLidProtectionActive: Bool {
        cacheLock.lock()
        let snapshot = cachedSnapshot
        cacheLock.unlock()
        return snapshot.isClamshellActive && snapshot.physicalLid.state == .closed
    }

    /// Safety net for the queue-stall relaunch path: `onConfirmedStall` hops through
    /// AppKit code on the main actor, which assumes the main thread can still run
    /// queued work. If the main thread is ALSO wedged — the two stalls can share a
    /// root cause — that hop never runs and the app would otherwise never recover.
    /// Scheduled once per queue-stall episode; checks back in 15s, and if the tick is
    /// *still* stalled at that point (meaning the graceful restart demonstrably did
    /// not take effect), forces the no-main-thread-needed relaunch path instead.
    private func scheduleQueueStallEscalation() {
        guard !queueStallEscalationScheduled else { return }
        queueStallEscalationScheduled = true
        watchdogQueue.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.performQueueStallEscalationCheck()
        }
    }

    /// The actual check `scheduleQueueStallEscalation` defers by 15s, pulled out into
    /// its own method so a test can invoke it directly instead of waiting out the real
    /// 15s delay. This is still the queue-stall path — it relaunches regardless of
    /// the lid, the same as `fireConfirmedStall` above.
    private func performQueueStallEscalationCheck() {
        guard isStalledByUptime else { return }
        log.append(LogEntry(
            kind: .note,
            detail: "queue-stall relaunch did not take effect in time, forcing a main-thread-independent relaunch"))
        fireConfirmedMainThreadStall()
    }

    /// When the last tick finished. nil before the first one.
    public var lastTickAt: Date? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedTickAt
    }

    /// The runtime queue has not completed a tick in `stallAfterSecond`, measured by
    /// wall clock. This is the public, display-facing flag (`snapshot.isStalled`);
    /// the watchdog's own relaunch decision uses `isStalledByUptime` instead — see
    /// its doc comment for why the two deliberately differ.
    public var isStalled: Bool {
        cacheLock.lock()
        let at = cachedTickAt
        cacheLock.unlock()
        guard let at else { return false }
        return Date().timeIntervalSince(at) > Self.stallAfterSecond
    }

    /// The runtime queue has not completed a tick in `stallAfterSecond`, measured in
    /// `ProcessInfo.systemUptime` terms. `systemUptime` does not advance during
    /// sleep, so a sleep that spans several watchdog sweeps cannot make three
    /// separate short DarkWakes look like one continuous 90s stall the way a
    /// `Date`-based age would (review #7). This is what `checkForStall` actually
    /// gates relaunch decisions on.
    private var isStalledByUptime: Bool {
        cacheLock.lock()
        let at = cachedTickUptime
        cacheLock.unlock()
        guard let at else { return false }
        return ProcessInfo.processInfo.systemUptime - at > Self.stallAfterSecond
    }

    // MARK: - Commands

    public func beginHold(second: Int?, mode: HoldMode) {
        queue.async { [weak self] in self?.beginHoldLocked(second: second, mode: mode) }
    }

    public func endHold(reason: StopReason = .userStopped) {
        queue.async { [weak self] in self?.stopLocked(reason: reason) }
    }

    /// Extend the live hold's deadline without altering its mode. The duration slider
    /// must not be able to turn an auto-acquired smart hold into a manual one — that
    /// silently disables the idle release for the rest of the session.
    public func extendHold(second: Int) {
        queue.async { [weak self] in
            guard let self, self.isHeld else { return }
            self.expiresAt = Date().addingTimeInterval(
                TimeInterval(min(second, Setting.maxSessionSecond)))
            self.persistExpiresAtLocked()
            self.publish()
        }
    }

    /// Turning closed-lid on implies a hold — there is no useful state where the lid
    /// is allowed to stay open but nothing is keeping the machine awake.
    ///
    /// Non-blocking, and that is the entire point of the signature. This used to be
    /// `throws` over a `queue.sync`, and inside that sync it called `helper.connect()`
    /// and `helper.setClamshell()` — blocking BSD socket I/O to a root daemon, on the
    /// main thread, with no deadline. A helper that was installed but wedged froze the
    /// app on the way *in* to closed-lid mode, which is exactly when a user is watching.
    ///
    /// - Parameter completion: delivered on the main queue, always, on both paths — so
    ///   a caller can drive UI state from it without a hop of its own.
    /// - Parameter keepUntilTimer: opts this arm out of auto-off-when-done entirely,
    ///   regardless of the `isLidOffWhenDoneOn` setting. The menu-bar toggle always
    ///   passes `false` (auto-off applies by default for a UI-driven arm); the CLI's
    ///   `lidcode lid on` defaults this to `true` to preserve its documented
    ///   fixed-duration contract, with `--auto-off-when-done on` to opt in; MCP's
    ///   `lidcode_lid` defaults to `false` (auto-off applies), with `keep_until_timer:
    ///   true` to opt out. See Amendment 2 in the plan.
    public func setClamshell(
        _ isOn: Bool,
        second: Int?,
        mode: HoldMode,
        keepUntilTimer: Bool = false,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result {
                try self.applyClamshellLocked(isOn, second: second, mode: mode, keepUntilTimer: keepUntilTimer)
            }
            guard let completion else { return }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Blocking form, for the CLI socket handler only.
    ///
    /// **Must not be called from the main thread.** It waits on the runtime queue and,
    /// through it, on the root helper. The CLI's per-connection queue is the one caller
    /// that can afford that — `lidcode lid on` has to be able to print the failure, and
    /// a command that returns "ok" before the helper has agreed is a lie a script will
    /// act on.
    public func setClamshellBlocking(_ isOn: Bool, second: Int?, mode: HoldMode, keepUntilTimer: Bool = false) throws {
        try queue.sync { try applyClamshellLocked(isOn, second: second, mode: mode, keepUntilTimer: keepUntilTimer) }
    }

    private func applyClamshellLocked(_ isOn: Bool, second: Int?, mode: HoldMode, keepUntilTimer: Bool = false) throws {
        guard isOn else {
            isClamshellArmed = false
            isClamshellKeepUntilTimer = false
            hasSeenWorkSinceArm = false
            persistLocked()
            setClamshellLocked(false)
            return
        }
        guard helper.isAvailable else { throw LidCodeError.helperMissing }
        try helper.connect()
        // User explicitly enabling clamshell mode clears any post-timer cooldown and
        // starts a fresh auto-off-when-done episode: the grace clock must never carry
        // state from a previous arm into this one.
        cooldownUntil = nil
        hasSeenWorkSinceArm = false
        isClamshellKeepUntilTimer = keepUntilTimer
        // L1: Start the hold BEFORE setting isClamshellArmed. beginHoldLocked checks
        // `if isClamshellArmed { setClamshellLocked(true) }` — with armed still false
        // here that internal branch is a no-op, so the only setClamshellLockedThrowing
        // call for this enable path is the explicit one below. Two pmset calls per
        // enable (the old order) produced two "clamshellOn" log lines and two
        // round-trips to the helper for a single user action.
        beginHoldLocked(second: second, mode: mode)

        // The hold has to exist before the toggle is worth setting, and this check is the
        // difference between a failure you can see and one you cannot.
        //
        // `beginHoldLocked` gives up silently when `IOPMAssertionCreateWithName` refuses.
        // The old code carried on regardless: it set `isClamshellArmed`, set
        // `disablesleep` to 1, and reported success — so the button said "ON · lid can
        // close". Then the very next tick evaluated the reconcile invariant
        // (`armed && held && !locked`), found `held` false, and turned `disablesleep`
        // straight back off. Five seconds after being told it was protected, the Mac was
        // not, with nothing on screen saying so. That is exactly the "it says it's keeping
        // awake but closing the lid still sleeps it" report.
        guard isHeld else {
            isClamshellArmed = false
            persistLocked()
            log.append(LogEntry(
                kind: .note, detail: "closed-lid refused: no power assertion could be created"))
            publish()
            throw LidCodeError.holdFailed
        }

        isClamshellArmed = true
        persistLocked()
        // Apply disablesleep immediately — regardless of whether the lid is open or
        // closed right now. The whole point is that it must already be 1 *before* the
        // lid closes, because macOS clamshell-sleeps within ~1-2s of the lid closing,
        // far faster than our 5s tick can react.
        do {
            try setClamshellLockedThrowing(true)
        } catch {
            // Intent cannot outlive a failed apply — the reconcile loop would otherwise
            // retry forever against a helper that cannot set the flag.
            isClamshellArmed = false
            persistLocked()
            throw error
        }
    }

    /// The app tells the runtime whether the CLI socket actually bound. Losing that
    /// bind is silent otherwise: every `lidcode` command reports "LidCode is not running"
    /// while the app sits there running perfectly well.
    public func setSocketBound(_ isBound: Bool, detail: String? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isSocketBound = isBound
            if !isBound {
                self.log.append(LogEntry(
                    kind: .note, detail: "CLI socket not bound\(detail.map { ": \($0)" } ?? "")"))
            }
            // Re-check straight away rather than leaving the first sweep's answer up
            // for half a minute — that sweep ran before the socket existed.
            self.refreshHealthLocked(battery: readBattery(), thermal: readThermal())
            self.publish()
        }
    }

    // MARK: - Safety guards

    /// The two always-visible guard toggles that replaced the timed override.
    ///
    /// The old override was bounded because an unbounded waiver is a disabled rule
    /// nobody remembers switching off. These are unbounded — and that is fine for a
    /// different reason: they are *persistent state the user can see*, drawn as two
    /// buttons that say which way they are pointing, rather than a banner that appears
    /// once and is gone by the time it matters. A rule you can see is off is not a rule
    /// you forgot about.
    ///
    /// What has not changed is the line they cannot cross. Turning the battery guard
    /// off waives the soft floor only; the hard floor still forces a resumable sleep.
    /// Turning the thermal guard off waives the ceiling only; critical heat behind a
    /// shut lid still forces sleep. See `SafetyGovernor.evaluate`.
    public func setBatteryGuard(_ isOn: Bool) {
        setGuard(isBattery: true, isOn: isOn)
    }

    public func setThermalGuard(_ isOn: Bool) {
        setGuard(isBattery: false, isOn: isOn)
    }

    /// Override the thermal/battery guard so the hold continues despite a guard warning.
    /// This is the OVERRIDE state in the F1-F4 button cycle. Only bypasses the soft
    /// guard (`safetyLock`); never bypasses hard battery floor or critical-heat+lid-closed.
    /// Warnings continue to reflect real hardware state regardless of this flag.
    public func setGuardOverride(_ isOn: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isGuardOverrideOn = isOn
            if isOn, let safetyLock = self.safetyLock {
                // Override engaged — the guard is bypassed. Clear the safety lock so the
                // hold can proceed. The governor will still evaluate and warn each tick,
                // but won't re-engage the lock while override is active (see tick).
                self.log.append(LogEntry(
                    kind: .note,
                    detail: "guard override: bypassing \(safetyLock.summary), hold continues"))
                self.safetyLock = nil
                // Re-arm if we had work and a hold.
                self.beginHoldLocked(second: nil, mode: .smart, isUserInitiated: true)
            } else if !isOn {
                self.log.append(LogEntry(kind: .note, detail: "guard override: off"))
                self.publish()
            } else {
                self.publish()
            }
        }
    }

    private func setGuard(isBattery: Bool, isOn: Bool) {
        // Written to the mirror synchronously so a toggle the user just pressed reads
        // back immediately, and applied on the queue where the governor lives.
        cacheLock.lock()
        if isBattery { cachedSetting.isBatteryGuardOn = isOn } else { cachedSetting.isThermalGuardOn = isOn }
        cacheLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            if isBattery { self.setting.isBatteryGuardOn = isOn } else { self.setting.isThermalGuardOn = isOn }
            self.governor = SafetyGovernor(setting: self.setting)
            self.persistLocked()
            let name = isBattery ? "battery" : "temperature"
            self.log.append(LogEntry(
                kind: isOn ? .note : .safetyWarned,
                detail: isOn ? "\(name) guard on" : "\(name) guard off, overriding",
                batteryPercent: self.readBattery().percent,
                thermal: self.readThermal().level))
            // Turning a guard *off* has to actually unblock the thing it was blocking,
            // or the button is decoration: the lock engaged by that rule is still set,
            // and nothing automatic is allowed to re-acquire while it is.
            if !isOn, self.safetyLock != nil {
                self.beginHoldLocked(second: nil, mode: .smart, isUserInitiated: true)
            } else {
                self.publish()
            }
        }
    }

    public func setAutoWatch(_ isOn: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isAutoWatchOn = isOn
            if isOn {
                self.watcher.start()
            } else {
                self.watcher.stop()
                self.registry.replaceProcessLease([])
            }
            self.publish()
        }
    }

    public func addPattern(_ pattern: String) {
        queue.async { [weak self] in
            guard let self, !pattern.isEmpty else { return }
            guard !self.setting.watchPattern.contains(pattern) else { return }
            self.setting.watchPattern.append(pattern)
            self.watcher.pattern = self.setting.watchPattern
            self.persistLocked()
            self.publish()
        }
    }

    public func removePattern(_ pattern: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setting.watchPattern.removeAll { $0 == pattern }
            self.watcher.pattern = self.setting.watchPattern
            self.persistLocked()
            self.publish()
        }
    }

    public var currentPattern: [String] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedSetting.watchPattern
    }

    public var currentSetting: Setting {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedSetting
    }

    /// Applied to the live governor immediately, not just on next launch — a floor
    /// you just raised should protect the run you are in the middle of.
    ///
    /// Returns the new value computed from the mirror and applies it asynchronously.
    /// The return is therefore a prediction rather than a receipt, which is the right
    /// trade for a settings write: the alternative was a `queue.sync` on the main
    /// thread every time somebody dragged a slider.
    ///
    /// The queue re-applies the patch to *its* copy rather than assigning the value
    /// computed here, so a concurrent `addPattern` cannot be clobbered by a slider
    /// drag that started before it. The mirror is corrected by the `publish()` at the
    /// end, which always writes the queue's version of the truth.
    @discardableResult
    public func updateSetting(_ patch: SettingPatch) -> Setting {
        cacheLock.lock()
        let predicted = patch.applied(to: cachedSetting)
        cachedSetting = predicted
        cacheLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.setting = patch.applied(to: self.setting)
            self.governor = SafetyGovernor(setting: self.setting)
            self.watcher.pattern = self.setting.watchPattern
            self.persistLocked()
            self.log.append(LogEntry(kind: .note, detail: "setting updated"))
            self.publish()
        }
        return predicted
    }

    // MARK: - Lease (the agent-awareness path)
    //
    // These four keep `queue.sync`, and that is a deliberate exception rather than an
    // oversight. They are reached only from the CLI socket handler, which runs on its
    // own per-connection queue: blocking it delays one `lidcode` command, not the menu
    // bar. They also have to be synchronous — `claim` returns the token the caller then
    // renews with, and inventing one before the registry has agreed would hand out a
    // token for a lease that does not exist.
    //
    // Audited for re-entrancy: none of them reaches a `queue.sync` API from inside the
    // block. `beginHoldLocked` and `publish` are queue-confined internals, `onChange`
    // is dispatched to the main queue, and `LeaseRegistry` carries its own lock.

    /// An explicit declaration of live work. Preferred over process matching: the
    /// agent itself knows whether it is mid-task, and a TTL means a crashed claimer
    /// stops holding the Mac on its own without anything having to notice it died.
    public func claim(label: String, ttlSecond: Int, key: String? = nil) -> String {
        queue.sync {
            let isNew: Bool
            if let key {
                let token = LeaseRegistry.token(forKey: key)
                isNew = !registry.active.contains { $0.token == token }
            } else {
                isNew = true
            }
            let lease = registry.claim(label: label, ttlSecond: ttlSecond, key: key)
            // A per-turn hook re-claims constantly; logging every renewal would bury
            // the entries that explain why a run stopped.
            if isNew {
                log.append(LogEntry(kind: .leaseAdded, detail: "claim \(label) ttl \(ttlSecond)s"))
            }
            // A claim is somebody asking out loud, so it lifts a manual pause — a script
            // that says "I am working now" should be honoured, and the alternative is a
            // pause you set last Tuesday silently costing you an overnight run. It does
            // *not* lift a safety lock: the battery does not care who asked.
            isUserPaused = false

            // The lease is recorded either way — the work is real and the panel should
            // say so — but a claim does not override a safety stop. Otherwise an agent
            // hook firing every turn walks straight through the battery floor.
            // Also check cooldown (BUG 1 fix).
            // An explicit claim (non-process source) satisfies hasRealWork on its own,
            // because it is the agent saying out loud "I am working". No running session
            // needed — the agent IS the session here.
            let inCooldown = cooldownUntil.map { Date() < $0 } ?? false
            // The new claim is already in the registry at this point.
            // `agentSession.activeCount` is excluded once session data has gone
            // untrustworthy stale (review #3) — a non-process lease (the claim
            // just recorded above, or another live one) still counts regardless.
            let hasRealWork = (!isSessionDataTooStaleToTrust && agentSession.activeCount > 0)
                || registry.active.contains { $0.source != .process }
            if !isHeld && safetyLock == nil && !inCooldown && hasRealWork {
                beginHoldLocked(second: nil, mode: .smart, isUserInitiated: false)
            }
            lastLeaseSeenAt = Date()
            publish()
            return lease.token
        }
    }

    public func release(key: String) -> Bool {
        release(token: LeaseRegistry.token(forKey: key))
    }

    public func renew(token: String, ttlSecond: Int) -> Bool {
        queue.sync {
            let renewed = registry.renew(token: token, ttlSecond: ttlSecond)
            if renewed { lastLeaseSeenAt = Date() }
            return renewed
        }
    }

    public func release(token: String) -> Bool {
        queue.sync {
            let released = registry.release(token: token)
            if released {
                log.append(LogEntry(kind: .leaseRemoved, detail: token))
                publish()
            }
            return released
        }
    }

    /// From the mirror, not from `LeaseRegistry` — the registry itself stays
    /// queue-confined, and `WorkLease` is a value type, so a copy taken under the lock
    /// is a complete answer. Expiry pruning happens on the queue, so a lease can look
    /// alive here for at most one tick past its TTL; `isExpired` is on the struct for
    /// any caller that cares about the difference.
    public var activeLease: [WorkLease] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedLease
    }

    public func recentLog(limit: Int) -> [LogEntry] { log.recent(limit: limit) }

    /// No longer a `queue.sync` (review #9): `AlertMonitor.recent(limit:)` has
    /// its own internal lock around the ring buffer now, specifically so this
    /// call cannot block behind a stalled runtime queue — `lidcode_alerts`/
    /// `lidcode alerts` is exactly the command someone reaches for while
    /// suspecting the app is stuck, and the old `queue.sync` meant it hung
    /// right along with everything else in that scenario.
    public func recentAlert(limit: Int) -> [AlertEvent] { alertMonitor.recent(limit: limit) }

    /// A lock read of the mirror, refreshed by `publish()`. Never touches the runtime
    /// queue — see the class comment.
    public var snapshot: RuntimeSnapshot {
        cacheLock.lock()
        var copy = cachedSnapshot
        let at = cachedTickAt
        cacheLock.unlock()
        // Stamped by the reader, not the writer: the flag has to be able to become true
        // while the queue that would set it is the thing that has stopped.
        copy.isStalled = at.map { Date().timeIntervalSince($0) > Self.stallAfterSecond } ?? false
        return copy
    }

    /// Read straight from `MetricHistory`, which carries its own lock. This was a
    /// `queue.sync` from the main thread on every redraw.
    public func recentSample(limit: Int) -> [MetricSample] { history.recent(limit: limit) }

    // MARK: - Health

    /// Force a sweep now — the menu's Refresh button. Returns immediately; the result
    /// arrives through `onChange` like every other state update, so the UI redraws
    /// itself rather than waiting on the network.
    ///
    /// - Parameter completion: invoked **on the runtime queue**, not the main one. It
    ///   must not call back into a blocking runtime API. Every state read is a lock
    ///   read now so the old instant-deadlock is gone, but `setClamshellBlocking` and
    ///   the lease calls would still deadlock outright from in here.
    public func refreshHealth(completion: ((HealthReport) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let completion { self.healthWaiter.append(completion) }
            self.refreshHealthLocked(battery: readBattery(), thermal: readThermal())
        }
    }

    public var currentHealth: HealthReport? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedHealth
    }

    /// Blocking variant for `lidcode health`.
    ///
    /// The CLI is synchronous and one-shot: returning the *previous* sweep means
    /// `lidcode set --network-probe off && lidcode health` prints a sweep that still
    /// probed the network, which reads as the setting having been ignored. A command
    /// that says "here is the state" has to have looked.
    ///
    /// Must not be called from `queue`. The socket handler it serves runs on its own
    /// connection queue, which is exactly why that handler is not main-actor bound.
    public func healthNow(timeoutSecond: Int = 10) -> HealthReport? {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ReportBox()
        refreshHealth { report in
            box.value = report
            semaphore.signal()
        }
        // On timeout, fall back to the last completed sweep rather than printing
        // nothing — a stale answer labelled with its own timestamp still beats silence.
        _ = semaphore.wait(timeout: .now() + .seconds(timeoutSecond))
        return box.value ?? currentHealth
    }

    private func refreshHealthLocked(battery: BatteryReading, thermal: ThermalReading) {
        // One sweep at a time — the remote half can take seconds on a bad network, and
        // stacking sweeps would put a growing pile of HEAD requests on the wire. A
        // request that arrives mid-sweep is remembered rather than dropped: dropping it
        // makes the menu's Refresh button do nothing, and leaves the first sweep's
        // startup-transient answers on screen (the app binds its CLI socket just after
        // the runtime's first tick, so that sweep always reports it as missing).
        guard !isProbeRunning else { isProbeQueued = true; return }
        isProbeRunning = true
        isProbeQueued = false

        let context = HealthContext(
            isAwakeHeld: isHeld,
            isAssertionActive: assertion.isActive,
            isClamshellActive: isClamshellActive,
            isSocketBound: isSocketBound,
            isHelperConnected: helper.isConnected,
            helperVersion: helper.lastKnownVersion,
            activeLease: registry.active.map(\.label),
            battery: battery,
            thermal: thermal,
            setting: setting,
            memory: memoryReading
        )

        let probe = self.probe
        Task { [weak self] in
            let report = await probe.run(context: context)
            self?.queue.async {
                guard let self else { return }
                self.isProbeRunning = false
                self.health = report
                let waiter = self.healthWaiter
                self.healthWaiter.removeAll()
                waiter.forEach { $0(report) }
                self.announce(report)
                self.publish()
                if self.isProbeQueued {
                    self.refreshHealthLocked(
                        battery: self.readBattery(), thermal: self.readThermal())
                }
            }
        }
    }

    /// Notify once per confirmed failure, and only while something is actually being
    /// protected. A red row on an idle Mac is information; a red row at 3am during an
    /// eight-hour run is the reason this panel exists.
    ///
    /// A check must be down on **two consecutive sweeps** before it is worth a
    /// notification — the same two-strikes rule the network probe applies to itself,
    /// extended to alerting so it also covers the local checks. Without it, every
    /// launch fired "CLI socket — not bound": the first sweep runs from the runtime's
    /// own first tick, which happens before the app has bound the socket, so the alarm
    /// was true for about a second and wrong by the time anyone read it.
    private func announce(_ report: HealthReport) {
        let broken = Set(report.check.filter { $0.state == .down }.map(\.id))
        let confirmed = broken.intersection(lastHealthProblem)
        defer {
            lastHealthProblem = broken
            // Forget anything that recovered, so a future failure can alert again.
            alertedProblem.formIntersection(broken)
        }
        guard isHeld || isClamshellActive else { return }

        for check in report.check
        where confirmed.contains(check.id) && !alertedProblem.contains(check.id) {
            alertedProblem.insert(check.id)
            log.append(LogEntry(kind: .safetyWarned, detail: "health: \(check.label): \(check.detail)"))
            onAlert?("\(check.label): \(check.detail)")
        }
    }

    // MARK: - Internals (all queue-confined)

    /// Stop re-arming until the machine recovers.
    private func engageSafetyLockLocked(_ reason: StopReason) {
        guard safetyLock == nil else { return }
        safetyLock = reason
        log.append(LogEntry(kind: .safetyWarned, detail: "holding back: \(reason.summary)", reason: reason))
    }

    private func clearSafetyLockLocked() {
        guard let reason = safetyLock else { return }
        safetyLock = nil
        log.append(LogEntry(kind: .note, detail: "recovered from \(reason.summary), holds allowed again"))
        publish()
    }

    /// - Parameter isUserInitiated: a hold the user asked for by hand clears the lock
    ///   and is always attempted — the governor still gets the next word a few seconds
    ///   later, so an unsafe override stops again immediately and says why, once,
    ///   instead of looping. An *automatic* hold is refused outright when the governor
    ///   would only undo it, which also covers the cold-start case the lock alone
    ///   misses: at 15% on battery with nothing yet held, there is no lock to consult,
    ///   and the first claim would otherwise acquire an assertion for one tick.
    private func beginHoldLocked(second: Int?, mode: HoldMode, isUserInitiated: Bool = true) {
        if isUserInitiated {
            clearSafetyLockLocked()
            isUserPaused = false
            // A user-initiated hold always clears the post-timer cooldown.
            cooldownUntil = nil
        } else {
            let verdict = governor.evaluate(
                battery: readBattery(), thermal: readThermal(),
                isClamshellActive: isClamshellActive, hotForSecond: hotForSecond())
            if let reason = verdict.reason {
                engageSafetyLockLocked(reason)
                publish()
                return
            }
        }
        self.mode = mode

        // BUG 2 FIX: guard !isHeld BEFORE writing expiresAt, so a nil-second re-arm
        // call cannot silently clear a live deadline on an already-held session.
        guard !isHeld else {
            // Already held — only update expiry if the caller explicitly supplied one.
            // Never clear a live deadline with nil (that's the bug).
            if let second {
                expiresAt = Date().addingTimeInterval(
                    TimeInterval(min(second, Setting.maxSessionSecond)))
                persistExpiresAtLocked()
            }
            publish()
            return
        }

        // BUG 1 FIX: nil means "use the user's configured holdSecond", never indefinite.
        let effectiveSecond = second ?? setting.holdSecond
        expiresAt = Date().addingTimeInterval(
            TimeInterval(min(effectiveSecond, Setting.maxSessionSecond)))
        persistExpiresAtLocked()

        guard assertion.acquire(reason: "LidCode is protecting a running job") else {
            log.append(LogEntry(kind: .note, detail: "could not create power assertion"))
            // Published even though nothing was acquired: the mode and expiry above did
            // change, and every state read is a mirror of what `publish` writes now, so
            // a mutation that skips it is a mutation the menu bar will never see.
            publish()
            return
        }
        isHeld = true
        startedAt = Date()
        lastLeaseSeenAt = Date()
        lastStopReason = nil
        log.append(LogEntry(
            kind: .holdStarted,
            detail: "mode \(mode.rawValue)" + (second.map { ", timer \($0)s" } ?? ", timer \(effectiveSecond)s (default)"),
            batteryPercent: readBattery().percent,
            thermal: readThermal().level
        ))
        // If the user armed closed-lid protection, apply it now. No lid-position check —
        // disablesleep must be pre-emptive, set before the lid closes, not after.
        if isClamshellArmed { setClamshellLocked(true) }
        publish()
    }

    /// Persist the current `expiresAt` into `setting.activeHoldExpiresAt` so that
    /// an app restart can resume the original deadline.
    private func persistExpiresAtLocked() {
        setting.activeHoldExpiresAt = expiresAt
        persistLocked()
    }

    private func stopLocked(reason: StopReason) {
        // `lidEnded` is fired HERE, directly, rather than inferred by `AlertMonitor`
        // from `expiresAt` reaching zero — this is the one place that genuinely
        // *knows* a timer expiry ended closed-lid protection (as opposed to a plain
        // timed hold that never had lid-closed protection armed in the first place).
        if reason == .timerExpired, isClamshellActive, setting.isLidEndingAlertOn {
            log.append(LogEntry(kind: .note, detail: "alert: lid-closed protection has ended"))
            let message = "Lid-closed protection has ended"
            onAlert?(message)
            // Review #2, Low: without this, `lidcode alerts`/`lidcode_alerts`
            // never listed this event even though a real notification had
            // already fired for it — `.lidEnded` was declared on
            // `AlertEvent.Kind` but nothing ever constructed one.
            alertMonitor.record(AlertEvent(kind: .lidEnded, message: message))
        }
        // Only a hand-made stop pauses. A timer running out or work finishing is the
        // system doing its job, and the next real workload should hold normally.
        if reason == .userStopped { isUserPaused = true }
        // User explicitly stopping also clears guard override (F1-F4 cycle: state 3 → 4).
        if reason == .userStopped { isGuardOverrideOn = false }
        // Clear the armed intent for every stop except workFinished — when auto-watch
        // re-arms a hold for a new agent session the closed-lid protection comes back
        // with it automatically, which is the desired behaviour.
        switch reason {
        case .userStopped, .timerExpired, .batteryFloor, .thermalCritical, .appQuit, .heartbeatLost:
            isClamshellArmed = false
            hasSeenWorkSinceArm = false
            isClamshellKeepUntilTimer = false
            // Persisted here rather than relying on the `persistLocked()` further down:
            // that one sits past the `guard isHeld` below, so a stop that arrives with
            // nothing held would clear the intent in memory and leave `true` on disk —
            // and the next launch would silently re-arm from a stale file.
            // `persistLocked()` derives setting.isClamshellArmed from the ivar — that
            // is the single point of truth so the two can never drift.
            persistLocked()
        case .workFinished:
            break   // intent survives so the next session re-arms it without a UI interaction
        }
        restoreBrightnessLocked()
        if isClamshellActive { setClamshellLocked(false) }

        // Cleared before the `guard`, not after it.
        //
        // A stop that arrives with nothing held used to return here leaving `expiresAt`
        // set, because every line that clears it sits below. A deadline with no hold
        // behind it is not harmless: `tick` re-runs the expiry branch against it on every
        // pass, so an already-expired orphan re-fired `stopLocked(.timerExpired)` every
        // five seconds — re-arming the 24-hour cooldown each time and, with the lid shut,
        // asking the helper to sleep the Mac again on every tick.
        expiresAt = nil
        setting.activeHoldExpiresAt = nil
        persistLocked()

        // Stopping something that was not running still set `isUserPaused` above, and
        // that is the whole point of the flag — so it has to reach the mirror.
        guard isHeld else { publish(); return }

        assertion.release()
        isHeld = false
        let heldSecond = startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        startedAt = nil
        lastStopReason = reason
        // `expiresAt` and the persisted copy of it were already cleared above the guard.

        // BUG 1 FIX: After a timer expiry, prevent re-arming until the user explicitly
        // enables again, or until all sessions finish and a brand-new one starts.
        if reason == .timerExpired {
            // Set cooldown far in the future; it is cleared by the user toggle or a
            // genuine new session starting after all were finished.
            cooldownUntil = Date().addingTimeInterval(24 * 3600)  // effectively permanent until cleared
        }

        registry.releaseAll()

        log.append(LogEntry(
            kind: .holdStopped,
            detail: "\(reason.summary) after \(heldSecond)s",
            reason: reason,
            batteryPercent: readBattery().percent,
            thermal: readThermal().level
        ))
        publish()
    }

    private func setClamshellLockedThrowing(_ isOn: Bool) throws {
        try helper.setClamshell(isOn: isOn)

        // Trust the helper, then check — but only in the on-direction.
        //
        // Everything upstream of this line is a report *about* `disablesleep`: the helper
        // says its `pmset` call exited zero, and we believed it. Turning the toggle *on*
        // is the direction with no backstop behind it, the direction whose failure is
        // completely silent, and the direction the user is relying on when they shut the
        // lid and walk away. So it is verified against the system rather than against our
        // own optimism. `pmset -g` omits the row entirely when the value is 0, so an
        // absent row is a real answer — see `PmsetReader.isDisableSleepOn`.
        //
        // The off-direction is deliberately not verified. It already has four independent
        // paths back to normal sleep (the helper's deadman switch, its socket-close
        // handler, its signal handlers and its launch reconcile), a false negative here
        // would drop a working helper connection for no reason, and this path runs inside
        // `shutdown()`, which races a three-second hard exit.
        if isOn, !isDisableSleepConfirmedOn() {
            log.append(LogEntry(
                kind: .safetyWarned,
                detail: "helper reported disablesleep 1 but pmset still says the Mac will sleep"))
            throw LidCodeError.clamshellNotApplied
        }

        isClamshellActive = isOn
        // A successful toggle clears the retry back-off and the dedup flag so the next
        // failure (if any) is reported fresh rather than silently swallowed.
        clamshellRetryAfter = .distantPast
        hasWarnedClamshellFailure = false
        log.append(LogEntry(kind: isOn ? .clamshellOn : .clamshellOff, detail: "disablesleep \(isOn ? 1 : 0)"))
        publish()
    }

    /// Whether `pmset` agrees that sleep is disabled, allowing a moment for it to settle.
    ///
    /// `pmset -a disablesleep 1` returns as soon as the write is accepted, which is not
    /// quite the same instant `pmset -g` reads it back. A single check therefore has a
    /// small false-negative window, and a false negative here is expensive: it disarms
    /// closed-lid mode and shows the user an error for a toggle that actually worked.
    /// Two extra looks, 150 ms apart, close it without turning this into a real delay.
    private func isDisableSleepConfirmedOn() -> Bool {
        for attempt in 0..<3 {
            if PmsetReader.isDisableSleepOn() { return true }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.15) }
        }
        return false
    }

    private func setClamshellLocked(_ isOn: Bool) {
        do {
            try setClamshellLockedThrowing(isOn)
        } catch {
            // Failing to turn it *off* is the dangerous direction. The helper's deadman
            // switch is the backstop: dropping the connection makes it revert anyway.
            if !isOn {
                helper.disconnect()
                isClamshellActive = false
                log.append(LogEntry(kind: .helperReverted, detail: "revert delegated to helper deadman switch"))
                // The off-direction alert is never deduplicated — a failure to clear
                // disablesleep must always be reported regardless of prior warnings.
                onAlert?("Closed-lid toggle failed: \(error.localizedDescription)")
            } else {
                // On-direction: alert once per failure run so a dead helper during a
                // long hold does not flood the notification channel.
                if !hasWarnedClamshellFailure {
                    hasWarnedClamshellFailure = true
                    onAlert?("Closed-lid toggle failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func handleHelperLoss() {
        guard isClamshellActive else { return }
        // isClamshellArmed is deliberately left alone: intent survives helper loss.
        // Once the helper reconnects the reconcile in tick() will re-apply disablesleep
        // without requiring another UI interaction from the user.
        isClamshellActive = false
        log.append(LogEntry(kind: .helperReverted, detail: "helper connection lost", reason: .heartbeatLost))
        onAlert?("Lost the LidCode helper. Closed-lid protection is off, so open the lid before moving your Mac.")
        publish()
    }

    // MARK: - Wake recovery

    /// Re-arms sensors and the helper connection after a sleep/wake cycle.
    ///
    /// A sleep event can invalidate the IOHIDEventSystem service clients that
    /// `TemperatureSensor` holds. After the wake they silently return nil forever
    /// until the service list is discarded and rebuilt. `rescan()` does exactly that.
    ///
    /// The helper socket connection can also die during a hard power-off (battery
    /// exhaustion with no graceful shutdown). `handleHelperLoss()` already clears
    /// `isClamshellActive`, but nothing ever re-dials the socket. This method checks
    /// whether the socket file exists but the client is disconnected and reconnects
    /// non-blocking — the bounded socket timeouts in `UnixSocket` ensure it cannot
    /// hang indefinitely.
    ///
    /// Both actions run asynchronously on the runtime queue so the caller (the app
    /// delegate wake handler, running on the main actor) returns immediately.
    public func recoverAfterWake() {
        // Belt-and-suspenders alongside the systemUptime-based stall math (review
        // #7): resets the watchdog's confirm-counters on the watchdog's own queue so
        // a wake cannot inherit confirm-count progress accumulated across a sleep
        // that happened to straddle a few 15s sweeps in separate short DarkWakes.
        resetWatchdogAfterWake()
        queue.async { [weak self] in
            guard let self else { return }

            // Re-resolve the temperature sensor service list. The cost is the same
            // ~17.7 ms as the initial setup, paid once per wake. Without this, a
            // post-wake tick sees nil temperatures and the thermal bar sits empty
            // until the user restarts the app.
            ThermalReader.sensor.rescan()

            // If the helper socket file is present but the client is not connected,
            // attempt a reconnect. This covers the hard-power-off case where the
            // helper process was killed without our heartbeat getting a chance to
            // clean up. The connect call has its own bounded timeout, so the worst
            // case is a brief delay rather than a hang.
            if self.helper.isAvailable && !self.helper.isConnected {
                try? self.helper.connect()
                self.log.append(LogEntry(
                    kind: .note,
                    detail: "wake recovery: re-connected helper socket"))
            }

            // A wake is the strongest signal we get that the display is usable again, so
            // the brightness goes back before anything else — including before the tick
            // below, whose reconcile is gated on a lid reading that has not refreshed yet.
            if self.savedBrightness != nil {
                self.brightnessRetryLeft = 8
                self.attemptBrightnessRestoreLocked()
            }

            // The cached lid reading is from before the sleep by definition.
            ClamshellStateReader.shared.invalidate()

            // Force an immediate tick so the panel shows fresh post-wake readings
            // rather than data from before the sleep. The regular 5-second timer will
            // fire on its own schedule, but that can be up to 5 seconds of stale data.
            self.tick()
        }
    }

    private func applyScan(_ label: [String]) {
        registry.replaceProcessLease(label)
        if !label.isEmpty {
            lastLeaseSeenAt = Date()
            // Guard: do not re-arm during cooldown (BUG 1 fix).
            let inCooldown = cooldownUntil.map { Date() < $0 } ?? false
            // `safetyLock` is the whole reason this condition is not just `!isHeld`.
            // The watched processes are still running *because* the governor released
            // the Mac rather than killing anything, so without the lock this line
            // re-acquires the hold ~10s after every safety stop, the next tick stops it
            // again, and the floor becomes a 10-second flap that never actually lets the
            // Mac sleep — while re-notifying the user on every cycle.
            //
            // NEW (W1): process presence alone does NOT satisfy the keep-awake predicate.
            // A session with .running status is required (agentSession.activeCount > 0).
            // Excluded once session data has gone untrustworthy stale (review #3).
            let hasActiveSession = !isSessionDataTooStaleToTrust && agentSession.activeCount > 0
            if !isHeld && isAutoWatchOn && safetyLock == nil && !isUserPaused
                && !inCooldown && hasActiveSession {
                beginHoldLocked(second: nil, mode: .smart, isUserInitiated: false)
            }
        }
        publish()
    }

    /// Reads the current session snapshot with a short, bounded wait — at most
    /// `sessionReadTimeoutSecond` (review #3: "wait 1-2s not 20s"), never a whole
    /// tick's worth of blocking. `queue` is never the thread that waits past the
    /// deadline: the semaphore wait runs on `queue`, bounded, while the real read
    /// runs on `fileReaderQueue`.
    ///
    /// Two things the previous version got wrong, both fixed here:
    ///
    /// 1. **No actual in-flight guard.** The doc comment claimed "the orphaned
    ///    read keeps running... and the next tick starts its own fresh read",
    ///    but nothing stopped that next tick from doing exactly that — on top of
    ///    the still-running previous one. A sustained wedge (locked
    ///    `warp.sqlite`, a hung `FileHandle`) piled up roughly one new blocked
    ///    `fileReaderQueue` thread every tick, which starves `ShellCommand`'s
    ///    64-thread cap within about 20 minutes (`kern.wq_max_constrained_threads`).
    ///    `isSessionReadInFlight` now makes "one read in flight" true rather than
    ///    merely documented: a tick that finds one already running does not
    ///    start a second — it just reports the last known value as stale.
    /// 2. **A late result was silently discarded.** `pendingSessionResult`
    ///    catches a read that finishes after its own tick already gave up
    ///    waiting, so the NEXT tick can use it immediately instead of waiting out
    ///    another full bounded read.
    private func readSessionBounded(isWarpEnabled: Bool) -> (snapshot: AgentSessionSnapshot, isStale: Bool) {
        // A late result from a read this method started on an earlier tick.
        if let pending = pendingSessionResult {
            pendingSessionResult = nil
            markSessionReadLanded()
            return (pending, false)
        }

        guard !isSessionReadInFlight else {
            markSessionReadStillPending()
            return (agentSession, true)
        }

        isSessionReadInFlight = true
        let semaphore = DispatchSemaphore(value: 0)
        let box = SessionBox()
        fileReaderQueue.async { [weak self, sessionReader] in
            let result = sessionReader.readAgentSession(asOf: Date(), isWarpEnabled: isWarpEnabled)
            box.value = result
            semaphore.signal()
            // Hand the result back to `queue` regardless of whether the wait
            // below already gave up — this is what makes a late result visible
            // to the NEXT tick instead of silently discarded. Guarded on
            // `isSessionReadInFlight` still being true: if the wait below
            // already succeeded synchronously and consumed this exact result
            // (clearing the flag itself), this closure must be a no-op rather
            // than re-delivering a duplicate into `pendingSessionResult` for a
            // future tick to redundantly pick up on top of the one it already
            // used.
            self?.queue.async { [weak self] in
                guard let self, self.isSessionReadInFlight else { return }
                self.isSessionReadInFlight = false
                self.pendingSessionResult = result
            }
        }
        guard semaphore.wait(timeout: .now() + Self.sessionReadTimeoutSecond) == .success,
              let fresh = box.value else {
            markSessionReadStillPending()
            return (agentSession, true)
        }
        // Landed inside the wait — consume it now rather than leaving it for the
        // already-scheduled `queue.async` above to redundantly re-deliver.
        isSessionReadInFlight = false
        pendingSessionResult = nil
        markSessionReadLanded()
        return (fresh, false)
    }

    private func markSessionReadLanded() {
        isSessionReadStale = false
        sessionDataStaleSince = nil
    }

    private func markSessionReadStillPending() {
        if !isSessionReadStale {
            isSessionReadStale = true
            log.append(LogEntry(kind: .note, detail: "session read exceeded \(Int(Self.sessionReadTimeoutSecond))s, showing last known state"))
        }
        if sessionDataStaleSince == nil { sessionDataStaleSince = Date() }
    }

    /// Whether `agentSession`'s `.running`/`.blocked` sessions should currently
    /// count toward keep-awake and auto-off-when-done at all (review #3). Once a
    /// session read has failed to land fresh for more than
    /// `sessionStaleKeepAwakeThresholdSecond`, the snapshot being shown is not
    /// merely "a few seconds behind" — it could be minutes old, and a frozen
    /// `.running` session from before the wedge could otherwise hold the Mac
    /// awake on nothing but stale data. The sessions themselves are NOT cleared;
    /// the UI/MCP still show them (flagged via `isSessionReadStale`), only their
    /// contribution to the hold predicate is suspended until a fresh read lands.
    private var isSessionDataTooStaleToTrust: Bool {
        guard let staleSince = sessionDataStaleSince else { return false }
        return Date().timeIntervalSince(staleSince) > Self.sessionStaleKeepAwakeThresholdSecond
    }

    /// Same bounded-wait, in-flight-guard, and late-result-handoff shape as
    /// `readSessionBounded`, for `~/.lidcode/usage.json`. A cold read is an
    /// unbounded `Data(contentsOf:)`; the common case is a cache hit inside
    /// `ClaudeUsageReader` and returns almost instantly. On timeout (or while a
    /// previous read is still in flight), `usage` (which may itself be `nil` on
    /// a fresh install) is carried forward unchanged — that is an honest
    /// "unavailable", distinct from "stale", so no extra flag is needed here:
    /// `ClaudeUsage.isStale` is already computed from `fetchedAt` age, which
    /// keeps working on a timed-out read because the old value's own timestamp
    /// ages normally.
    private func readUsageBounded() -> ClaudeUsage? {
        if let pending = pendingUsageResult {
            pendingUsageResult = nil
            return pending
        }
        guard !isUsageReadInFlight else { return usage }

        isUsageReadInFlight = true
        let semaphore = DispatchSemaphore(value: 0)
        let box = UsageBox()
        fileReaderQueue.async { [weak self, readUsage] in
            let result = readUsage()
            box.value = result
            semaphore.signal()
            // See `readSessionBounded`'s matching closure for why this is
            // guarded on `isUsageReadInFlight` still being true.
            self?.queue.async { [weak self] in
                guard let self, self.isUsageReadInFlight else { return }
                self.isUsageReadInFlight = false
                self.pendingUsageResult = result
            }
        }
        guard semaphore.wait(timeout: .now() + Self.sessionReadTimeoutSecond) == .success else {
            return usage
        }
        isUsageReadInFlight = false
        pendingUsageResult = nil
        return box.value
    }

    private func tick() {
        // Stamped first, not last. The watchdog is asking "did the queue get here?",
        // and stamping on the way out would call every slow-but-progressing tick a
        // stall — and, worse, would never stamp at all on the paths that return early.
        markTick()

        let battery = readBattery()
        let thermal = readThermal()

        // Track when we last had a real celsius reading, for staleness flagging.
        if thermal.celsius != nil { lastThermalAt = Date() }

        // Both readers are internally cached against file mtime, so this is a `stat`
        // and a dictionary filter on the overwhelming majority of ticks. It still has
        // to happen here rather than in the view: they touch the filesystem, and the
        // main thread is not allowed to. A read that genuinely wedges (locked
        // warp.sqlite, a network-mounted `~/.claude/projects`, a stuck `FileHandle`)
        // is bounded below rather than allowed to stall `queue` — see
        // `readSessionBounded`.
        let newAgentSession = agentSessionForTest ?? readSessionBounded(isWarpEnabled: setting.isWarpIntegrationOn).snapshot
        let newActiveCount = newAgentSession.activeCount

        // BUG 1 FIX: Cooldown clearing rule. After a .timerExpired stop, the cooldown
        // is permanent until:
        //   (a) the user re-enables the mode (clears in claim / setClamshell path), OR
        //   (b) all sessions went to 0 and a new one just became >0 (brand-new session).
        if let cu = cooldownUntil, Date() < cu {
            // Still in cooldown. Clear if: previously zero AND now non-zero.
            if previousActiveCount == 0 && newActiveCount > 0 {
                cooldownUntil = nil
                log.append(LogEntry(kind: .note, detail: "cooldown cleared: new running session detected after all finished"))
            }
        }
        previousActiveCount = newActiveCount
        agentSession = newAgentSession

        usage = readUsageBounded()
        memoryReading = MemoryReader.read()

        // The sustained-heat clock. Started on the first tick at or above the ceiling
        // and cleared the moment the machine drops below it, so cooling down resets the
        // window rather than banking progress toward a stop.
        if thermal.level >= setting.thermalCeiling {
            if hotSince == nil { hotSince = Date() }
        } else {
            hotSince = nil
        }

        // Sampled and probed before the safety guard below, not after: an idle Mac is
        // exactly when you want to look at the panel and see that the network and the
        // helper are fine *before* kicking off an overnight run.
        history.append(MetricSample(
            at: Date(),
            leaseCount: registry.active.count,
            batteryPercent: battery.percent,
            thermalRank: thermal.level.rank,
            isHeld: isHeld
        ))

        tickCount += 1
        if tickCount % Self.healthEveryTick == 1 {
            refreshHealthLocked(battery: battery, thermal: thermal)
            // Also update foreign blocker count on the same cadence.
            cachedForeignBlockerCount = Self.countForeignSleepBlockers()
        }

        // Lock maintenance runs *before* the guard below, because a lock is held while
        // nothing is held — that is the point of it. Checked here, it lifts on its own
        // as soon as the machine recovers. Guard override bypasses lock re-engagement.
        if safetyLock != nil, !isGuardOverrideOn {
            let verdict = governor.evaluate(
                battery: battery, thermal: thermal, isClamshellActive: isClamshellActive,
                hotForSecond: hotForSecond())
            // Cleared only on `.proceed`, never on `.warn`, and that is where the
            // hysteresis comes from: the governor already warns until the battery is
            // 10 points clear of the floor, so a release at 25% does not re-arm until
            // 35% or mains power. Clearing on `.warn` would re-acquire at 26% and drop
            // again at 25% — the same flap in slower motion.
            if verdict == .proceed { clearSafetyLockLocked() }
        } else if safetyLock != nil, isGuardOverrideOn {
            // Override is active — clear any stale lock so the hold can proceed.
            clearSafetyLockLocked()
        }

        // NEW KEEP-AWAKE PREDICATE (W1, plan step 1.3):
        //   Hold ONLY IF:
        //   (a) user mode is ON (not paused), AND
        //   (b) agentSession.activeCount > 0 (a .running session exists), OR an explicit
        //       non-process lease is active (keyed claim), AND
        //   (c) the deadline has not passed and we are not in cooldown, AND
        //   (d) the safety guards are OK.
        //
        // Process-presence leases (source == .process) alone do NOT satisfy condition (b).
        // Excluded once session data has gone untrustworthy stale (review #3): a
        // frozen `.running` snapshot from before a read wedge must not hold the
        // Mac awake on nothing but stale data.
        let hasActiveSession = !isSessionDataTooStaleToTrust && agentSession.activeCount > 0
        let hasNonProcessLease = registry.active.contains { $0.source != .process }
        let hasRealWork = hasActiveSession || hasNonProcessLease
        let inCooldown = cooldownUntil.map { Date() < $0 } ?? false
        let safetyOk = safetyLock == nil

        let physicalLid = ClamshellStateReader.shared.read()
        lastLid = physicalLid

        // ── The session timer, checked first ─────────────────────────────────────
        //
        // This used to sit near the bottom of the tick, below `guard isHeld ||
        // isClamshellActive` and below the governor's `switch`, and both of those are
        // paths that can return before reaching it:
        //
        //   - a hold that had already been released left `expiresAt` set (see
        //     `stopLocked`), and the guard then returned every tick without ever
        //     clearing it;
        //   - a governor `.warn` fell through, but `.release` and `.forceSleep` both
        //     `return`, so on any tick where a guard also fired the deadline was simply
        //     not looked at.
        //
        // A timer is the one promise in this app with a wall clock attached to it. It is
        // checked before anything that can decline to run, and it is checked against
        // `expiresAt` alone so no other piece of state can suppress it.
        if let deadline = expiresAt, Date() >= deadline {
            let wasLidClosed = physicalLid.state == .closed
            // `stopLocked` releases the assertion, clears disablesleep, puts the
            // brightness back and clears the deadline — in that order.
            stopLocked(reason: .timerExpired)
            if wasLidClosed {
                log.append(LogEntry(
                    kind: .note, detail: "pmset sleepnow after timer expiry (lid was closed)"))
                try? helper.sleepNow(reason: "Session timer expired with lid closed")
            }
            return
        }

        // Session-complete/errored/waiting, usage-threshold, and lid-ending-soon
        // alerts — evaluated once per tick, after the timer-expiry branch above has
        // already returned for an expired deadline, so `expiresAt` here is either
        // still in the future or `nil` (cleared by `stopLocked`). `lidEnded` is NOT
        // inferred from `expiresAt` reaching zero — the only place that genuinely
        // *knows* the timer expired is `stopLocked(reason: .timerExpired)`, which
        // fires it directly; see the comment there.
        let alertSetting = AlertMonitor.Setting(
            leadMinutesBeforeLidEnds: setting.lidEndingLeadMinute,
            usageWarnPercent: Double(setting.usageWarnPercent),
            usageCriticalPercent: Double(setting.usageCriticalPercent))
        let firedAlerts = alertMonitor.evaluate(
            sessions: agentSession, usage: usage, expiresAt: expiresAt,
            isLidProtectionActive: isClamshellArmed && isClamshellActive,
            setting: alertSetting)
        for alertEvent in firedAlerts {
            let isAllowed: Bool
            switch alertEvent.kind {
            case .sessionCompleted, .sessionWaiting, .sessionErrored: isAllowed = setting.isSessionAlertsOn
            case .usageWarning, .usageCritical: isAllowed = setting.isUsageAlertsOn
            case .lidEndingSoon, .lidEnded: isAllowed = setting.isLidEndingAlertOn
            }
            guard isAllowed else { continue }
            log.append(LogEntry(kind: .note, detail: "alert: \(alertEvent.message)"))
            onAlert?(alertEvent.message)
        }

        // Reconcile disablesleep against the authoritative invariant.
        // The on-direction is rate-limited: a dead helper causes setClamshellLocked to
        // throw, which previously called onAlert on every tick — thousands of
        // notifications over a 6h hold. The off-direction is never throttled; failing
        // to clear disablesleep must always be acted on immediately.
        let wantClamshell = Self.shouldDisableSleep(
            isArmed: isClamshellArmed, isHeld: isHeld, isSafetyLocked: safetyLock != nil)
        if wantClamshell != isClamshellActive {
            if wantClamshell {
                if helper.isAvailable && Date() >= clamshellRetryAfter {
                    setClamshellLocked(true)
                    if !isClamshellActive {
                        // Apply failed — back off 60s before retrying so a dead helper
                        // does not spam the notification channel.
                        clamshellRetryAfter = Date().addingTimeInterval(60)
                    }
                }
            } else {
                setClamshellLocked(false)
            }
        }

        reconcileBrightnessLocked(lid: physicalLid.state)

        // The deadline is not a term here: an expired one returned above, so by this
        // line it is either absent or still in the future.
        let shouldHold = !isUserPaused && hasRealWork && safetyOk && !inCooldown

        // Auto-arm: if we are not holding but the predicate is true, start a hold.
        if !isHeld && shouldHold && isAutoWatchOn && !isUserPaused && safetyOk && !inCooldown {
            beginHoldLocked(second: nil, mode: .smart, isUserInitiated: false)
        }

        // Auto-off-when-done: only ever engages when the user explicitly armed
        // closed-lid mode (never touches a plain hold, and never auto-*arms*
        // anything — only auto-*disarms*). Independent of `HoldMode.smart`'s own
        // idle-release (`idleReleaseSecond`, which releases the hold/assertion, a
        // different mechanism this does not duplicate or race): the two can fire in
        // either order without conflict, since `setClamshellLocked(false)` here only
        // ever changes `isClamshellArmed`/`isClamshellActive`, never `isHeld`.
        //
        // Contract (Amendment 2, review #1 — Critical): auto-off fires only when ALL
        // hold:
        //   - the setting is on, lid mode is armed and active, and this arm did not
        //     opt out with "keep until timer";
        //   - work has been seen since THIS arm (`hasSeenWorkSinceArm`) — a fresh arm
        //     with no work yet must never start the grace clock, or arming lid mode
        //     and starting a session two minutes later would already be eligible to
        //     disarm during those first two minutes;
        //   - there is no work right now, continuously, for `autoOffGraceSecond`.
        // "Work" is a `.running` session, a `.blocked` session (waiting on the user is
        // not "done"), or any non-process lease (hook leases, `lidcode -- <cmd>`,
        // explicit claims) — any one of them resets the grace clock.
        // Same staleness exclusion as `hasActiveSession` above (review #3).
        let hasBlockedSession = !isSessionDataTooStaleToTrust && agentSession.blockedCount > 0
        let hasWorkForAutoOff = hasActiveSession || hasBlockedSession || hasNonProcessLease
        if isClamshellArmed, isClamshellActive, setting.isLidOffWhenDoneOn, !isClamshellKeepUntilTimer {
            // Review #2, Medium #4: stale session data must never be read as
            // "the job is done". The exclusion above (`hasActiveSession`/
            // `hasBlockedSession` reading `false` while untrustworthy) exists
            // to stop a FROZEN `.running` snapshot from holding the Mac awake
            // forever on old data — but applied naively here it does the
            // opposite of what auto-off needs: a reader wedged on a locked
            // `warp.sqlite` mid-job would make `hasWorkForAutoOff` read
            // `false`, start the grace clock, and disarm closed-lid protection
            // 90s later while the job is still actually running. Freezing the
            // clock (never starting or advancing it, never disarming) while
            // the data cannot be trusted is the only safe reading of "I don't
            // know" — resuming normally once a fresh read lands.
            if isSessionDataTooStaleToTrust {
                allSessionsFinishedSince = nil
            } else if hasWorkForAutoOff {
                hasSeenWorkSinceArm = true
                allSessionsFinishedSince = nil
            } else if hasSeenWorkSinceArm {
                if allSessionsFinishedSince == nil { allSessionsFinishedSince = Date() }
                if Date().timeIntervalSince(allSessionsFinishedSince!) >= Self.autoOffGraceSecond {
                    log.append(LogEntry(kind: .note, detail: "auto-off: all sessions finished, turning closed-lid protection off"))
                    if setting.isLidEndingAlertOn {
                        let message = "All sessions finished — lid-closed protection turned off"
                        onAlert?(message)
                        // Review #2, Low: same ring-visibility fix as the
                        // timer-expiry `lidEnded` above — auto-off disarming
                        // protection is also "protection has ended", just via
                        // a different trigger.
                        alertMonitor.record(AlertEvent(kind: .lidEnded, message: message))
                    }
                    isClamshellArmed = false
                    hasSeenWorkSinceArm = false
                    persistLocked()
                    setClamshellLocked(false)
                    allSessionsFinishedSince = nil
                }
            } else {
                // No work has been seen since this arm yet — do not start the clock.
                allSessionsFinishedSince = nil
            }
        } else {
            allSessionsFinishedSince = nil
        }

        // Safety runs whenever the lid is held shut, even with no hold of our own —
        // a stale disablesleep is exactly the state that needs a floor watching it.
        //
        // The idle path publishes rather than returning silently. It used to just
        // return, which meant an idle Mac never refreshed the battery, thermal or
        // session rows in the menu — the panel sat on whatever the last held tick said
        // until something happened. Now that the snapshot is a mirror rather than a
        // live read, that would have been a genuinely stale UI rather than merely a
        // late one.
        guard isHeld || isClamshellActive else { publish(); return }

        switch governor.evaluate(
            battery: battery,
            thermal: thermal,
            isClamshellActive: isClamshellActive,
            hotForSecond: hotForSecond()
        ) {
        case .forceSleep(let reason):
            engageSafetyLockLocked(reason)
            log.append(LogEntry(
                kind: .safetyWarned,
                detail: "forcing sleep: \(reason.summary)",
                reason: reason,
                batteryPercent: battery.percent,
                thermal: thermal.level
            ))
            onAlert?("Sleeping your Mac: \(reason.summary)")
            stopLocked(reason: reason)
            try? helper.sleepNow(reason: reason.summary)
            return

        case .release(let reason):
            // Guard override (F1-F4): skip the release when user has explicitly overridden.
            // Hard battery floor and critical-heat-lid-closed (forceSleep) are never skipped.
            if isGuardOverrideOn {
                // Still warn but do not stop.
                let message = "Override active — ignoring guard: \(reason.summary)"
                if message != lastWarning {
                    lastWarning = message
                    log.append(LogEntry(kind: .safetyWarned, detail: message,
                                        batteryPercent: battery.percent, thermal: thermal.level))
                }
            } else {
                engageSafetyLockLocked(reason)
                onAlert?("Releasing your Mac: \(reason.summary)")
                stopLocked(reason: reason)
                return
            }

        case .warn(let message):
            if message != lastWarning {
                lastWarning = message
                log.append(LogEntry(kind: .safetyWarned, detail: message,
                                    batteryPercent: battery.percent, thermal: thermal.level))
                onAlert?(message)
            }

        case .proceed:
            lastWarning = nil
        }

        // The timer is checked at the top of the tick now — see the comment there for
        // why it cannot live down here.

        // Smart mode: release once every lease has been gone for the idle window,
        // or once the agentSession has no .running sessions.
        if mode == .smart {
            // Release when there is no real work remaining.
            if !hasRealWork {
                let idleSince = lastLeaseSeenAt ?? startedAt ?? Date()
                if Date().timeIntervalSince(idleSince) >= TimeInterval(setting.idleReleaseSecond) {
                    stopLocked(reason: .workFinished)
                    return
                }
            } else {
                lastLeaseSeenAt = Date()
            }
        }

        publish()
    }

    /// Count sleep-blocking IOPMAssertions NOT owned by LidCode.
    /// Parses `pmset -g assertions` and counts `PreventUserIdleSystemSleep` lines
    /// that do not contain "LidCode". Bounded by `ShellCommand` timeout.
    private static func countForeignSleepBlockers() -> Int {
        guard let output = ShellCommand.run(
            "/usr/bin/pmset", ["-g", "assertions"], timeoutSecond: 4
        ) else { return 0 }

        var count = 0
        for line in output.split(separator: "\n") {
            guard line.contains("PreventUserIdleSystemSleep") else { continue }
            guard !line.contains("LidCode") else { continue }
            count += 1
        }
        return count
    }

    // MARK: - Pure predicates (testable)

    /// disablesleep must be 1 exactly when the user armed closed-lid protection, a
    /// hold is live, and no safety lock is engaged.
    ///
    /// Extracted as a pure static func so the truth table can be unit-tested without
    /// touching real hardware or a running runtime. The tick reconcile calls this
    /// function directly so the test drives the exact production code path.
    public static func shouldDisableSleep(
        isArmed: Bool, isHeld: Bool, isSafetyLocked: Bool
    ) -> Bool {
        isArmed && isHeld && !isSafetyLocked
    }

    /// Whether the display should be dimmed given the current session state.
    ///
    /// Extracted as a pure static func so the truth table can be unit-tested without
    /// touching real hardware. `reconcileBrightnessLocked` calls this directly, so
    /// any test that passes here exercises the exact production decision.
    public static func shouldDimDisplay(
        isDimOnLidCloseOn: Bool,
        isClamshellArmed: Bool,
        isHeld: Bool,
        lid: PhysicalLidState
    ) -> Bool {
        isDimOnLidCloseOn && isClamshellArmed && isHeld && lid == .closed
    }

    // MARK: - Test seams

    /// Run one loop iteration synchronously, instead of waiting out the 5s timer.
    func tickForTest() { queue.sync { tick() } }

    /// Deliver a process scan as the watcher would, without a real `ps`.
    func applyScanForTest(_ label: [String]) { queue.sync { applyScan(label) } }

    /// Force the clamshell-armed/active ivars directly, bypassing the real helper
    /// round trip (`setClamshellBlocking`/`applyClamshellLocked`), which needs a root
    /// helper that is not installed in a test environment. The auto-off-when-done
    /// block in `tick()` only ever reads these two flags; it has no way to tell a
    /// state reached this way from one reached through a real `lidcode lid on`.
    func setClamshellStateForTest(isArmed: Bool, isActive: Bool, keepUntilTimer: Bool = false) {
        queue.sync {
            isClamshellArmed = isArmed
            isClamshellActive = isActive
            isClamshellKeepUntilTimer = keepUntilTimer
            hasSeenWorkSinceArm = false
        }
    }

    /// Reads `isClamshellKeepUntilTimer`/`isClamshellArmed`/`isHeld` directly
    /// off `queue`, bypassing the lock-guarded `cachedSnapshot` mirror
    /// entirely — used to verify `start()`'s restore-after-restart path
    /// (Amendment 3, review #2, Medium #3) deterministically. The mirror is
    /// only refreshed by `publish()`, which the restore block itself does not
    /// call (by design — the first real tick does it); waiting on the real
    /// repeating timer to fire at least once before reading `snapshot` would
    /// make this test's timing non-deterministic for no reason, when the
    /// thing actually being verified is "did `start()`'s restore block set
    /// the right ivars", not "did a tick happen to run since".
    var isClamshellKeepUntilTimerForTest: Bool { queue.sync { isClamshellKeepUntilTimer } }
    var isClamshellArmedForTest: Bool { queue.sync { isClamshellArmed } }
    var isHeldForTest: Bool { queue.sync { isHeld } }

    /// Overrides the cached physical-lid reading directly, bypassing the real
    /// `ioreg`-backed `ClamshellStateReader` singleton — used to test lid-closed
    /// dependent logic (e.g. the main-thread-stall relaunch defer) deterministically
    /// in CI, where the real hardware reading depends on the test machine's actual
    /// lid position. Call `tickForTest()` afterward so the override reaches the
    /// published, lock-guarded snapshot the watchdog reads.
    func setPhysicalLidForTest(_ state: PhysicalLidState) {
        queue.sync {
            lastLid = ClamshellReading(state: state, readAt: Date(), isStale: false)
            // Publish immediately rather than waiting for the next real `tick()` —
            // calling `tickForTest()` afterward would overwrite this override with a
            // fresh real `ClamshellStateReader` read before the fake value ever
            // reached the published snapshot.
            publish()
        }
    }

    /// Inject a synthetic agent session snapshot for testing.
    /// Allows tests to simulate an active session without a real warp.log.
    func setAgentSessionForTest(_ session: AgentSessionSnapshot) {
        queue.sync {
            agentSessionForTest = session
            agentSession = session
        }
    }

    /// Stop this runtime writing to `~/.lidcode/setting.json`.
    ///
    /// Every test that touches the settings path must call this first. Without it the
    /// suite rewrites the settings of whoever ran it, which is both a broken test and a
    /// small betrayal of the person running it.
    func disablePersistenceForTest() { queue.sync { isPersistenceOn = false } }

    /// Wait for everything already queued to finish.
    ///
    /// Tests used to spell this `_ = runtime.snapshot`, which happened to work because
    /// `snapshot` was a `queue.sync`. It is a lock read now — that is the entire freeze
    /// fix — so a test that needs the queue to have caught up has to ask for it.
    func drainForTest() { queue.sync {} }

    /// Move the sustained-heat clock back, so the fifteen-minute rule can be tested in
    /// milliseconds. There is no other way in: the accumulator is wall-clock by design,
    /// because the thing it measures is wall-clock.
    func backdateHotSinceForTest(bySecond: Int) {
        queue.sync {
            guard let hotSince else { return }
            self.hotSince = hotSince.addingTimeInterval(-TimeInterval(bySecond))
        }
    }

    /// Move the auto-off-when-done grace clock back, the same way
    /// `backdateHotSinceForTest` does for the sustained-heat accumulator, so the
    /// ninety-second grace window can be tested in milliseconds rather than waited
    /// out for real.
    func backdateAutoOffSinceForTest(bySecond: TimeInterval) {
        queue.sync {
            guard let allSessionsFinishedSince else { return }
            self.allSessionsFinishedSince = allSessionsFinishedSince.addingTimeInterval(-bySecond)
        }
    }

    /// Move the "session data has been stale since" clock back, so
    /// `sessionStaleKeepAwakeThresholdSecond` can be tested in milliseconds
    /// rather than waited out for real. No-op if the data is not currently
    /// marked stale at all.
    func backdateSessionStaleSinceForTest(bySecond: TimeInterval) {
        queue.sync {
            guard let sessionDataStaleSince else { return }
            self.sessionDataStaleSince = sessionDataStaleSince.addingTimeInterval(-bySecond)
        }
    }

    /// Age the watchdog stamp, so the stall path can be exercised without waiting a
    /// minute for it.
    func backdateTickForTest(bySecond: TimeInterval) {
        cacheLock.lock()
        cachedTickAt = cachedTickAt?.addingTimeInterval(-bySecond)
        cachedTickUptime = cachedTickUptime.map { $0 - bySecond }
        cacheLock.unlock()
    }

    /// Drive one watchdog sweep synchronously, instead of waiting on the real 15s
    /// repeating timer — mirrors `tickForTest()`.
    func checkForStallForTest() { watchdogQueue.sync { checkForStall() } }

    /// Age (or, if no beat has ever landed, prime-then-age) the main-thread heartbeat
    /// stamp, so the main-thread-stall path can be exercised without a real wedged run
    /// loop or a real 90s wait. Pairs with a `mainScheduler` injected as a no-op in the
    /// test (so the real heartbeat ping this file posts every sweep never overwrites
    /// the backdated value).
    func backdateMainBeatForTest(bySecond: TimeInterval) {
        mainBeatLock.lock()
        lastMainBeatAt = (lastMainBeatAt ?? Date()).addingTimeInterval(-bySecond)
        lastMainBeatUptime = (lastMainBeatUptime ?? ProcessInfo.processInfo.systemUptime) - bySecond
        mainBeatLock.unlock()
    }

    /// Runs the 15s-later queue-stall escalation check immediately, instead of waiting
    /// out the real delay `scheduleQueueStallEscalation` schedules.
    func performQueueStallEscalationCheckForTest() { watchdogQueue.sync { performQueueStallEscalationCheck() } }

    /// Occupy the runtime queue for real, which is the only way to test the property
    /// that matters: that a blocked queue does not block a reader. Simulating it with a
    /// flag would test the mock rather than the code.
    ///
    /// `started` fires once the block is genuinely running, so the caller does not race
    /// its own setup.
    func blockQueueForTest(second: TimeInterval, started: @escaping () -> Void) {
        queue.async {
            started()
            Thread.sleep(forTimeInterval: second)
        }
    }

    // MARK: - Display brightness (Part B)

    /// Reconcile the display brightness against the desired state for this tick.
    ///
    /// Written as a reconcile against `savedBrightness == nil` (not dimmed) rather than
    /// an edge trigger, so it self-heals if a previous dim or restore was interrupted.
    /// Only `.closed` counts as closed — `.unknown` is treated as open per the same
    /// safety posture documented on `ClamshellStateReader`.
    private func reconcileBrightnessLocked(lid: PhysicalLidState) {
        let shouldDim = Self.shouldDimDisplay(
            isDimOnLidCloseOn: setting.isDimOnLidCloseOn,
            isClamshellArmed: isClamshellArmed,
            isHeld: isHeld,
            lid: lid)

        if shouldDim && savedBrightness == nil {
            guard let current = DisplayBrightness.shared.read() else {
                // read() returned nil — the display is not enumerable. Log once so a
                // permanently no-op dim feature is visible in the log rather than
                // mysterious; the savedBrightness guard above means this fires at most
                // once per dim opportunity (it cannot repeat every 5 s forever because
                // savedBrightness stays nil and the guard lets us in, but we return
                // without setting it, so the next tick will try again — which is the
                // desired retry behaviour, not a spam source. The log line itself only
                // appears on the first attempt each time the lid closes, not on every
                // subsequent tick, because reconcileBrightnessLocked is only entered
                // when shouldDim && savedBrightness == nil).
                log.append(LogEntry(kind: .note, detail: "lid shut: display not readable, dim skipped"))
                return
            }
            // Write the restore point BEFORE dimming — if we crash between the two
            // calls the restore-on-launch path in start() puts brightness back.
            // If the write fails (full disk, permissions) we skip the dim: a dimmed
            // screen with no recovery record and a subsequent SIGKILL leaves the user
            // at brightness 0 with every recovery path already consumed.
            let point = BrightnessRestorePoint(level: current, savedAt: Date())
            guard let data = try? JSONEncoder().encode(point),
                  (try? LidCodePath.ensureSupportDirectory()) != nil,
                  (try? data.write(to: LidCodePath.brightnessRestore, options: .atomic)) != nil
            else {
                log.append(LogEntry(kind: .note,
                    detail: "lid shut: dim skipped — restore record could not be saved"))
                return
            }
            savedBrightness = current
            DisplayBrightness.shared.set(DisplayBrightness.minimumLevel)
            log.append(LogEntry(kind: .note,
                detail: "lid shut: dimmed display from \(Int(current * 100))% to minimum"))

        } else if !shouldDim {
            // Guarded inside: a no-op unless we are the ones who dimmed.
            restoreBrightnessLocked()
        }
    }

    /// Restore the saved display brightness and clean up the restore-point file.
    ///
    /// Called from `reconcileBrightnessLocked`, `stopLocked`, and `shutdown` — any path
    /// that ends a session or a dim must go through here.
    private func restoreBrightnessLocked() {
        guard let saved = savedBrightness else { return }
        // The result is load-bearing: `set` fails while the panel is not in the active
        // display list, which is exactly the lid-shut case this runs in on a battery or
        // thermal stop. Clearing the saved level and deleting the restore point on a
        // failed write is how a user opens the lid to a black screen with nothing left
        // to recover from — so on failure we keep both and let the next tick, or the
        // next launch, try again.
        guard DisplayBrightness.shared.set(saved) else { return }
        savedBrightness = nil
        try? FileManager.default.removeItem(at: LidCodePath.brightnessRestore)
        log.append(LogEntry(kind: .note,
            detail: "restored display brightness to \(Int(saved * 100))%"))
    }

    /// Force an immediate lid-state read and brightness reconcile, bypassing the 5s tick.
    ///
    /// Called from the screen-sleep notification so dimming happens at the moment the lid
    /// closes rather than up to 10s later.
    public func checkLidNow() {
        queue.async { [weak self] in
            guard let self else { return }
            ClamshellStateReader.shared.invalidate()
            let lid = ClamshellStateReader.shared.read()
            self.lastLid = lid
            self.reconcileBrightnessLocked(lid: lid.state)
            self.publish()
        }
    }

    /// Put the brightness back **now**, without asking the lid where it is.
    ///
    /// The ordinary reconcile is gated on `ClamshellStateReader`, and on the way *out* of
    /// a closed lid that gate is the problem rather than the protection. `ioreg` keeps
    /// answering `.closed` for a moment after the screens wake, so a reconcile driven off
    /// it does nothing on the pass that matters and the user sits looking at a black panel
    /// until a later tick agrees the lid is open. Meanwhile the screens waking is already
    /// an unambiguous statement that the display is usable again.
    ///
    /// So this path skips the lid entirely. It is safe to do that in this direction and
    /// only this direction: restoring brightness on a still-closed lid costs nothing (the
    /// panel is not being looked at, and the next tick re-dims it), whereas failing to
    /// restore on an open one is the whole complaint.
    ///
    /// Retries because `DisplayBrightness.set` fails silently while the built-in panel is
    /// still missing from the active display list, which it is for a beat after waking.
    /// Each attempt is scheduled on the runtime queue, so this never blocks the caller.
    public func restoreBrightnessNow() {
        queue.async { [weak self] in
            guard let self, self.savedBrightness != nil else { return }
            self.brightnessRetryLeft = 8       // ~4s of attempts at 500ms apart
            self.attemptBrightnessRestoreLocked()
        }
    }

    private func attemptBrightnessRestoreLocked() {
        guard savedBrightness != nil else { brightnessRetryLeft = 0; return }
        restoreBrightnessLocked()
        // `restoreBrightnessLocked` clears `savedBrightness` only when the write landed,
        // so a still-set value means the display was not addressable yet.
        guard savedBrightness != nil, brightnessRetryLeft > 0 else { return }
        brightnessRetryLeft -= 1
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            self?.attemptBrightnessRestoreLocked()
        }
    }

    /// The one place a `Setting` reaches the disk. Queue-confined, like every mutation
    /// that leads to it.
    ///
    /// `setting.isClamshellArmed` is derived from the ivar here and nowhere else.
    /// A stale `true` on disk is how a Mac ends up unable to sleep in a bag after a
    /// restart — keeping the field as a derived mirror of the ivar makes that drift
    /// structurally impossible.
    private func persistLocked() {
        guard isPersistenceOn else { return }
        setting.isClamshellArmed = isClamshellArmed
        // Review #2, Medium #3: without this, an opted-out arm
        // (`keepUntilTimer: true`) silently lost that opt-out across any
        // relaunch — the watchdog's own automatic ones included — because
        // `start()` restores `isClamshellArmed` from disk but had nothing to
        // restore this from. `isClamshellKeepUntilTimer` is derived from the
        // ivar here and nowhere else, same as `isClamshellArmed` just above.
        setting.isClamshellKeepUntilTimer = isClamshellKeepUntilTimer
        try? setting.save()
    }

    /// How long the machine has been continuously at or above the thermal ceiling.
    /// Zero when it is below it, which is what the governor reads as "not sustained".
    private func hotForSecond() -> Int {
        guard let hotSince else { return 0 }
        return max(0, Int(Date().timeIntervalSince(hotSince)))
    }

    private func makeSnapshot() -> RuntimeSnapshot {
        var thermal = readThermal()
        // Staleness: isCelsiusStale is true when the last good celsius read is >30s old.
        if thermal.celsius != nil {
            thermal.isCelsiusStale = lastThermalAt.map { Date().timeIntervalSince($0) > 30 } ?? false
        } else {
            thermal.isCelsiusStale = false  // sensor simply unavailable, not stale
        }

        return RuntimeSnapshot(
            isAwakeHeld: isHeld,
            isAssertionActive: assertion.isActive,
            isClamshellActive: isClamshellActive,
            mode: mode,
            startedAt: startedAt,
            expiresAt: expiresAt,
            activeLease: registry.active.map(\.display),
            battery: readBattery(),
            thermal: thermal,
            lastStopReason: lastStopReason,
            health: health,
            blockedBy: safetyLock,
            isAutoWatchOn: isAutoWatchOn,
            isUserPaused: isUserPaused,
            agentSession: agentSession,
            usage: usage,
            hotSinceSecond: hotSince == nil ? nil : hotForSecond(),
            // Stamped by the reader in `snapshot`, never here. A value written on the
            // queue could only ever say "not stalled", because a stalled queue is by
            // definition not running this line.
            isStalled: false,
            physicalLid: lastLid ?? ClamshellStateReader.shared.read(),
            foreignBlockerCount: cachedForeignBlockerCount,
            isGuardOverrideOn: isGuardOverrideOn,
            isClamshellArmed: isClamshellArmed,
            memory: memoryReading,
            isSessionReadStale: isSessionReadStale
        )
    }

    /// The single point where the mirror is refreshed and the UI is told to redraw.
    ///
    /// Must only be called from `queue` — it reads queue-confined state. Everything
    /// public that returns state reads what this writes, so a path that mutates without
    /// publishing is a path whose change the menu bar will not see.
    private func publish() {
        let snapshot = makeSnapshot()
        let lease = registry.active
        let setting = self.setting
        let health = self.health

        cacheLock.lock()
        cachedSnapshot = snapshot
        cachedLease = lease
        cachedSetting = setting
        cachedHealth = health
        cacheLock.unlock()

        DispatchQueue.main.async { [onChange] in onChange?(snapshot) }
    }

    private func markTick() {
        cacheLock.lock()
        cachedTickAt = Date()
        cachedTickUptime = ProcessInfo.processInfo.systemUptime
        cacheLock.unlock()
    }
}

/// Carries a sweep across the semaphore in `healthNow`. A plain captured `var` cannot
/// be mutated from an escaping closure under strict-concurrency checking.
private final class ReportBox: @unchecked Sendable {
    var value: HealthReport?
}

/// Carries a session read across the semaphore in `readSessionBounded`, for the same
/// reason `ReportBox` exists: an escaping closure cannot mutate a captured `var`
/// under strict concurrency.
private final class SessionBox: @unchecked Sendable {
    var value: AgentSessionSnapshot?
}

/// Carries a usage read across the semaphore in `readUsageBounded`.
private final class UsageBox: @unchecked Sendable {
    var value: ClaudeUsage?
}

public enum LidCodeError: LocalizedError {
    case helperMissing
    case appNotRunning
    /// The hold itself could not start, so there is nothing for closed-lid mode to protect.
    case holdFailed
    /// The helper reported success but `pmset -g` disagrees.
    case clamshellNotApplied

    public var errorDescription: String? {
        switch self {
        case .helperMissing:
            return "The LidCode helper is not installed. Run Script/install-helper.sh first."
        case .appNotRunning:
            return "LidCode is not running. Open LidCode.app, or use `lidcode -- <command>`."
        case .holdFailed:
            return "Could not keep the Mac awake — macOS refused the power assertion. Try again, or restart LidCode."
        case .clamshellNotApplied:
            return "The helper reported success but the Mac still sleeps on lid close. Reinstall the helper."
        }
    }
}
