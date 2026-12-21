# Phase 2 — Session Truth, Alerts, Auto-Off, Settings UI — Completion Report

**Plan:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` (§2.1–§2.6)
**Task 0 (approved amendment, dropped from plan text):** Phase 1 §1.4, main-thread heartbeat — see amendment note added to §1.4.
**Date:** 2026-10-19
**Gate:** `swift build && swift test` — both exit 0.

## Gate evidence

```
swift build  → Build complete! (0.10s)
swift test   → Test Suite 'All tests' passed at 2026-10-19 11:29:47.450.
               Executed 548 tests, with 0 failures (0 unexpected) in 61.483 (61.517) seconds
```

(548 tests vs Phase 1's 529 — +19 from this session: 7 `WatchdogRelaunchTest` additions for
Task 0, 7 `AlertMonitorTest`, 5 `AutoOffWhenDoneTest`, 2 `NativeSessionTest` Codex-error-mapping
tests. Phase 1's own three new files, 529 total, are included in this count.)

---

## TASK 0 — Main-thread heartbeat (approved amendment)

**Problem:** Phase 1's watchdog (`checkForStall`/`onConfirmedStall`) only detects a wedged
**runtime queue** (`cachedTickAt` staleness). The user-visible freeze — "click the menu bar item
and nothing opens" — is a wedged **main thread/run loop**, which that check cannot see at all:
`queue` can keep ticking perfectly fine while AppKit's main run loop is the thing that is stuck.
Worse, the existing recovery path (`onConfirmedStall` → `Task { @MainActor in
self?.onNeedsRestart?() } }` → `AppDelegate.restartApp()`) is itself main-thread/AppKit code, so
it would never run in exactly the failure mode it exists to fix.

**Fix implemented** (`Sources/LidCodeKit/Runtime/LidCodeRuntime.swift`):
- New injectable `mainScheduler: (@escaping () -> Void) -> Void` init parameter (production
  default: `{ DispatchQueue.main.async(execute: $0) }`), mirroring the `readBattery`/`readThermal`
  injection pattern.
- `checkForStall()` now also posts a heartbeat via `mainScheduler` every 15s sweep and records
  the answer in a lock-guarded `lastMainBeatAt` (same `NSLock` pattern as `cachedTickAt`). If the
  main thread does not answer for `stallAfterSecond` (60s) across three consecutive confirmed
  sweeps (~90s, mirroring the queue-stall threshold exactly), a new
  `onConfirmedMainThreadStall: (() -> Void)?` fires — **synchronously on `watchdogQueue`**, no
  `@MainActor` hop, no AppKit call.
- Safety net for the *original* queue-stall path: `scheduleQueueStallEscalation()` /
  `performQueueStallEscalationCheck()` schedule a 15s-later check after `onConfirmedStall` fires;
  if the tick is *still* stalled at that point (proof the `@MainActor` hop never ran — e.g. both
  stalls share a root cause), it forces `onConfirmedMainThreadStall?()` too.
- `Sources/LidCodeApp/MainThreadWatchdogRelauncher.swift` (new file): plain Foundation (`Process`,
  `exit`, no AppKit). Captures `Bundle.main.bundleURL.path` once at process launch. On
  `relaunchAndExit(reason:)`: spawns a detached `/bin/sh -c 'sleep 2; /usr/bin/open -n "<bundle
  path>"'`, then calls `exit(1)` — non-zero, so the Phase 1 LaunchAgent
  (`KeepAlive.SuccessfulExit = false`) is a second, independent relaunch path if the spawn itself
  fails. `SingleInstanceGuard` (already in place from Phase 1) stops the two paths from ever
  producing two running copies.
- `AppModel.onMainThreadStall(_:)` (new `nonisolated` method) wires `runtime.onConfirmedMainThreadStall`
  directly — bypassing `@MainActor` on purpose, since that assumption is exactly what this path
  must not make. Wired in `LidCodeApp.swift`'s `applicationDidFinishLaunching`.

**Tests** (`Tests/LidCodeKitTest/WatchdogRelaunchTest.swift`, 5 new cases, using an injected
no-op/always-answers `mainScheduler` fake — no real wedged run loop, no real `exit()`):
- `testMainThreadStallFiresOnceAfterThreeSweepsWhenHeartbeatNeverAnswers`
- `testMainThreadStallNeverFiresWhenHeartbeatAlwaysAnswers`
- `testMainThreadStallRecoveryResetsTheConfirmationCount`
- `testQueueStallEscalatesToMainThreadRelaunchWhenGracefulRestartNeverTookEffect`
- `testQueueStallEscalationDoesNotFireWhenTickHasRecovered`

Plan §1.4 was amended in place with a note describing this (see the plan file — the "Amendment
(approved, added during Phase 2 execution)" paragraph right after the original §1.4 text).

**Deviation:** none from the approved amendment instructions in the orchestrator's prompt. One
addition beyond what was explicitly asked: the queue-stall escalation safety net
(`scheduleQueueStallEscalation`/`performQueueStallEscalationCheck`), added because the prompt
said "make sure the runtime-queue-stall path is also safe if main is busy" — implemented as a
bounded 15s-later check rather than guessing at a different mechanism.

---

## TASK 1 — Phase 2 checklist (§2.1–§2.6)

| Item | Status | Notes |
|---|---|---|
| §2.1 Codex `task_complete.error` → `.error` | Done | `NativeSessionReader.swift`'s Codex `event_msg` branch splits `task_complete` out; `hasError = (payload["error"] as? [String: Any]) != nil` maps to `.error`/`stop_failure` vs `.finished`/`stop`. |
| §2.1 Codex approval → `.blocked` | **Not implemented — deferred, as the plan explicitly permits** | See "Codex approval mapping" section below. |
| §2.2 `AlertMonitor` | Done, with one documented simplification | New `Sources/LidCodeKit/Runtime/AlertMonitor.swift`. `isClamshellActive` parameter and the `lidEnded`-from-`expiresAt` inference were dropped per the plan's own embedded instruction to simplify (§2.2 step 3's parenthetical) — see below. |
| §2.2 7 new `Setting` fields + `SettingPatch` + wiring | Done | `isSessionAlertsOn`, `isUsageAlertsOn`, `isLidEndingAlertOn`, `lidEndingLeadMinute` (1...60, default 10), `usageWarnPercent` (50...99, default 80), `usageCriticalPercent` (60...100, default 95, kept > warn by `normalized()`), `isLidOffWhenDoneOn` (default on, per the approved decision summary). |
| §2.2 `tick()` wiring, dedupe, log/onAlert | Done | Alert evaluation runs once per tick, right after the timer-expiry early-return block (so `expiresAt` is live-or-nil by then), gated per-kind by the matching toggle. |
| §2.2 `recentAlert(limit:)` + `AppRequest.alerts`/`AppResponse.alertLog` + `lidcode alerts` | Done | `queue.sync` accessor (same documented CLI-socket-handler exception as `recentLog`/`activeLease`). |
| §2.3 Auto-off-when-done | Done | New `allSessionsFinishedSince` ivar + `autoOffGraceSecond = 90`; placed between the auto-arm block and the `guard isHeld || isClamshellActive` line, exactly as specified. |
| §2.4 4 Settings UI toggles | Done | Added to `SettingSection.swift` after the existing "Connect to Warp" toggle. |
| §2.5 Tests | Done | See below. |
| §2.6 Touchpoints | Matches plan, plus 2 new files not in the original table (`MainThreadWatchdogRelauncher.swift` for Task 0; test seams `setClamshellStateForTest`/`backdateAutoOffSinceForTest`/`performQueueStallEscalationCheckForTest` added to `LidCodeRuntime.swift`). |

### Codex approval → `.blocked` mapping — live-verification outcome

**Not completed; shipped without it, as the plan's own fallback instructs.**

Re-ran the plan's grep against the real session corpus, which has grown from the ~500 files cited
in the plan to **700 `.jsonl` files** under `~/.codex/sessions`:

```
grep -ohE '"[a-z_]*approval[a-z_]*"' <all 700 files> | sort -u
→ "approval_policy"
→ "approvals_reviewer"
```

Zero approval-*event* payload types found — only the two config fields the plan already knew
about. I also enumerated every distinct `"type":"..."` value across the corpus (88 matches after
dedup) and found no `exec_approval`, `apply_patch_approval`, or similarly-shaped event.

**Live-trigger attempt:** did not attempt to start an interactive Codex session and force an
approval prompt. This agent session has no interactive terminal to answer a real approval
prompt, and `codex exec`/`codex -- <prompt>` run non-interactively (no approval surface at all)
or require a TTY this environment does not have. Forcing one safely was judged out of scope for
an unattended execution pass rather than attempted and abandoned.

**Decision, per the plan's explicit fallback:** shipped without the approval→`.blocked` mapping.
A Codex session waiting on an approval continues to read as `.running` until the existing 600s
`staleAfterSecond` timeout demotes it to `.finished` — exactly today's (pre-Phase-2) behavior, not
a regression. This gap is carried forward, not silently dropped: a live verification with an
interactive Codex approval prompt is still needed before this mapping can be added.

### `AlertMonitor` — Codex error mapping test fixture used

The anonymized real shape used in
`testCodexTaskCompleteWithErrorFieldMapsToErrorStatus` (`Tests/LidCodeKitTest/NativeSessionTest.swift`)
is a reduced copy of a real line found at
`~/.codex/sessions/2026/09/30/rollout-2026-09-30T07-14-53-*.jsonl`:

```json
{"timestamp": "2026-09-29T23:28:58.436Z", "ordinal": 432, "type": "event_msg",
 "payload": {"type": "task_complete", "turn_id": "01a0ef7c-...", "last_agent_message": null,
             "error": {"message": "You’ve hit your usage limit. Upgrade to Pro ...",
                       "codex_error_info": "usage_limit_exceeded"},
             "started_at": 1790724289, "completed_at": 1790724538, ...}}
```

### `AlertMonitor` simplification (deviation from the plan's literal sketch, matching its own
embedded instruction)

The plan's §2.2 step 3 includes a parenthetical acknowledging its own sketch was wrong and
instructing the executor to revise it: `lidEnded` cannot be correctly inferred inside
`AlertMonitor.evaluate` from `expiresAt` reaching zero, because by the time `tick()` can call
`evaluate` safely (after the timer-expiry early-return has already run), `expiresAt` is always
either still-future or `nil` — never "just expired". Implemented exactly as the plan's own
revision instructs:
- `AlertMonitor.evaluate` only detects and fires `lidEndingSoon` (early warning). It no longer
  takes an `isClamshellActive` parameter (unused by the simplified logic).
- `lidEnded` is fired directly from `LidCodeRuntime.stopLocked(reason: .timerExpired)` — the one
  place that genuinely knows a timer expiry ended closed-lid protection — gated on
  `isClamshellActive` (captured before `setClamshellLocked(false)` runs) and
  `setting.isLidEndingAlertOn`.
- The auto-off-when-done disarm (§2.3) fires its own distinct message ("All sessions finished —
  lid-closed protection turned off") directly via `onAlert?`, also gated on `isLidEndingAlertOn`,
  rather than routing through `AlertMonitor`'s `lidEnded` kind — kept separate because the two
  have different causes and different wording, and conflating them would make the log less useful.
- Did **not** fire `lidEnded` from `applyClamshellLocked`'s manual-off path (`setClamshell(false,
  ...)`), despite the plan's parenthetical mentioning that file as a second emission site. A user
  explicitly turning off closed-lid protection by hand already knows it ended — alerting
  "protection has ended" on every deliberate toggle-off would be notification noise, and
  contradicts the toggle's own label ("**Warn before** lid-closed protection ends", i.e. the
  *unexpected*-ending case). This is a deliberate, documented simplification of an already-hedged
  plan passage, not a silent drop.

### Settings UI — CLI threshold flags (§2.4)

As directed, no new Stepper was added for `lidEndingLeadMinute`/usage percentages. Added CLI flags
to the existing `lidcode set` command (`Sources/LidCodeCli/main.swift`), following the exact
`flagValue(...)`-then-assign pattern already used for every other threshold there:
`--session-alerts on|off`, `--usage-alerts on|off`, `--lid-ending-alert on|off`,
`--lid-ending-lead 15m`, `--usage-warn 80`, `--usage-critical 95`, `--lid-off-when-done on|off`.
New `lidcode alerts [-n 20]` command, modeled on the existing `log` command.

---

## Tests added (§2.5 + Task 0)

- `Tests/LidCodeKitTest/AlertMonitorTest.swift` (new, 7 tests) — pure unit tests against
  `AlertMonitor` directly: session-completed/waiting/errored edge-triggering, usage warn/critical
  dedup + reset-period re-arm, lid-ending-soon fire-once + reset, and a stale-session-key pruning
  regression guard (beyond the plan's explicit list, called for by the Cross-Phase Risks table).
- `Tests/LidCodeKitTest/AutoOffWhenDoneTest.swift` (new, 5 tests) — `testAutoOffDisarmsClamshellAfterGraceWhenAllSessionsFinish`,
  `testAutoOffDoesNotDisarmDuringGraceWindow`, `testAutoOffNeverEngagesWhenSettingIsOff`,
  `testAutoOffDoesNotFightManualHold`, plus one beyond the plan's list
  (`testAutoOffRespectsLidEndingAlertToggleForItsOwnNotification`). Required a new test seam,
  `setClamshellStateForTest(isArmed:isActive:)` (`LidCodeRuntime.swift`), because the real
  clamshell-armed/active state can only otherwise be reached through a round trip to the root
  helper daemon, which is not installed in this (or any CI) test environment — the same reason
  `setAgentSessionForTest` already exists for session state. Also required
  `backdateAutoOffSinceForTest(bySecond:)`, mirroring the existing `backdateHotSinceForTest`
  pattern, so the 90s grace window can be tested in milliseconds.
- `Tests/LidCodeKitTest/NativeSessionTest.swift` (extended, +2) —
  `testCodexTaskCompleteWithErrorFieldMapsToErrorStatus`,
  `testCodexTaskCompleteWithoutErrorFieldStillMapsToFinished`.
- `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` (extended, +5) — Task 0's main-thread-stall
  and queue-stall-escalation tests, listed above.

---

## Touched files (this session: Task 0 + Phase 2)

- `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift` — Task 0 (main-thread heartbeat, escalation
  safety net, `mainScheduler` injection, 3 new test seams); Phase 2 (`alertMonitor`,
  `recentAlert`, tick()-level alert evaluation/dispatch, `allSessionsFinishedSince`/
  `autoOffGraceSecond`, auto-off block in `tick()`, `lidEnded` emission in `stopLocked`, new
  `setClamshellStateForTest`/`backdateAutoOffSinceForTest` test seams).
- `Sources/LidCodeKit/Runtime/AlertMonitor.swift` — new file.
- `Sources/LidCodeKit/Session/NativeSessionReader.swift` — Codex `task_complete` error-field split.
- `Sources/LidCodeKit/Model/Setting.swift` — 7 new fields, defaults, ranges, `normalized()` clamps,
  `decodeIfPresent`-backed decode.
- `Sources/LidCodeKit/Ipc/SocketProtocol.swift` — `AppRequest.alerts`, `AppResponse.alertLog`,
  7 new `SettingPatch` fields + `isEmpty`/`applied(to:)` wiring.
- `Sources/LidCodeApp/AppModel.swift` — `.alerts` case in `handleSync`; `onMainThreadStall(_:)`.
- `Sources/LidCodeApp/LidCodeApp.swift` — wired `model.onMainThreadStall` to
  `MainThreadWatchdogRelauncher.relaunchAndExit`.
- `Sources/LidCodeApp/MainThreadWatchdogRelauncher.swift` — new file (Task 0).
- `Sources/LidCodeApp/View/SettingSection.swift` — 4 new toggles.
- `Sources/LidCodeCli/main.swift` — `alerts` command, `printAlert`, `set` flags, help text line.
- `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` — extended (Task 0).
- `Tests/LidCodeKitTest/AlertMonitorTest.swift` — new file.
- `Tests/LidCodeKitTest/AutoOffWhenDoneTest.swift` — new file.
- `Tests/LidCodeKitTest/NativeSessionTest.swift` — extended.
- `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md` — Task 0
  amendment note added after §1.4.

No commits were made; the worktree is left uncommitted per instruction. `/Applications/LidCode.app`
was not touched, no LaunchAgent was installed/modified, `~/.claude.json` was not touched — all
Phase 4 scope, untouched as instructed.
