# Review-fix report — reliability-and-mcp (19-10-26)

Fixes every Critical/High/Medium/Low item in `reliability-and-mcp_review1_19-10-26.md`, before the Phase 4 install. Design decisions (auto-off contract, launch ownership) were specified by the orchestrator; see "Amendment 2" appended to `reliability-and-mcp_PLAN_19-10-26.md` for the full rationale. This report is the item→fix→test mapping requested in the EXECUTE brief.

**Gate:** `swift build && swift test` — build clean, **590 tests, 0 failures**.

**Repo:** `/Users/princewagan/lidcode`, branch `main`. Not committed/pushed. No real LaunchAgent bootstrapped, no `/Applications/LidCode.app` touched, no real `~/.claude.json` touched, per the EXECUTE brief's constraints. All new/changed tests use injected scratch paths/fakes (temp files for `RelaunchLimiter`, `AlertMonitor`, `SingleInstanceLock`; no real `~/.lidcode`, `~/Library/LaunchAgents`, or `launchctl` invocation anywhere in the test target).

## Critical

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 1 | Auto-off removes lid protection the user asked for (no `hasSeenWorkSinceArm` gate, ignores leases/blocked sessions/opt-out) | `hasSeenWorkSinceArm` (reset on every arm) gates the grace clock; "work" now includes `.blocked` sessions (`AgentSessionSnapshot.blockedCount`, new) and non-process leases; explicit `keepUntilTimer` opt-out threaded through `setClamshell`/CLI `--auto-off-when-done`/MCP `keep_until_timer` | `AutoOffWhenDoneTest.testArmingWithNoWorkYetDoesNotStartTheGraceClockUntilWorkIsSeen`, `.testBlockedSessionDefersAutoOff`, `.testLiveNonProcessLeaseDefersAutoOff`, `.testKeepUntilTimerOptOutNeverAutoOffs`, `.testFlappingSessionWithinGraceWindowDoesNotTripAutoOff` |

## High

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 2 | Main-thread watchdog can kill the app mid-install (admin prompt); any relaunch with lid shut risks a sleep gap | `LidCodeRuntime.pauseMainThreadWatchdog`/`resumeMainThreadWatchdog` wired around `HelperInstaller.install()`'s `NSAppleScript` call; main-thread-stall relaunch deferred while `isClosedLidProtectionActive` (re-checked every sweep); queue-stall path still relaunches regardless of the lid | `WatchdogRelaunchTest.testPauseMainThreadWatchdogSuppressesConfirmationUntilResumed`, `.testMainThreadStallDefersRelaunchWhileClosedLidProtectionIsActive`, `.testMainThreadStallFiresOnceDeferConditionClears` |
| 3 | Bounded reads leak a blocked thread per tick; no real in-flight guard; frozen `.running` snapshot can keep the Mac awake for hours | `isSessionReadInFlight`/`isUsageReadInFlight` actually block a second concurrent read; `pendingSessionResult`/`pendingUsageResult` hand off a late result to the next tick instead of discarding it; wait lowered to 2s; `isSessionDataTooStaleToTrust` (3-minute threshold) excludes stale `.running`/`.blocked` sessions from the keep-awake/auto-off predicate | `BoundedSessionReadTest.testInFlightReadIsNeverDuplicatedAcrossMultipleStalledTicks`, `.testSessionReadRecoversAfterTimeout` (rewritten), `.testStaleSessionDataStopsCountingTowardKeepAwakeAfterThreshold` |
| 4 | `collectBounded` does not bound a blocking (non-cooperating) hang — `withTaskGroup` awaits the loser at scope exit | Rewritten as `withCheckedContinuation` + two `Task.detached` + lock-guarded `resumeOnce`; neither task is ever awaited by this function | `AIUsageCollectorTest.testCollectBoundedDoesNotWaitOutABlockingNonCooperatingOperation` (uses `Thread.sleep`, not `Task.sleep` — the exact gap the review called out in the old test) |
| 5 | LaunchAgent plist implies `RunAtLoad` via `KeepAlive`; the running/`open -n`'d copies were never actually launchd-supervised; a content change made a supervised copy bootout itself | `LaunchAgentPlist.build` now `RunAtLoad: true`, `ThrottleInterval: 10`, `LimitLoadToSessionType: Aqua`; `AppRelaunchAgent.reconcile(isSupervised:)` is the single ownership decision point — only acts on `/Applications/LidCode.app`, never bootout/bootstraps from a supervised copy, hands off (`kickstart` then exit) from an unsupervised one when already installed, bootstraps+hands-off on first install, falls back to staying unsupervised if `kickstart` fails | `LaunchAgentPlistTest.testBuildProducesTheExactCrashOnlyKeepAliveShape` (updated), `LaunchSupervisionTest.*` (new). `AppRelaunchAgent.reconcile`'s branching itself has no test target (`LidCodeApp` has none) — documented gap |

## Medium

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 6a | Both copies can exit (`NSRunningApplication` race) | `SingleInstanceLock` — kernel-arbitrated `flock(LOCK_EX\|LOCK_NB)` with a 3s retry, replacing the enumeration | `SingleInstanceLockTest.testFirstAcquirerSucceedsAndSecondIsRefused`, `.testSecondAcquirerSucceedsAfterTheFirstReleases`, `.testReleaseIsIdempotentAndSafeWithoutAPriorAcquire` |
| 6b | `MainThreadWatchdogRelauncher`'s `sleep 2` doesn't wait for the old pid to exit; bundle path string-built into `-c` | `kill -0` pid-wait loop (SIGKILL after 10s timeout), bundle path passed as a positional arg (`"$2"`), never interpolated; supervised path is now `_exit(1)` with no detached shell at all | No automated test (requires a real process to wait on); reviewed by inspection. `restartApp()`'s own pid-wait loop (Force Restart) was already correct before this pass and is unchanged |
| 7 | No relaunch cap; stall timing uses wall clock (sleep-spanning false positives) | `RelaunchLimiter` (3/hour, persisted, denied attempts not recorded); `cachedTickUptime`/`lastMainBeatUptime` (`ProcessInfo.systemUptime`-based) drive the watchdog's confirm-count math instead of `Date`; `recoverAfterWake()` resets watchdog counters | `WatchdogRelaunchTest.testRelaunchCapStopsFiringPastMaxPerHour`; `RelaunchLimiterTest.*` (4 tests) |
| 8a | `AlertMonitor`: critical fires without inserting the warn key → warn refires next tick | Critical branch now inserts both `:critical` and `:warn` keys | `AlertMonitorTest.testCriticalFiringAlsoSuppressesASubsequentWarnFiring` |
| 8b | `warnedUsageKey` in-memory only — relaunch re-fires already-crossed warnings | Persisted to `~/.lidcode/alert-usage-dedupe.json` (injectable path) | `AlertMonitorTest.testUsageDedupeStatePersistsAcrossSeparateMonitorInstances` |
| 8c | Lid-ending-soon fires on any timed hold, even with lid mode off; hardcoded lead minutes in the message; not re-armed on extension | Gated on new `isLidProtectionActive` param; message uses real remaining minutes; re-arms on any `expiresAt` change (`lastExpiresAtSeen`), not just a clear-to-nil | `AlertMonitorTest.testLidEndingSoonNeverFiresWhenLidProtectionIsNotActive`, `.testLidEndingSoonMessageUsesRealRemainingMinutesNotConfiguredLead`, `.testLidEndingSoonReArmsWhenDeadlineIsExtendedWithoutClearing` |
| 8d | Session alerts fire falsely on a 600s-timeout demotion | New `AgentSessionInfo.isTimedOutFinish`, set by both demotion sites (`AgentSessionReader`, `NativeSessionReader`); `sessionCompleted` requires `!isTimedOutFinish` | `AlertMonitorTest.testSessionCompletedDoesNotFireForATimeoutDemotion`, `.testSessionCompletedStillFiresForARealFinish` |
| 9a | `open -n` against a hung (not dead) copy does nothing — restart can't recover "not responding" | `lidcode_restart_app` now `pkill -f` the installed executable path before `open -n` | No automated test (shells out for real); reviewed by inspection — `McpServerTest` does not exercise this path since `/Applications/LidCode.app` does not exist in CI |
| 9b | `structuredContent: null` sent instead of omitted | Key omitted entirely when `json == .null` | `McpServerTest.testStructuredContentKeyIsOmittedWhenToolHasNoJson` |
| 9c | `lidcode_lid`'s "Omit for an indefinite hold" is false (default is 1h) | Description corrected; `keep_until_timer` documented | Covered by existing `McpServerTest.testToolsListReturnsAllEightTools` (schema shape); wording itself not independently asserted |
| 9d | `recentAlert` is a `queue.sync` — blocks behind a stalled queue | `AlertMonitor` gets its own `ringLock`; `recentAlert` calls it directly, no `queue.sync` | Implicit in every `AlertMonitorTest.recent(...)` call succeeding without a runtime; no dedicated stall-blocking regression test (would require a real wedged queue) |
| 9e | Alerts returned oldest-first, documented most-recent-first | `AlertMonitor.recent(limit:)` reverses the suffix | `AlertMonitorTest.testRecentReturnsMostRecentEventFirst` |

## Low

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| L1 | `onConfirmedMainThreadStall` set after `runtime.start()` started the watchdog | Reordered in `applicationDidFinishLaunching`: both callbacks wired before `model.start()` | No automated test (requires the real `AppDelegate`/AppKit lifecycle); reviewed by inspection |
| L2 | `AppRelaunchAgent.install()` ran two blocking `launchctl` calls on main | `AppRelaunchAgent.reconcile(isSupervised:)` invoked via `DispatchQueue.global(qos: .utility).async`, never on main; `restartApp()`'s `launchctl kickstart -k` also moved off main | No automated test (main-thread-blocking is an integration property); reviewed by inspection |
| L3 | `lidcode set --lid-ending-lead 15` parsed as 15 seconds → 0 → clamped to 1 minute | Bare integer now parsed as minutes directly; unit-suffixed strings (`"15m"`, `"1h"`) still go through `parseSecond`/60 | No automated test — `LidCodeCli` has no test target (pre-existing constraint); reviewed by inspection |

## Confirmed-OK items (unchanged, re-verified still true)

Normal Quit exits 0 (no agent relaunch); Force Restart works; launch-time sweeps safe; watchdog/auto-off state queue-confined or locked; glyph fallback matches drawing; Codex `task_complete.error` mapping ignores null error; MCP stdout clean, `SO_RCVTIMEO` bounds socket reads, malformed lines → `-32700`, ids round-trip. All still hold — covered by the pre-existing test suite, which remains fully green (590/590).

## Deferred / documented gaps

- `AgentSessionReader`'s separate "transcript corroboration" demotion path (distinct from `InternalSession.checkTimeout`) is not wired to `isTimedOutFinish`. Only the two explicit 600s-timeout sites are covered. Flag as a follow-up if that path can also silently demote `.running` → `.finished`.
- Three items (6b's pid-wait script, 9a's `pkill`, L1, L2, L3) have no automated regression test because they require either a real OS-level `launchctl`/process lifecycle, the real `AppDelegate`/AppKit launch sequence, or a CLI test target that does not exist in this project. Each was verified by direct code inspection against the review's own reproduction notes, and the pure/testable half of each (plist shape, supervision predicate, lock semantics, relaunch cap, alert dedupe, lid-ending gating) is unit-tested.

## Touched files

**Sources (`LidCodeKit`):**
- `Runtime/LidCodeRuntime.swift` — auto-off contract (A), watchdog (C), bounded reads (D), alert wiring (E)
- `Runtime/AlertMonitor.swift` — rewritten (E)
- `Runtime/RelaunchLimiter.swift` — new (C)
- `Runtime/LaunchSupervision.swift` — new (B)
- `Runtime/SingleInstanceLock.swift` — new (B)
- `Runtime/LaunchAgentPlist.swift` — plist contract (B)
- `Session/AgentSession.swift` — `blockedCount` (A), `isTimedOutFinish` (E)
- `Session/AgentSessionReader.swift` — `isTimedOutFinish` wiring (E)
- `Session/NativeSessionReader.swift` — `isTimedOutFinish` wiring (E)
- `Session/AIUsageCollector.swift` — `collectBounded` rewrite (D)
- `Ipc/SocketProtocol.swift` — `AppRequest.clamshell(keepUntilTimer:)` (A)
- `Mcp/McpServer.swift` — `structuredContent` omission (E)
- `Mcp/McpTools.swift` — `lidcode_lid`/`lidcode_restart_app` (A, E)
- `Model/Setting.swift` — new `LidCodePath` entries

**Sources (`LidCodeApp`):**
- `LidCodeApp.swift` — launch sequencing, `isSupervised`, `restartApp()` (B, L1, L2)
- `AppRelaunchAgent.swift` — rewritten as `reconcile(isSupervised:)` (B)
- `SingleInstanceGuard.swift` — rewritten on `SingleInstanceLock` (B)
- `MainThreadWatchdogRelauncher.swift` — pid-wait, positional args, supervised fast path (B)
- `HelperInstaller.swift` — pause/resume closures (C)
- `AppModel.swift` — `installHelper()` wiring, `.clamshell` case (A, C)

**Sources (`LidCodeCli`):**
- `main.swift` — `lid` command `--auto-off-when-done`, `--lid-ending-lead` fix (A, L3)

**Tests:**
- `AutoOffWhenDoneTest.swift`, `WatchdogRelaunchTest.swift`, `BoundedSessionReadTest.swift`, `AIUsageCollectorTest.swift`, `AlertMonitorTest.swift`, `McpServerTest.swift` — extended
- `RelaunchLimiterTest.swift`, `LaunchSupervisionTest.swift`, `SingleInstanceLockTest.swift` — new
- `LaunchAgentPlistTest.swift` — updated assertions

**Plan:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` — "Amendment 2" appended.
