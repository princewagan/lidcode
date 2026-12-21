# Review 2 — verification of the review-fix pass (19-10-26)

Verdict: NOT SAFE TO INSTALL until #1 and #2 are fixed; #3 and #4 strongly recommended.
Gate at review time: 590 tests, 0 failures. Review 1 items 1-4, 6-9 and Lows verified fixed in code; #5 partly.

## Critical

1. **launchctl failure treated as success → app can never be opened.** `AppRelaunchAgent.swift:63-68, 76-77, 96-104` with `ShellCommand.swift:88-106`. `ShellCommand.run` returns stdout regardless of exit code (nil only on spawn failure/timeout); `bootstrap()`/`kickstart()` test `!= nil`. Verified: `launchctl kickstart` on an unloaded service exits 113 with empty stdout → `""` → reconcile returns false → app `exit(0)`. Plist present but job not loaded (user disables "Allow in the Background" in Login Items, failed first bootstrap, a bootout) → every launch hands off to a job that doesn't exist and exits; zero copies forever until the plist is deleted. Fix: check exit status (e.g. `ShellCommand.runStatus` → `(status, stdout)`), or `launchctl kickstart -p gui/$uid/com.lidcode.app` and hand off only when stdout parses to a PID; confirm bootstrap the same way.

## High

2. **Changed `AppRequest.clamshell` wire shape breaks the installed CLI.** `SocketProtocol.swift:16`, `AppModel.swift:463` (`(try? Wire.decode(...)) ?? .status`). Old payload fails with `keyNotFound: keepUntilTimer`. `~/.local/bin/lidcode` is a 0.1.0 copy (not a symlink) using the old keys → `lidcode lid on --timer 8h` prints status, exits 0, lid never armed. Fix: tolerant decode (`keepUntilTimer: Bool?`, nil ⇒ true = CLI fixed-duration contract, or custom `init(from:)`); answer undecodable requests with `.failed("unrecognized request; update the CLI")` not `.status`; add replacing `~/.local/bin/lidcode` to deploy.

## Medium

3. **Keep-until-timer opt-out lost on relaunch.** `LidCodeRuntime.swift:299, 490, 2475-2479`: `isClamshellKeepUntilTimer` memory-only; start() restores hold + isClamshellArmed but not this → after any watchdog/KeepAlive/MCP restart, auto-off applies to an opted-out arm. Fix: persist beside isClamshellArmed (Setting field, decodeIfPresent) and restore at :490.
4. **Stale session data counts as "done" for auto-off.** `LidCodeRuntime.swift:2052-2053` (+1933, 1792). Reader wedged on a locked warp.sqlite during a closed-lid run → after 180s stale `.running` stops counting → 90s later auto-off disarms → Mac sleeps mid-job. Fix: while `isSessionDataTooStaleToTrust`, freeze the auto-off clock (`allSessionsFinishedSince = nil`, no disarm); keep the exclusion only for starting/keeping holds.
5. **Hand-off ordering + possible 10s relaunch loop.** `LidCodeApp.swift:73-98`, `SingleInstanceGuard.swift:24-26`. Unsupervised copy runs `model.start()` (binds socket, restores hold + lid mode → helper sets disablesleep, alerts, watchdog) BEFORE handing off, then `exit(0)` from a global-queue thread without `shutdown()`. If kickstart times out after launchd actually started the job, the unsupervised copy keeps the lock and the launchd copy `_exit(1)`s every ~10s forever; same when a dist/ copy holds the lock. Fix: for an unsupervised /Applications copy with the agent installed, reconcile synchronously BEFORE SingleInstanceGuard and model.start() (pre-UI, pre-watchdog; blocking ≤5s is fine); exit only on a confirmed `kickstart -p` PID. Also make a supervised copy that loses the lock exit 0 / back off rather than loop.
6. **Relaunch cap double-counts one double-stall.** `LidCodeRuntime.swift:641-643, 662-668, 772-778`: runtime+main both wedged → fireConfirmedStall consumes a slot on a main hop that can't run; escalation 15s later consumes another → second episode within the hour is denied and stays wedged (capped notice also needs main). Fix: record one slot per episode, when a relaunch actually executes.

## Low

- Log flooding: `LidCodeRuntime.swift:619-623` logs "main-thread relaunch deferred" every 15s sweep; 200-entry log wiped overnight. Log once per episode.
- Usage refresh leaks a thread per hang: `AppModel.swift:128-150` no in-flight guard across refreshes; each 300s refresh during a sustained hang strands another cooperative-pool thread. Add an in-flight guard (skip a new collect while one is still running, even after timeout).
- Force Restart race: `LidCodeApp.swift:536-543` races spawning launchctl against quit. Deterministic: `model.shutdown()` then `exit(1)` under launchd.
- KeepAlive restarts aren't limited by RelaunchLimiter → a crash at startup relaunches every 10s forever. Add a startup crash-loop guard (e.g. record launch times; if N launches in a short window without reaching a healthy state, stop asking to be kept alive / exit 0 and notify).
- Newer CLI vs older app: `AgentSession.swift:59` `isTimedOutFinish` non-optional synthesized decoding → newer CLI/MCP reading an older app's snapshot fails whenever any session exists. Use decodeIfPresent default false.
- Alert gaps: lid-ending-soon re-fires once after a relaunch; `lidEnded` and auto-off alerts skip the alert ring (so `lidcode alerts`/`lidcode_alerts` never list them); `.lidEnded` never produced.
- Dev-only: `MainThreadWatchdogRelauncher.swift:66` `open -n` on a directory for a bare .build executable; doc comment says `"$1"`, code uses `"$2"`.

## Launch scenarios (as reviewed)

(a) first deploy works if bootstrap succeeds, else zero copies (#1); (b) double-click while launchd copy runs → one copy; (c) Quit → exit 0, not restarted, RunAtLoad restarts at next login; (d) kill -9 → launchd restarts ≤10s; (e) watchdog relaunch → _exit(1) + KeepAlive, capped (#6); (f) Force Restart / MCP restart on a hung copy → works with races noted; restart with lid shut still sleeps the Mac; (g) login → RunAtLoad; (h) dist/.build never installs/kicks the agent but shares the lock (#5 loop); (i) plist change → file rewritten, effective next login.
