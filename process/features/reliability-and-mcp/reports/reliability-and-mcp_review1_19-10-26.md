# Review 1 — pre-install review of Phases 1–3 (19-10-26)

Reviewer: code-reviewer agent, read-only, on the uncommitted diff after Phase 3.
Verdict: do not install until Critical/High items are fixed.

## Critical

1. **Auto-off removes lid protection the user asked for.** `LidCodeRuntime.swift:1681-1699`. Grace clock starts on the first tick with lid on and `hasActiveSession` false; never requires a running session seen since arm; ignores explicit leases (`hasNonProcessLease`), hold mode, timers. Fails: (a) lid on, start Claude 2 min later → already disarmed at 90s; (b) MCP `lidcode_lid {on:true, minutes:120}` manual → turn ends → off 90s later; (c) hook leases / `lidcode -- make` live but transcript quiet >600s → session demoted → off; (d) Warp `.blocked` session not counted. Fix: `hasSeenWorkSinceArm` (reset on arm, set when work seen); defer while running sessions OR blocked sessions OR non-process leases exist; respect an explicit "keep until timer" (manual) intent.

## High

2. **Main-thread watchdog kills the app in normal situations; any relaunch with lid shut sleeps the Mac.** `HelperInstaller.swift:18,58-70` runs `NSAppleScript ... with administrator privileges` synchronously on main — a password prompt open ~90-105s trips the main-thread stall → exit(1) mid-install. `LidCodeHelper/main.swift:125-131` reverts `disablesleep` the instant the socket closes (no grace) → every relaunch opens a 3-5s gap → closed-lid Mac sleeps. Fix: suppress (defer) main-thread relaunch while clamshell active and lid closed; move NSAppleScript off main or flag "main knowingly blocked". (NSMenu tracking / NSAlert do not false-trigger; a single long sleep/wake does not trip it.)

3. **Bounded reads leak a blocked thread per tick; frozen snapshot can keep the Mac awake up to 3h.** `LidCodeRuntime.swift:1445-1483`. `AgentSessionReader.readAgentSession` holds its own NSLock for the whole read (`AgentSessionReader.swift:215-216`), as does `ClaudeUsageReader.read` (`ClaudeUsageReader.swift:198`). Once one read wedges, each tick dispatches another read that blocks on the lock — ~3 threads/min, no in-flight guard (doc comment claims one). `kern.wq_max_constrained_threads: 64` → after ~20 min ShellCommand.readQueue starves (pmset/ioreg/ps time out, lid-on refused, quit fallback never runs). Frozen `.running` snapshot keeps `hasRealWork` true until `maxSessionSecond`. Each tick also blocks `queue` 20s+20s → 40s lag on lid toggles. Fix: one read in flight per reader (queue-confined flag); a late result is stored under a lock for the next tick; wait 1-2s not 20s; when data is stale > a few minutes, stop counting its `.running` sessions toward keep-awake.

4. **`collectBounded` does not bound a blocking hang.** `AIUsageCollector.swift:60-72`. `withTaskGroup` awaits all children even after `cancelAll()`; synchronous FileHandle reads ignore cancellation. Verified by scratch build: timeout won but call returned only when the blocking child finished (4.0s). Test passes only because the fake uses `Task.sleep`. So the `defer` in `AppModel.refreshUsage` (`AppModel.swift:128`) never runs in the hang case. Fix: race via `withCheckedContinuation` + lock-guarded resume-once + two `Task.detached`; never await the loser. Test with `Thread.sleep`.

5. **LaunchAgent does not behave as commented.** `LaunchAgentPlist.swift:16-25`, `AppRelaunchAgent.swift:29-41`. `SuccessfulExit` implies `RunAtLoad` (man launchd.plist) → bootstrap immediately starts a 2nd LidCode (guard exits 0 → launchd treats as done); LidCode now starts at every login; launchd only supervises processes it started — the user-launched instance and every `open -n` relaunch are unsupervised, so "crash relaunches" is false; a plist content change makes a launchd-started copy bootout itself. Fix: decide one launcher.

## Medium

6. **Both copies can exit.** `SingleInstanceGuard.swift:10-16`: two near-simultaneous copies each see the other and both `exit(0)`; launchd won't restart code 0. `MainThreadWatchdogRelauncher.swift:37-39`: `sleep 2` doesn't wait for this pid to exit (restartApp uses `kill -0`). Fix: `flock(LOCK_EX|LOCK_NB)` on `~/.lidcode/app.lock` with a few seconds of retry; wait on pid; `_exit(1)`; pass the bundle path as `"$1"` not string-built shell.

7. **No relaunch cap; stall timing uses wall clock.** `LidCodeRuntime.swift:463-533`. A persistent root cause (hung powerd) → relaunch every ~2 min forever. `Date()` ages advance during sleep while the 15s sweep timer counts awake time only → three sweeps in separate short DarkWakes = false confirmed stall. Fix: on-disk relaunch timestamps, N/hour + backoff; stamp with `ProcessInfo.systemUptime` or sequence-number "was the last ping answered"; reset counters on willSleep/didWake.

8. **AlertMonitor duplicates/mislabels.** `AlertMonitor.swift:99-103`: usage first seen ≥95% → critical fires, next tick warn fires (critical branch must also insert the warn key). `warnedUsageKey` in memory only → every launch/relaunch re-fires warnings already ≥80% (persist keyed by account+window+resetsAt). `AlertMonitor.swift:110-118` + `LidCodeRuntime.swift:1627-1628`: every hold has a deadline (default holdSecond 3600) → "Lid-closed protection ends in 10 minutes" fires 50 min into every automatic hold even with lid mode OFF; "10" hard-coded (restored hold with 3 min left still says 10); not re-armed when the hold is extended. Fix: only when lid mode armed/active; real remaining minutes; reset when the deadline changes. Session alerts fire falsely when a tool call is demoted after the 600s timeout.

9. **MCP.** `McpTools.swift:239-251`: `open -n` while the hung copy runs → guard exits the new copy → restart cannot recover "not responding" (kill the old copy first). `McpServer.swift:119-123`: error paths send `"structuredContent": null` (omit when nil). `McpTools.swift:330`: "Omit for an indefinite hold" is false (default holdSecond 1h). `LidCodeRuntime.swift:966`: `recentAlert` uses `queue.sync` → `lidcode_alerts` blocks a handler thread during a stall (give the alert ring its own lock). Alerts returned oldest-first but documented most-recent-first.

## Low

- `onConfirmedMainThreadStall` set after `runtime.start()` started the watchdog (`LidCodeApp.swift:66-74`).
- `AppRelaunchAgent.install()` runs two blocking `launchctl` calls (5s each) on main.
- `lidcode set --lid-ending-lead 15` parses as 15 seconds → 0 → clamped to 1 minute.

## Confirmed OK

Normal Quit exits 0 (no agent relaunch); Force Restart works (Process children get their own pgid); launch-time sweeps safe; new watchdog/auto-off state is queue-confined or locked; glyph fallback matches drawing; Codex `task_complete.error` mapping ignores null error; MCP stdout clean, SO_RCVTIMEO bounds socket reads, malformed lines → -32700, ids round-trip.
