# Review-fix report 2 — reliability-and-mcp (19-10-26)

Fixes every item in `reliability-and-mcp_review2_19-10-26.md` (a verification review of the Amendment 2 fix pass): Critical #1, High #2, Medium #3–#6, and every Low item. Design decisions (hand-off ordering, never-zero-copies contract, decode tolerance) were specified by the orchestrator; see "Amendment 3" appended to `reliability-and-mcp_PLAN_19-10-26.md` for the full rationale. This report is the item→fix→test mapping.

**Gate:** `swift build && swift test` — build clean, **621 tests, 0 failures, 0 unexpected**.

**Repo:** `/Users/princewagan/lidcode`, branch `main`. Not committed/pushed. No real `/Applications/LidCode.app`, LaunchAgent, `launchctl`, `~/.lidcode`, `~/.local/bin`, or `~/.claude.json` touched. All new/changed tests use injected scratch paths/fakes.

## Critical

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 1 | `launchctl` failure treated as success — `ShellCommand.run(...) != nil` is true even for a failed call (exit 113 on an unloaded job, empty stdout); hand-off exited into a job that did not exist, zero copies forever | New `ShellCommand.runStatus` reports the real exit status. New pure `LaunchctlOutcome.confirmedPid(exitStatus:stdout:)` (requires exit 0 AND a parsed positive PID from `kickstart -p`) and `.bootstrapSucceeded(exitStatus:)` (requires exit 0). `AppRelaunchAgent` hands off only on a confirmed PID; any failure anywhere keeps the copy running unsupervised | `ShellCommandTest.testRunStatusReportsZeroOnSuccess`, `.testRunStatusReportsNonZeroOnFailureEvenWithOutput`, `.testRunStatusReportsNilStatusOnTimeout`; `LaunchctlOutcomeTest.*` (5 tests) |

## High

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 2 | Changed `AppRequest.clamshell` wire shape breaks the installed (non-symlinked) CLI — missing `keepUntilTimer` key fails to decode; undecodable requests silently answered `.status` | `keepUntilTimer` is now `Bool?` (Swift's synthesized `Decodable` `decodeIfPresent`s an Optional associated value on a missing key); `nil` treated as `true` (CLI's fixed-duration contract) at the `.clamshell` consumption site. New `Wire.decodeRequestOrFailure(from:)` replaces the silent `?? .status` fallback with explicit `.failed(...)` | `WireProtocolCompatibilityTest.testClamshellRequestDecodesWithoutKeepUntilTimerKey`, `.testClamshellRequestStillDecodesWithExplicitKeepUntilTimer`, `.testDecodeRequestOrFailureReturnsTheRequestOnValidInput`, `.testDecodeRequestOrFailureReturnsFailedForGarbageInput`, `.testDecodeRequestOrFailureReturnsFailedForEmptyInput` |

## Medium

| # | Review item | Fix | Test(s) |
|---|---|---|---|
| 3 | `isClamshellKeepUntilTimer` memory-only — lost on any relaunch (watchdog/KeepAlive/MCP restart included) | New `Setting.isClamshellKeepUntilTimer` (`decodeIfPresent`, default `false`); persisted in `persistLocked()` beside `isClamshellArmed`; restored in `start()`'s persisted-hold-restore block | `ClamshellArmedSettingTest.testClamshellKeepUntilTimerDefaultsToFalse`, `.testClamshellKeepUntilTimerRoundTripsThroughJson`, `.testOlderFileWithoutKeepUntilTimerKeyDecodesToDefault`; `AutoOffWhenDoneTest.testStartRestoresKeepUntilTimerOptOutAlongsideArmedIntent` |
| 4 | Stale session data counted as "done" for auto-off — a reader wedged mid-job disarmed closed-lid protection 90s after going stale, while the job was still running | New `if isSessionDataTooStaleToTrust { allSessionsFinishedSince = nil }` branch, checked before the work/no-work branches — freezes the auto-off clock (never starts, never advances, never disarms) while data is untrustworthy; resumes normally once a fresh read lands | `BoundedSessionReadTest.testStaleSessionDataFreezesAutoOffClockRatherThanDisarming`, `.testAutoOffResumesNormallyOnceStaleDataClears` |
| 5 | Hand-off ordering + possible 10s relaunch loop — `model.start()` ran (binding the socket, restoring a hold, arming lid mode) BEFORE the hand-off decision; a supervised copy losing the lock `_exit(1)`'d, retrying every `ThrottleInterval` forever | `AppRelaunchAgent.reconcile` now runs synchronously, before `SingleInstanceGuard.enforceOrExit()` and `model.start()`. `SingleInstanceGuard.enforceOrExit()` always `exit(0)` on losing the lock, never `_exit(1)` | Ordering/exit-code change lives in `LidCodeApp` (no test target); the underlying confirmed-PID and lock primitives it depends on are covered by `LaunchctlOutcomeTest` and `SingleInstanceLockTest` (pre-existing, re-verified) |
| 6 | Relaunch cap double-counts one double-stall — a genuine queue+main double stall consumed 2 `RelaunchLimiter` slots for 1 relaunch episode | New `hasConsumedRelaunchSlotThisEpisode` flag shared by `fireConfirmedStall`/`fireConfirmedMainThreadStall` via `tryConsumeRelaunchSlotForThisEpisode()`; resets only once both queue and main are confirmed healthy | `WatchdogRelaunchTest.testDoubleStallConsumesOnlyOneRelaunchCapSlot` |

## Low

| Item | Fix | Test(s) |
|---|---|---|
| Log flooding ("main-thread relaunch deferred" every 15s) | Logs once per deferral episode (`hasLoggedMainThreadDeferThisEpisode`) | Covered implicitly by `WatchdogRelaunchTest.testMainThreadStallDefersRelaunchWhileClosedLidProtectionIsActive` (asserts the deferred path behaves correctly across multiple sweeps); no dedicated log-count assertion added |
| Usage-refresh leaks a thread per hang | `AIUsageCollector.collectBounded`'s race now carries an in-flight guard (`isOperationInFlight`), cleared only when the real operation finishes — a retry while one is still physically running is skipped entirely | `AIUsageCollectorTest.testSecondCallIsSkippedWhileAFirstOperationIsStillPhysicallyRunning`, `.testGuardClearsOnceTheFirstOperationFinishes` |
| Force Restart race (`launchctl kickstart -k` vs `quitApp()`) | Supervised `restartApp()` now `model.shutdown()` then `exit(1)` directly — no second racing process | No automated test (`LidCodeApp`, no test target); reviewed by inspection |
| KeepAlive restarts aren't limited — crash-loop at startup relaunches every 10s forever | New `StartupLoopGuard` (persisted, >5 launches/60s without reaching healthy = crash loop → clean `exit(0)`); wired at the top of `applicationDidFinishLaunching`, scoped to the installed bundle only | `StartupLoopGuardTest.*` (5 tests) |
| Newer CLI/MCP vs older app — `isTimedOutFinish` non-optional synthesized decoding fails whenever any session exists | Hand-written `AgentSessionInfo.init(from:)`; `isTimedOutFinish` is `decodeIfPresent`'d, default `false` | `AgentStatusEnumTest.testAgentSessionInfoDecodesWithoutIsTimedOutFinishKey`, `.testAgentSessionInfoRoundTripsIsTimedOutFinishWhenPresent` |
| Alert gaps — `lidEnded`/auto-off alerts skip the ring; `.lidEnded` never produced | New `AlertMonitor.record(_:)`; `stopLocked(.timerExpired)` and the auto-off disarm branch both record a `.lidEnded` event alongside their existing `onAlert` call | `AlertMonitorTest.testRecordAddsAnEventDirectlyToTheRingMostRecentFirst`; `SessionTimerTest.testExpiredTimerWithClamshellActiveRecordsALidEndedAlert`; `AutoOffWhenDoneTest.testAutoOffDisarmsClamshellAfterGraceWhenAllSessionsFinish` (extended) |
| Dev-only: `open -n` on a directory for a `.build` binary; doc said `"$1"`, code used `"$2"` | Execs the raw executable directly for a non-`.app` bundle instead of `open -n`; doc comment corrected to `"$2"` (matching the script) | No automated test (`LidCodeApp`, no test target); reviewed by inspection |

## Deferred / documented gaps

- Lid-ending-soon can still re-fire once after a relaunch that preserves the same live deadline (`AlertMonitor`'s `hasWarnedLidEndingSoon`/`lastExpiresAtSeen` are in-memory only, unlike the now-persisted usage-dedupe state and `isClamshellKeepUntilTimer`). A one-time, non-safety-affecting duplicate notification — not fixed in this pass.
- `AppRelaunchAgent.reconcile`'s full branching (including the new hand-off-ordering and confirmed-PID logic) has no direct test — `LidCodeApp` has no test target. Its decision primitives (`LaunchctlOutcome`, `LaunchSupervision`, `SingleInstanceLock`) are each unit-tested in isolation; the sequencing itself was verified by code inspection against the review's own reproduction notes.

## Touched files

**Sources (`LidCodeKit`):**
- `Power/ShellCommand.swift` — `runStatus` (Critical #1)
- `Runtime/LaunchSupervision.swift` — `LaunchctlOutcome` (Critical #1)
- `Runtime/StartupLoopGuard.swift` — new (Low)
- `Runtime/LidCodeRuntime.swift` — Medium #3, #4, #6, Low (log-once, `.lidEnded` recording)
- `Runtime/AlertMonitor.swift` — `record(_:)` (Low)
- `Ipc/SocketProtocol.swift` — `keepUntilTimer: Bool?`, `decodeRequestOrFailure` (High #2)
- `Model/Setting.swift` — `isClamshellKeepUntilTimer`, `startupLaunchHistory` path (Medium #3, Low)
- `Session/AIUsageCollector.swift` — in-flight guard (Low)
- `Session/AgentSession.swift` — hand-written `AgentSessionInfo.init(from:)` (Low)

**Sources (`LidCodeApp`):**
- `AppRelaunchAgent.swift` — confirmed-PID hand-off (Critical #1)
- `LidCodeApp.swift` — hand-off ordering, `SingleInstanceGuard` call, Force Restart determinism, startup crash-loop guard wiring (Medium #5, Low)
- `SingleInstanceGuard.swift` — always `exit(0)` on losing the lock (Medium #5)
- `MainThreadWatchdogRelauncher.swift` — dev-only path fix (Low)
- `AppModel.swift` — `.clamshell` handler's `keepUntilTimer ?? true`, `decodeRequestOrFailure` wiring (High #2)

**Tests:**
- `ShellCommandTest.swift`, `AgentSessionTest.swift`, `ClamshellArmedSettingTest.swift`, `BoundedSessionReadTest.swift`, `WatchdogRelaunchTest.swift`, `SessionTimerTest.swift`, `AutoOffWhenDoneTest.swift`, `AlertMonitorTest.swift`, `AIUsageCollectorTest.swift` — extended
- `LaunchctlOutcomeTest.swift`, `WireProtocolCompatibilityTest.swift`, `StartupLoopGuardTest.swift` — new

**Plan:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` — "Amendment 3" appended.
