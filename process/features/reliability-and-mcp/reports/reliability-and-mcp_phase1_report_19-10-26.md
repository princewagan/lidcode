# Phase 1 — Never-Stuck — Completion Report

**Plan:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` (§1.1–§1.7)
**Date:** 2026-10-19
**Gate:** `swift build && swift test` — both exit 0.

## Gate evidence

```
swift build  → Build complete! (0.18s)
swift test   → Test Suite 'All tests' passed at 2026-10-19 11:12:11.292.
               Executed 529 tests, with 0 failures (0 unexpected) in 62.683 (62.722) seconds
```

## §1.1–§1.5 checklist

| Item | Status | Notes |
|---|---|---|
| Bound session/title/warp-db read (§1.1) | Done | `AgentSessionReading` protocol added to `AgentSessionReader.swift`; `LidCodeRuntime.sessionReader` type is now the protocol. New `fileReaderQueue` (concurrent) + `readSessionBounded(isWarpEnabled:)` race a `DispatchSemaphore` against `sessionReadTimeoutSecond` (20s = 4×tick). A timed-out/still-running read falls back to the last known-good `agentSession` and sets `isSessionReadStale`. This bounds the *entire* `readAgentSession()` call, which is what internally performs the warp.log tail, `AITitleReader` reads, and the warp.sqlite query — one bounded call, not three separately bounded sub-reads, matching the plan's actual design (the plan bounds the outer call, not each inner filesystem op). |
| `ClaudeUsageReader.read()` bounded (§1.1 step 6) | Done | New injectable `readUsage` closure (default `{ ClaudeUsageReader.read() }`) + `readUsageBounded()`, same semaphore/timeout shape, reusing `fileReaderQueue`. On timeout, `usage` carries forward unchanged (honest "stale", not "unavailable" — `ClaudeUsage.isStale` still ages correctly off the old `fetchedAt`). |
| `MemoryReader.read()` (§1.1 step 7) | Confirmed, no change | Read `Sources/LidCodeKit/Power/MemoryReader.swift`: every subprocess call already goes through `ShellCommand.run(..., timeoutSecond: 2)`. Already bounded by the existing pattern; left untouched per the plan's own instruction to confirm rather than touch speculatively. |
| `AppModel.refreshUsage()` flag-safe (§1.2) | Done | Rewritten with `defer` that always clears `isRefreshingUsage` via a generation-guarded hop to the main actor, regardless of cancellation/timeout/nil result. New `AIUsageCollector.collectBounded(_:previous:timeoutSecond:now:)` (default 20s) races the real `collect(...)` call against a `Task.sleep` deadline inside `withTaskGroup`; `refreshUsage()` calls it instead of the raw `collect`. |
| Menu-bar glyph never blank (§1.3) | Done | `MenuBarContent.init`'s `show*` flags now read from `setting.menuBarShow*` (previously hardcoded `false`/`true`, never wired back — the actual root cause of the "it says every toggle is off" symptom). Added a structural fallback in `applyStatusBar`: `hasAnyVisibleContent` computed from every optional element, and the base state icon draws whenever `showIcon || !hasAnyVisibleContent` — so a blank glyph is now structurally unreachable regardless of settings or stale usage data. |
| Watchdog + confirmed-stall relaunch (§1.4) | Done | `checkForStall()` now tracks `stallConfirmCount`, incrementing on every stalled 15s sweep and resetting on recovery; `onConfirmedStall` fires exactly once per episode at the 3rd consecutive stalled sweep (~90s total). New `LidCodeRuntime.onConfirmedStall` callback (AppKit-free, as designed — `LidCodeKit` cannot relaunch anything itself). Wired through `AppModel.onNeedsRestart` → `AppDelegate.restartApp()` (the same code path already exercised by the existing manual "Force Restart" menu item). **No main-thread heartbeat was added** — the plan (§1.4, as written and approved) specifies only runtime-tick staleness checked from the independent `watchdogQueue`, confirmed over 3 sweeps; it does not describe a separate main-thread heartbeat mechanism anywhere in Phase 1. I did not invent one, to avoid adding undocumented scope. If a main-thread heartbeat is actually wanted, that needs an explicit plan update before I implement it. |
| Crash-relaunch LaunchAgent (§1.5) | Done, not installed | New `Sources/LidCodeApp/AppRelaunchAgent.swift` (install-time wrapper: reads `Bundle.main`, writes `~/Library/LaunchAgents/com.lidcode.app.plist`, shells to `launchctl`) delegating the testable logic to new `Sources/LidCodeKit/Runtime/LaunchAgentPlist.swift` (`build(label:executablePath:)`, `hasChanged(_:at:)`). New `Sources/LidCodeApp/SingleInstanceGuard.swift` (`enforceOrExit()`), wired at the very top of `applicationDidFinishLaunching` — but **after** the `--render-preview` early return, since `GATES.md`'s own manual verification step runs `swift run LidCodeApp --render-preview ...` while the real app may already be running (resolves plan open question #3). Per explicit task instruction, `AppRelaunchAgent.install()`/`SingleInstanceGuard.enforceOrExit()` were **not run against the real environment** — no LaunchAgent was bootstrapped into `~/Library/LaunchAgents`, and `/Applications/LidCode.app` was never quit, replaced, or relaunched. The pure plist-building/change-detection logic is unit-tested against a temp file in `Tests/LidCodeKitTest/LaunchAgentPlistTest.swift` (4 tests: exact `KeepAlive`/`RunAtLoad` shape, first-install-always-changed, unchanged-skips, upgrade-changes-path). |
| `RuntimeSnapshot.isSessionReadStale` plumbing | Done | New optional-defaulted `Bool` field on `RuntimeSnapshot`, `decodeIfPresent`-backed for cross-version back-compat, populated from `makeSnapshot()`. No UI affordance wired yet (explicitly out of scope per plan). |

## Tests added (§1.6)

- `Tests/LidCodeKitTest/BoundedSessionReadTest.swift` — `testBlockingReaderDoesNotStallTick`, `testSessionReadRecoversAfterTimeout` (the exact "fake reader that blocks must not stall the tick" test the DECISIONS section calls out).
- `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` — `testConfirmedStallFiresOnceAfterThreeSweeps`, plus an added `testRecoveredTickResetsTheConfirmationCount` regression guard.
- `Tests/LidCodeKitTest/AIUsageCollectorTest.swift` — extended with 3 `collectBounded` tests (timeout-returns-nil, finishes-in-time, production-entry-point fast path). Per the plan's own "Decision for EXECUTE: prefer (a)" note, this used `AIUsageCollector.collectBounded` moved into `LidCodeKit` rather than a new `LidCodeApp` test target.
- `Tests/LidCodeKitTest/LaunchAgentPlistTest.swift` — 4 tests, added beyond the plan's explicit §1.6 list, to satisfy "test it with injected paths/fakes" for the LaunchAgent install code without touching the real filesystem path or `launchctl`.
- `Tests/LidCodeKitTest/RuntimeCacheTest.swift` — unchanged; re-run and still green, confirming the `sessionReader` protocol-type change didn't disturb existing coverage.

Timing note: `BoundedSessionReadTest`'s two tests each take ~20s (the real `sessionReadTimeoutSecond` is `tickIntervalSecond(5) × 4 = 20s`, not the ~10s the plan's illustrative example implied), so they are correct but slow. Full suite: 529 tests in ~63s.

## Manual verification (§1.6, deferred)

Per the task's explicit guardrail, `/Applications/LidCode.app` was not quit/replaced/relaunched and no LaunchAgent was installed — so the manual checks requiring a running built app (blank-glyph toggle-and-relaunch check; the `SIGSTOP`/`SIGCONT` watchdog smoke test) were **not performed** in this phase and remain for Phase 4's live-verification checklist, which already owns them per the plan.

## Deviations from the plan text

1. **`collectBounded` test seam** — plan sketch wrote the timeout race as a `private static` free function inline in `AppModel`; implemented instead as `AIUsageCollector.collectBounded(timeoutSecond:operation:)` (internal, non-`private`) plus a public convenience overload, so the race itself is unit-testable without faking a slow Codex session directory on disk. Behavior at the call site is identical.
2. **`AppRelaunchAgent` split** — the plan's sketch is one self-contained `install()`. Split the pure plist-build/change-detection logic into `LidCodeKit/LaunchAgentPlist`, called by the thin `AppRelaunchAgent.install()` side-effect wrapper. Production behavior and the touchpoint file (`Sources/LidCodeApp/AppRelaunchAgent.swift`) are unchanged from the plan's intent; this only adds a unit-testable seam, consistent with the task's explicit "test it with injected paths/fakes" instruction.
3. **`sessionReaderQueue` → `fileReaderQueue` rename** — done exactly as the plan directed in §1.1 step 6 ("rename to `fileReaderQueue` is preferred").
4. **No main-thread heartbeat** — flagged above; not in the approved plan's Phase 1 text, not implemented without a plan update.

## Touched files

- `Sources/LidCodeKit/Session/AgentSessionReader.swift` — new `AgentSessionReading` protocol + conformance.
- `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift` — `sessionReader`/`readUsage` as protocol/closure, `fileReaderQueue`, `sessionReadTimeoutSecond`, `readSessionBounded`/`readUsageBounded`, `isSessionReadStale`, `onConfirmedStall`, `stallConfirmCount`, rewritten `checkForStall()`, `checkForStallForTest()` seam, `SessionBox`/`UsageBox`.
- `Sources/LidCodeKit/Model/AwakeState.swift` — new `RuntimeSnapshot.isSessionReadStale`.
- `Sources/LidCodeKit/Session/AIUsageCollector.swift` — new `collectBounded`.
- `Sources/LidCodeKit/Runtime/LaunchAgentPlist.swift` — new file.
- `Sources/LidCodeApp/AppModel.swift` — `refreshUsage()` rewritten, `onNeedsRestart`, `runtime.onConfirmedStall` wiring.
- `Sources/LidCodeApp/LidCodeApp.swift` — fixed hardcoded `show*` flags, blank-glyph fallback, `SingleInstanceGuard`/`AppRelaunchAgent`/`onNeedsRestart` wiring in `applicationDidFinishLaunching`.
- `Sources/LidCodeApp/AppRelaunchAgent.swift` — new file.
- `Sources/LidCodeApp/SingleInstanceGuard.swift` — new file.
- `Tests/LidCodeKitTest/BoundedSessionReadTest.swift` — new file.
- `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` — new file.
- `Tests/LidCodeKitTest/LaunchAgentPlistTest.swift` — new file.
- `Tests/LidCodeKitTest/AIUsageCollectorTest.swift` — extended.

No commits were made; the worktree is left uncommitted per instruction.
