# Reliability, Session Truth, Alerts and MCP — Implementation Plan

**Feature:** reliability-and-mcp
**Plan file:** `process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md`
**Date:** 2026-10-19
**Complexity:** COMPLEX (4 phases, each independently verifiable)
**Status:** READY FOR EXECUTE
**Build/test gate:** `swift build && swift test` (run after every phase)
**Repo:** `/Users/princewagan/lidcode` — Swift package `lidcode` (products: `LidCodeApp`, `lidcode` CLI, `lidcode-helper`)
**Installed app:** `/Applications/LidCode.app` is v0.2.0 (Oct 4), currently **not running** (`ps aux` shows only the root helper, no `LidCode` process). Repo HEAD is past v0.2.1 with commits `6458ed3` and `9b31ee9` not yet installed. Phase 4 ships a fresh build and verifies the installed copy matches `LidCodeVersion.current`.

---

## What This Does (Plain Language)

LidCode is a menu-bar app that keeps a Mac awake for Claude/Codex work and can keep it awake through a closed lid. Three things are broken or missing today:

1. **It gets stuck.** After a while the menu bar icon goes blank or the panel stops responding, because the background loop that reads session/usage files can hang on real I/O with no bound, and a separate usage-refresh flag can get stuck "on" forever once it does.
2. **There is no way to ask it things from Claude Code**, or to get proactively told when a coding session finishes, when 5‑hour/weekly usage is about to run out, or when lid-protection is about to end.
3. **A few judgment calls are wrong or missing**: a Codex session that is waiting for your approval reads as "active" for up to 10 minutes; there's no "turn lid mode off automatically once sessions finish"; and the already-built battery/temperature override toggles are sitting in a build nobody has installed.

This plan fixes the freeze at its root causes, adds a bounded self-healing watchdog *and* a crash-relaunch LaunchAgent as defense in depth, builds a hand-rolled JSON‑RPC MCP server inside the existing `lidcode` CLI (no new runtime, no new dependency), adds a small alert engine wired to the notifications LidCode already sends, adds an auto-off-when-done setting, fixes the Codex waiting/error mapping, and ships + verifies a real install.

---

## Decision Summary (approved INNOVATE outcome)

| # | Decision | Rejected alternative | Why rejected |
|---|---|---|---|
| 1 | Fix root-cause unbounded I/O on the runtime queue (sessions, titles, warp.sqlite, usage), make `AppModel.refreshUsage()` flag-safe, make the menu-bar glyph always draw a fallback, add a **queue-stall watchdog** that self-relaunches after a confirmed stall, and add a **user LaunchAgent** so a crash also relaunches. | A separate watchdog process | Extra moving part, extra IPC, extra install step for no benefit over a queue inside the same process plus an OS-level LaunchAgent for the crash case. |
| 1b | | Detecting an "empty status item" at the AppKit layer | No public API reports "my own rendered image looks blank"; the only reliable fix is to never produce that state (always draw a fallback glyph). |
| 2 | MCP = new `lidcode mcp` subcommand, hand-rolled JSON-RPC 2.0 over stdio, reusing `LineSocketClient`/`AppRequest`/`AppResponse`. Registered as a user-scoped stdio server in both `~/.claude.json` and the `CLAUDE_CONFIG_DIR=~/.claude-advo` account. | Node MCP SDK | Second runtime + `npm` dependency tree for a dozen tools that are one-line forwards to an existing Unix-socket protocol the Swift CLI already speaks. |
| 2b | | MCP "push" notifications into a running Claude Code session | Claude Code 2.1.280 has no server-initiated channel; MCP tools are pull-only. Alerts must go through the existing OS notification path instead (decision 3). |
| 3 | Alerts = new `AlertMonitor` type driven once per runtime tick, reusing the existing `onAlert` → `UNUserNotificationCenter` path, plus a bounded ring buffer exposed to the CLI/MCP via a new `AppRequest` case. | A second poll loop outside the runtime | Would re-read the same files a second time and risk re-introducing the exact unbounded-I/O bug being fixed in Phase 1. |
| 4 | Auto-off-when-done = new persisted `Setting.isLidOffWhenDoneOn` (default on), with a grace window so a flapping session count doesn't flap the lid setting. | Reusing `HoldMode.smart`'s existing idle-release | `idleReleaseSecond` already has a distinct meaning (releases the *hold*, not disarms *closed-lid intent*) and changing its meaning would break existing manual/smart semantics documented throughout `LidCodeRuntime`. |
| 5 | Session truth = extend `NativeSessionReader`'s Codex mapping using the verified `task_complete.error` field for `.error`, and flag the "waiting for approval → `.blocked`" mapping as **best-effort / unverified** (no approval-request events exist in this machine's session history to confirm the exact event name) with an explicit live-verification step before shipping. | Fabricating an exact Codex approval event name from memory | The instruction is "do not guess function names"; grepping ~500 real session files found zero approval-request events, so the exact payload shape must be confirmed live in Phase 2, not assumed. |
| 6 | Overrides = ship the existing (already-coded, already-tested) `isBatteryGuardOn`/`isThermalGuardOn` guard row — no new code — plus expose both through the MCP `lidcode_guard` tool via the existing `SettingPatch`. | Writing new override UI | `Sources/LidCodeApp/View/SettingSection.swift` already has a complete, wired `guardRow` with both toggles; the installed 0.2.0 build simply predates it. |
| 7 | Deploy = `Script/build-app.sh`, quit/replace `/Applications/LidCode.app`, relaunch, verify PID + version, install CLI, register MCP in both Claude config scopes, screenshot the new Settings rows. | — | — |

---

## Phase Overview

| Phase | Name | Proves |
|---|---|---|
| 1 | Never-stuck (root cause + two recovery layers) | A hung reader cannot stall the tick; a hung usage refresh clears itself; the glyph never goes blank; a confirmed stall self-relaunches; a crash relaunches via LaunchAgent |
| 2 | Session truth, alerts, auto-off, settings UI | Codex error/approval mapping is verified against real data; session-complete/usage/lid-ending alerts fire correctly with dedupe; auto-off-when-done works with its grace window |
| 3 | MCP server + registration | `lidcode mcp` speaks JSON-RPC 2.0 correctly; all 8 tools round-trip against a fake and a real socket; registered in both Claude config scopes |
| 4 | Build, install, live verification, screenshots | Installed `/Applications/LidCode.app` is the new build and behaves correctly end-to-end |

Each phase ends with `swift build && swift test` passing and a phase-specific manual verification. Phase boundaries are real: Phase 2 does not require Phase 3, and Phase 3 does not require Phase 2 (both only require Phase 1's bounded-read seams for the alert ring and `lidcode_sessions`/`lidcode_usage` tools to read real data — but they can be built and unit-tested against fakes before Phase 1 lands if ever needed). Execute them in order regardless, because Phase 1 touches the exact file (`LidCodeRuntime.swift`) that Phase 2 extends.

---

## Phase 1 — Never-Stuck

### 1.1 Root cause: bound the session/title/warp-db read

**Problem file:** `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift`, `tick()` (private method, currently lines 1247–1488). Line 1263 today:
```swift
let newAgentSession = agentSessionForTest ?? sessionReader.readAgentSession(isWarpEnabled: setting.isWarpIntegrationOn)
```
This runs synchronously **on `queue`**, the same serial queue every other runtime operation (including `snapshot` cache writes, `beginHold`, `setClamshell`) depends on draining promptly. `AgentSessionReader.readAgentSession()` (`Sources/LidCodeKit/Session/AgentSessionReader.swift:202`) internally calls, all synchronously:
- `refreshLogIfChanged()` → `tail(size:)` (line 400) → `FileHandle(forReadingFrom:)` + `seek` + `readToEnd()` on `~/Library/Logs/warp.log`
- `aiTitleReader.resolve(cwd:sessionId:)` (`AITitleReader.swift:202`) → `aiTitle(at:)` → `readLastAITitle` (`AITitleReader.swift:101`) → `FileHandle(forReadingAtPath:)` + `seek(toFileOffset:)` + `readDataToEndOfFile()` per session, uncached on a changed file
- `warpPaneTitle(for:)` (`AgentSessionReader.swift:471`) → `openDB()` → `sqlite3_open_v2` + `sqlite3_prepare_v2`/`sqlite3_step` against Warp's live `warp.sqlite` (`Library/Group Containers/.../warp.sqlite`)
- `nativeReader.read(asOf:)` (`NativeSessionReader.swift:20`) → `FileManager.enumerator` over up to 128 files under `~/.claude/projects` and `~/.codex/sessions`, plus a `FileHandle` read per candidate file (`NativeSessionReader.swift:91`, `parse(url:profile:size:)`)

None of these have a timeout. A locked `warp.sqlite` (Warp mid-write), a `~/.claude/projects` directory on a network mount, or a stuck `FileHandle.readToEnd()` on an unusually large/corrupt transcript blocks `queue` indefinitely. Every subsequent `queue.async`/`queue.sync` call — including the main-thread-adjacent `snapshot`/`currentSetting` lock reads, which the class's own doc comment (lines 17–36) explains must *never* wait on `queue` — still works (they read the cache, not the queue), but `cachedTickAt` (written only by `markTick()` at the top of each `tick()`, line 1251) stops advancing, so every *new* command routed through `queue.async`/`queue.sync` (lease claim/renew/release, `setClamshellBlocking`, settings writes) queues up behind the stuck call forever. This is the "clicking does nothing" freeze: the icon keeps its last drawn image (not literally blank from this cause — see 1.2 for the blank-icon cause) but the panel's buttons stop doing anything because every one of them is a `queue.async` behind the stuck tick.

**Fix — bounded reader queue with staleness, not a bigger hammer:**

1. In `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift`, add a protocol so the reader can be faked in a test:
   ```swift
   public protocol AgentSessionReading: Sendable {
       func readAgentSession(asOf now: Date, isWarpEnabled: Bool) -> AgentSessionSnapshot
   }
   ```
   placed in `Sources/LidCodeKit/Session/AgentSessionReader.swift` near the top of the class (after the `AgentLogLine` struct, before `public final class AgentSessionReader`). Make `AgentSessionReader: AgentSessionReading` by adding a thin forwarding method (its real method today omits `asOf` as a required positional label the same way — check the existing signature at line 202: `public func readAgentSession(asOf now: Date = Date(), isWarpEnabled: Bool = true) -> AgentSessionSnapshot` — the protocol requirement without defaults is satisfied automatically by this existing method; no behavior change, just a conformance declaration).

2. Change the stored property type in `LidCodeRuntime` from the concrete class to the protocol:
   - Line 141: `private let sessionReader: AgentSessionReader` → `private let sessionReader: AgentSessionReading`
   - Line 240 (init parameter): `sessionReader: AgentSessionReader = AgentSessionReader()` → `sessionReader: AgentSessionReading = AgentSessionReader()`
   - Blast radius check: only one call site outside this file constructs a custom reader — `Tests/LidCodeKitTest/RuntimeCacheTest.swift:239` passes a real `AgentSessionReader(logURL:databaseURL:)`, which still satisfies the protocol. No other production or test code touches `sessionReader` directly (verified: `grep -rn "sessionReader" Tests/ Sources/` returns only the declaration, the init default/assignment, the one call site in `tick()`, and the one test above).

3. Add a dedicated, **non-serial** reading queue and a bounded wait, confined entirely inside `tick()`'s session-read step. Add new private properties near `watchdogQueue` (after line 68):
   ```swift
   /// Where session/title/warp.sqlite file I/O actually runs. Deliberately concurrent,
   /// not serial: if one read wedges on a locked file, the NEXT tick's read must still
   /// be able to start and finish on a different thread, or the stall becomes permanent
   /// instead of merely stale. `queue` never blocks here — see `readSessionBounded`.
   private let sessionReaderQueue = DispatchQueue(label: "com.lidcode.runtime.sessionreader", attributes: .concurrent)
   /// Longest a tick will wait for a fresh session read before reusing the last one.
   /// Four tick intervals: long enough that one slow-but-real read is not thrown away,
   /// short enough that the user never waits more than ~20s for the icon to recover.
   public static let sessionReadTimeoutSecond: TimeInterval = TimeInterval(tickIntervalSecond * 4)
   ```
4. Add a private helper, called from `tick()` in place of the direct call:
   ```swift
   /// Reads the current session snapshot with a hard deadline. On timeout (or on a
   /// reader that is still running from a previous tick), returns the last known-good
   /// snapshot unchanged rather than blocking `queue`. `queue` is never the thread that
   /// waits past the deadline — the semaphore wait runs on `queue`, bounded, and the
   /// orphaned read keeps running on `sessionReaderQueue` until it finishes (its result
   /// is simply discarded by the closure's weak self check if the runtime has since
   /// deallocated, and otherwise lands via the fallback path on its own next completion).
   private func readSessionBounded(isWarpEnabled: Bool) -> (snapshot: AgentSessionSnapshot, isStale: Bool) {
       let semaphore = DispatchSemaphore(value: 0)
       let box = SessionBox()
       sessionReaderQueue.async { [sessionReader] in
           box.value = sessionReader.readAgentSession(asOf: Date(), isWarpEnabled: isWarpEnabled)
           semaphore.signal()
       }
       guard semaphore.wait(timeout: .now() + Self.sessionReadTimeoutSecond) == .success,
             let fresh = box.value else {
           if !isSessionReadStale {
               isSessionReadStale = true
               log.append(LogEntry(kind: .note, detail: "session read exceeded \(Int(Self.sessionReadTimeoutSecond))s, showing last known state"))
           }
           return (agentSession, true)
       }
       isSessionReadStale = false
       return (fresh, false)
   }
   ```
   Add `private var isSessionReadStale = false` next to `agentSession` (near line 142), and a matching `private final class SessionBox: @unchecked Sendable { var value: AgentSessionSnapshot? }` near the existing `ReportBox` (bottom of file, line ~1812) for the same reason `ReportBox` exists (escaping closure cannot mutate a captured `var` under strict concurrency).

5. In `tick()`, replace line 1263:
   ```swift
   let newAgentSession = agentSessionForTest ?? sessionReader.readAgentSession(isWarpEnabled: setting.isWarpIntegrationOn)
   ```
   with:
   ```swift
   let (newAgentSession, sessionWasStale) = agentSessionForTest.map { ($0, false) }
       ?? readSessionBounded(isWarpEnabled: setting.isWarpIntegrationOn)
   ```
   `sessionWasStale` is surfaced on `RuntimeSnapshot` as a new field `isSessionReadStale: Bool` (default `false`, `decodeIfPresent` in the custom `init(from:)`, same back-compat pattern every other field in `AwakeState.swift` uses) so the menu bar can show a small "session data may be stale" affordance later if desired; wiring it into the UI is out of scope for this plan, only the plumbing and test coverage are required.

6. Same treatment for `usage = ClaudeUsageReader.read()` (line 1280). `ClaudeUsageReader.read()` is a `static` enum method with an internal `NSLock` and a file-mtime cache (`ClaudeUsageReader.swift:197`) — the common case is a cache hit (`stat` + lock), but a cold read does `Data(contentsOf: sourceURL)` unbounded. Add an injectable closure to match the existing `readBattery`/`readThermal` pattern (init parameters at lines 231–232, 238–239):
   - New init parameter: `usage: @escaping () -> ClaudeUsage? = ClaudeUsageReader.read` → stored as `private let readUsage: () -> ClaudeUsage?`.
   - In `tick()`, replace `usage = ClaudeUsageReader.read()` with the same bounded pattern as step 4, reusing `sessionReaderQueue` (it is general-purpose "blocking file I/O off the runtime queue", not session-specific — rename the queue label's doc comment to say so, but keep the Swift identifier `sessionReaderQueue` to minimize the diff, OR rename to `fileReaderQueue` for clarity; **rename to `fileReaderQueue` is preferred** — update both the property name and every reference from step 3 onward accordingly before this step, since this is a plan, not a sequence of separate commits).
   - A read that times out keeps `usage` unchanged (the existing optional, which may itself be `nil` on a fresh install — that is an honest "unavailable", distinct from "stale", so no extra staleness flag is needed here; `ClaudeUsage.isStale` already exists and is computed from `fetchedAt` age, which keeps working even on a timed-out read because the old value's own timestamp ages normally).

7. Memory reading (`MemoryReader.read()`, line 1281) is lower risk (`ShellCommand.run` already has `timeoutSecond` bounds per the class's own design pattern used elsewhere) — confirm in Phase 1 execution by reading `Sources/LidCodeKit/Runtime/MemoryReader.swift`'s `read()` implementation; if it already bounds every subprocess call, leave it unchanged and note that in the phase completion log rather than touching it speculatively.

### 1.2 Root cause: `AppModel.refreshUsage()` can leave `isRefreshingUsage` stuck `true` forever

**File:** `Sources/LidCodeApp/AppModel.swift`, `refreshUsage()` (lines 122–141).

Today:
```swift
func refreshUsage() {
    usageTask?.cancel()
    usageGeneration += 1
    let generation = usageGeneration
    let configured = profiles
    let previous = snapshot.usage
    isRefreshingUsage = true
    usageTask = Task { [weak self] in
        let result = await Task.detached(priority: .utility) {
            await AIUsageCollector.collect(configured, previous: previous)
        }.value
        guard let self, !Task.isCancelled, self.usageGeneration == generation else { return }
        do {
            try AIUsageCollector.write(result)
            self.snapshot.usage = result
            self.lastUsageRefresh = result.fetchedAt
        } catch { self.profileError = "Could not save usage. Check ~/.lidcode permissions." }
        self.isRefreshingUsage = false
    }
}
```
`isRefreshingUsage` is only set back to `false` inside the `guard` branch that requires the generation to still match. If `AIUsageCollector.collect(_:previous:now:)` (`Sources/LidCodeKit/Session/AIUsageCollector.swift:7`) never returns — e.g. its `codex(_:now:)` branch (line 156) opens a `FileHandle` per candidate `.jsonl` under `~/.codex/sessions` with no timeout, or its `claude(_:now:allowFallback:)` branch's `URLSession.shared.data(for:)` call (line 88) has a 15s `timeoutInterval` set on the request but a genuinely wedged Keychain prompt via `ShellCommand.run("/usr/bin/security", ...)` inside `readClaudeCredential` (line 129, bounded at `timeoutSecond: 5`, so this specific call is already bounded) — the task simply never reaches the `guard`, and `isRefreshingUsage` stays `true` forever. The 300-second timer loop in `start()` (line 195–201) then permanently skips every future refresh:
```swift
usageTimer = Task { [weak self] in
    while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 300_000_000_000)
        guard !Task.isCancelled, let self else { return }
        if !self.isRefreshingUsage { self.refreshUsage() }
    }
}
```
This matches the user-reported "usage percentages stop updating and the rings go stale forever" shape of the freeze, and compounds with 1.3 below (the glyph hides metrics it considers stale, so the menu bar visually goes blank for the usage rings specifically).

**Fix:**
1. Wrap the generation-clearing logic in `defer` so it always runs regardless of how the task exits, and add an explicit timeout around the collector call using `Task` + `Task.sleep` race (no new dependency):
   ```swift
   func refreshUsage() {
       usageTask?.cancel()
       usageGeneration += 1
       let generation = usageGeneration
       let configured = profiles
       let previous = snapshot.usage
       isRefreshingUsage = true
       usageTask = Task { [weak self] in
           defer {
               Task { @MainActor [weak self] in
                   guard let self, self.usageGeneration == generation else { return }
                   self.isRefreshingUsage = false
               }
           }
           let result = await Task.detached(priority: .utility) {
               await Self.collectWithTimeout(configured, previous: previous)
           }.value
           guard let self, !Task.isCancelled, self.usageGeneration == generation, let result else { return }
           do {
               try AIUsageCollector.write(result)
               self.snapshot.usage = result
               self.lastUsageRefresh = result.fetchedAt
           } catch { self.profileError = "Could not save usage. Check ~/.lidcode permissions." }
       }
   }

   /// Bounds the whole collection pass, including Codex's unbounded `FileHandle` reads.
   /// A pass that does not finish in time is treated the same as a failed pass: the
   /// caller keeps showing the last good numbers (via `previous`'s carry-forward logic
   /// inside `AIUsageCollector.collect`), rather than this call hanging the refresh flag.
   private static func collectWithTimeout(_ profiles: [AIProfile], previous: ClaudeUsage?) async -> ClaudeUsage? {
       await withTaskGroup(of: ClaudeUsage?.self) { group in
           group.addTask { await AIUsageCollector.collect(profiles, previous: previous) }
           group.addTask {
               try? await Task.sleep(nanoseconds: 20_000_000_000)
               return nil
           }
           let first = await group.next() ?? nil
           group.cancelAll()
           return first
       }
   }
   ```
   The 20s bound is deliberately looser than the 15s network timeout already inside `claude(_:now:allowFallback:)` so a genuinely slow-but-working network call is not punished, while a hung filesystem walk cannot hold the flag forever. The `defer` block's own `Task { @MainActor ... }` guarantees `isRefreshingUsage` clears even if the outer task is cancelled mid-flight by a subsequent `refreshUsage()` call (the generation check inside the `defer` still protects against a cancelled/superseded task clobbering a newer one's `true` state).

2. Note for reviewers: this does not fix a *hang inside `AIUsageCollector.collect` itself* in the sense of making the hung `Task` disappear — Swift concurrency cannot forcibly kill a non-cooperating synchronous `FileHandle` call. It bounds the user-visible *symptom* (the flag, and therefore all future refreshes) exactly the same way `healthNow(timeoutSecond:)` in `LidCodeRuntime.swift:836` already bounds a hung health probe without being able to kill the underlying `Task`. This is consistent with the existing codebase's accepted pattern for this exact class of problem.

### 1.3 Root cause: the menu-bar glyph can draw nothing

**File:** `Sources/LidCodeApp/LidCodeApp.swift`, `MenuBarContent.init` (lines 124–170).

Lines 164–169 today:
```swift
// Visibility toggles (I1, I2)
showStateIcon = false
showActiveBadge = false
showBlockedBadge = false
showErrorBadge = false
showTempWarnIcon = true
showAlertIcon = false
```
These are **hardcoded**, not read from `setting.menuBarShowStateIcon` etc. (which exist and are plumbed everywhere else — `Setting.swift` lines 84–99, `SettingPatch` lines 54–64). Combined with the `metric(_:_:_:)` filter (lines 130–137) that drops every usage ring once `account.asOf` ages past `ClaudeUsageReader.staleAfterSecond` (900s) — which happens automatically if 1.2's stuck flag ever occurs, or simply on a fresh install before the first successful `AIUsageCollector.collect` lands — the composed `MenuBarContent` can have `showStateIcon == false`, `metricTexts.isEmpty == true`, all three badges `nil`, and `warningKind == nil`. `applyStatusBar` (line 208) then computes `width = max(width, 16)` (line 278) and draws an empty 16×16 image: a real, blank, rendered `NSImage` sits in the status bar — not a crash, not a missing status item, just nothing legible in it. This is exactly the "menu bar item goes empty" report.

**Fix:**
1. Restore the toggles to read from `setting` (the bug is that they were apparently hardcoded during a refactor and never wired back):
   ```swift
   showStateIcon = setting.menuBarShowStateIcon
   showActiveBadge = setting.menuBarShowActiveBadge
   showBlockedBadge = setting.menuBarShowBlockedBadge
   showErrorBadge = setting.menuBarShowErrorBadge
   showTempWarnIcon = setting.menuBarShowTempWarnIcon
   showAlertIcon = setting.menuBarShowAlertIcon
   ```
2. Add a structural fallback so a blank glyph is **impossible even if every visibility toggle is off by user choice**: in `applyStatusBar` (after the `showIcon`/`showPct`/badges/`warnKind` are computed, around line 225, before width measurement), compute:
   ```swift
   let hasAnyVisibleContent = showIcon || showPct || showActive || showBlocked || showError || warnKind != nil
   let stateSymbol = (showIcon || !hasAnyVisibleContent)
       ? symbol(content.icon.symbolName, color: .labelColor)
       : nil
   ```
   replacing the existing unconditional `showIcon ? symbol(...) : nil` at line 255–257. This guarantees: if the user has turned off every single optional element, the base state icon (bolt/slash/laptop — `Icon.init`, lines 183–193) draws anyway, because *something* must always be in the status bar for the app to be clickable at all. This single change closes the "every toggle happens to be off or every metric happens to be stale" blank-glyph class of bug regardless of its cause, which is the correct fix for a symptom whose root causes (1.1, 1.2, future unknown causes) cannot all be enumerated in advance.
3. `Setting.default` already has every `menuBarShow*` flag `true` (`Setting.swift` lines 198–203), so step 1 alone restores the intended default behavior for every user who has not touched these settings — which per the research is everyone, since the toggles were never reachable from a working UI path.

### 1.4 Watchdog: detect a confirmed stall and self-relaunch

**File:** `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift`, `checkForStall()` (lines 371–383) and `startWatchdog()` (lines 353–362).

Today `checkForStall()` only logs; `public var onAlert` exists but is the wrong shape for "please relaunch the whole process" (it's consumed as a notification, not a restart command, and `LidCodeKit` has no AppKit dependency to call `NSApplication`/`Process` relaunch logic itself — that logic already exists one layer up, in `AppDelegate.restartApp()`, `Sources/LidCodeApp/LidCodeApp.swift:480`).

**Fix — add a callback, not a capability, to keep `LidCodeKit` AppKit-free:**
1. Add a new public callback property next to `onAlert` (line 224):
   ```swift
   /// Fired at most once per stall episode, after the stall has been confirmed on two
   /// consecutive watchdog sweeps (30s of continuous staleness beyond `stallAfterSecond`,
   /// i.e. ~90s of no completed tick in total). The caller is expected to relaunch the
   /// process; this type has no AppKit dependency and cannot do that itself.
   public var onConfirmedStall: (() -> Void)?
   ```
2. Add a confirmation counter next to `isStallReported` (line 70): `private var stallConfirmCount = 0`.
3. Rewrite `checkForStall()` (lines 371–383):
   ```swift
   private func checkForStall() {
       let stalled = isStalled
       if stalled {
           stallConfirmCount += 1
       } else {
           stallConfirmCount = 0
       }
       guard stalled != isStallReported else {
           // Already reported; check for the relaunch threshold separately so it can
           // fire once even though the "just became stalled" log line already ran.
           if stalled, stallConfirmCount == 3 { onConfirmedStall?() }
           return
       }
       isStallReported = stalled
       if stalled {
           let since = lastTickAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
           log.append(LogEntry(kind: .note, detail: "runtime stalled: no tick for \(since)s. The menu bar will stop updating"))
       } else {
           stallConfirmCount = 0
           log.append(LogEntry(kind: .note, detail: "runtime recovered, ticking again"))
       }
   }
   ```
   With the watchdog firing every 15s (`startWatchdog()`, line 357) and `stallAfterSecond = 60`, `stallConfirmCount == 3` fires `onConfirmedStall` at roughly 60s (first time `isStalled` flips true, which only happens once already-60s-old) + 2 more 15s sweeps = ~90s total of a confirmed stuck tick — well past the bound introduced in 1.1 (4 tick intervals = 20s) and past the usage timeout in 1.2 (20s), so a tick that is merely slow because of a legitimately slow disk never trips this; only a tick that is *actually wedged on something 1.1/1.2 did not bound* (e.g. a future regression, or a syscall that genuinely never returns, such as a kernel-level deadlock on a corrupted mount) reaches it.
4. In `Sources/LidCodeApp/AppModel.swift`, `init(preview:)` (lines 156–189), add alongside the existing `runtime.onAlert = ...` wiring (line 183):
   ```swift
   runtime.onConfirmedStall = { [weak self] in
       self?.log.append... // not available here; log via the existing alert path instead:
   }
   ```
   Actually route through a new `AppModel.onNeedsRestart: (() -> Void)?` callback that `AppDelegate` sets, mirroring how `onAlert` is consumed. Concretely:
   - `AppModel.swift`: add `var onNeedsRestart: (() -> Void)?` property (near `alert`, line 12), and in `init`, set `runtime.onConfirmedStall = { [weak self] in Task { @MainActor in self?.onNeedsRestart?() } }`.
   - `LidCodeApp.swift`, `applicationDidFinishLaunching` (line 49): after `model.start()` (line 58), add `model.onNeedsRestart = { [weak self] in self?.restartApp() }`, reusing the existing `restartApp()` method (line 480) verbatim — no new relaunch logic, same code path as the manual "Force Restart" context-menu item (line 448–453).
5. This keeps the architectural boundary clean: `LidCodeKit` detects and reports; `LidCodeApp` owns the only platform-specific relaunch mechanism, and that mechanism (`restartApp()`) already exists and is already exercised by the existing "Force Restart" menu item — Phase 1 testing can therefore reuse that manual path as a live smoke test for the automated one.

**Amendment (approved, added during Phase 2 execution):** the above detects only a wedged *runtime queue*. The actual user-reported symptom — "I click the menu bar item and nothing opens" — is a wedged **main thread/run loop**, which `isStalled`/`cachedTickAt` cannot see at all: `queue` can keep ticking perfectly fine while AppKit's main run loop is the thing that is stuck, and in that state `onConfirmedStall`'s `Task { @MainActor in self?.onNeedsRestart?() } }` hop never runs either, because that IS main-thread code. Added a second, independent heartbeat: `LidCodeRuntime`'s watchdog posts a ping via an injectable `mainScheduler` (production: `DispatchQueue.main.async`) on every 15s sweep and records when it lands (`recordMainBeat`/`lastMainBeatAt`, lock-guarded the same way `cachedTickAt` is); if the main thread does not answer for three consecutive confirmed sweeps (~90s, mirroring the queue-stall threshold exactly), a new `onConfirmedMainThreadStall` callback fires **synchronously on the watchdog queue** — no `@MainActor` hop, no AppKit call. `AppModel.onMainThreadStall(_:)` wires this directly (bypassing the main actor on purpose) to a new `MainThreadWatchdogRelauncher.relaunchAndExit(reason:)` in `LidCodeApp` (plain Foundation `Process`/`exit`, no AppKit), which spawns a detached `/bin/sh -c 'sleep 2; /usr/bin/open -n "<bundle path>"'` (bundle path captured once at launch) and then calls `exit(1)` — non-zero, so the Phase 1 LaunchAgent's `KeepAlive.SuccessfulExit = false` is a second, independent relaunch path if the spawn itself fails; `SingleInstanceGuard` (already in place) stops the two paths from ever producing two running copies. As a safety net for the *original* queue-stall path, `onConfirmedStall` now also schedules a 15s-later check (`scheduleQueueStallEscalation`/`performQueueStallEscalationCheck`): if the tick is still stalled at that point — meaning the graceful `@MainActor` restart demonstrably did not take effect — it forces the same no-main-thread-needed relaunch, covering the case where both stalls share a root cause. See `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` for the main-thread-stall and escalation tests (injected `mainScheduler` fakes, no real exit in tests).

### 1.5 Crash relaunch: a user LaunchAgent

Today there is no LaunchAgent for the app — only `/Library/LaunchDaemons/com.lidcode.helper.plist` for the root helper (installed by `Script/build-app.sh`'s embedded `install-helper.sh`, confirmed present at `/Library/LaunchDaemons/com.lidcode.helper.plist` with `KeepAlive: true`). A hard crash (`EXC_BAD_ACCESS`, forced `SIGKILL`, etc.) of `LidCode.app` itself is never relaunched by anything.

**Fix:**
1. New file `Sources/LidCodeApp/AppRelaunchAgent.swift`:
   ```swift
   import Foundation

   /// Installs a per-user LaunchAgent so a crash (not a Quit) relaunches LidCode.
   ///
   /// `KeepAlive.SuccessfulExit = false` is the entire point: it relaunches on a non-zero
   /// exit or a signal, but NOT on a normal `exit(0)`/`NSApplication.terminate` — which is
   /// exactly how `quitApp()` (`LidCodeApp.swift:494`) already exits. Installed on every
   /// launch so a version upgrade (different bundle path under the same /Applications
   /// name is fine, but a renamed or relocated bundle needs the plist's `Program`
   /// rewritten) always points at the binary that is currently running.
   enum AppRelaunchAgent {
       static let label = "com.lidcode.app"
       static var plistURL: URL {
           FileManager.default.homeDirectoryForCurrentUser
               .appendingPathComponent("Library/LaunchAgents/\(label).plist")
       }

       /// Call once from `applicationDidFinishLaunching`, after the single-instance
       /// guard (see `SingleInstanceGuard`) so a login-item launch and an agent-triggered
       /// relaunch can never both succeed in installing + bootstrapping at once.
       static func install() {
           guard let executable = Bundle.main.executableURL,
                 Bundle.main.bundleURL.pathExtension == "app" else { return }
           let plist: [String: Any] = [
               "Label": label,
               "ProgramArguments": [executable.path],
               "RunAtLoad": false,
               "KeepAlive": ["SuccessfulExit": false],
               "ProcessType": "Interactive",
           ]
           guard let data = try? PropertyListSerialization.data(
               fromPropertyList: plist, format: .xml, options: 0) else { return }
           try? FileManager.default.createDirectory(
               at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
           let existing = try? Data(contentsOf: plistURL)
           guard existing != data else { return }  // unchanged: skip the bootout/bootstrap churn
           try? data.write(to: plistURL, options: .atomic)
           let uid = String(getuid())
           _ = ShellCommand.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"], timeoutSecond: 5)
           _ = ShellCommand.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistURL.path], timeoutSecond: 5)
       }
   }
   ```
   `RunAtLoad: false` is deliberate: login-item launch (if the user has one configured) and `launchctl bootstrap` both wanting to start the app at login would race; `KeepAlive` alone (crash-only relaunch) is the only behavior this plist should own. `ShellCommand` is the existing bounded-subprocess helper (`Sources/LidCodeKit/Runtime/ShellCommand.swift` — confirmed used identically elsewhere, e.g. `LidCodeRuntime.swift:1494`); import `LidCodeKit` at the top of this new file.
2. Wire the call: `LidCodeApp.swift`, `applicationDidFinishLaunching` (line 49), add `AppRelaunchAgent.install()` immediately after `model.start()` (line 58) and before `installStatusItem()`.
3. **Single-instance guard** (required so the LaunchAgent + a stray double-launch never run two copies simultaneously, fighting over the same `~/.lidcode/lidcode.sock`): new file `Sources/LidCodeApp/SingleInstanceGuard.swift`:
   ```swift
   import AppKit

   /// Refuses a second concurrent instance. `NSRunningApplication` enumeration by bundle
   /// identifier is the standard AppKit answer to "is another copy of me already running",
   /// and is what prevents the crash-relaunch LaunchAgent from ever overlapping with a
   /// user double-click or a stale login item.
   enum SingleInstanceGuard {
       /// Call first, before `model.start()` binds the CLI socket. Terminates this
       /// process immediately if another instance already holds it.
       static func enforceOrExit() {
           guard let identifier = Bundle.main.bundleIdentifier else { return }
           let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
               .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
           guard !others.isEmpty else { return }
           exit(0)
       }
   }
   ```
   Wire at the very top of `applicationDidFinishLaunching`, before the `--render-preview` branch (line 50), so a preview-render invocation is also protected (it is a short-lived CLI-style invocation and should not be blocked by *or* block a running menu-bar instance — confirm this during Phase 1 execution by checking whether `--render-preview` runs are expected to coexist with a running app; if so, scope the guard to skip when `--render-preview` is present).

### 1.6 Tests to add (Phase 1)

New file `Tests/LidCodeKitTest/BoundedSessionReadTest.swift`:
- `testBlockingReaderDoesNotStallTick()` — construct a `LidCodeRuntime` with a fake `AgentSessionReading` whose `readAgentSession` sleeps for e.g. 10s (longer than `sessionReadTimeoutSecond`), call `tickForTest()` or the equivalent, and assert the call returns within a small multiple of `sessionReadTimeoutSecond` (not 10s) and that `runtime.snapshot.agentSession` reflects the prior (empty) snapshot rather than hanging the test itself. This is the test the DECISIONS section calls out by name ("a fake reader that blocks must not stall the tick").
- `testSessionReadRecoversAfterTimeout()` — same fake, but have it return instantly on the second call; assert the next tick's snapshot reflects the fresh value and `isSessionReadStale` returns to `false`.

Extend `Tests/LidCodeKitTest/RuntimeCacheTest.swift`:
- `testStalledTickStillPublishesCachedBatteryAndThermal()` (if not already implied by `testSessionAndUsageArePublishedEveryTick`) — confirm the existing guarantee (lock-read cache, never `queue.sync` from a reader) still holds after the `sessionReader` type change to a protocol.

New file `Tests/LidCodeKitTest/UsageRefreshFlagTest.swift` (lives at the `LidCodeKit` level only if `collectWithTimeout`/the flag logic is extracted there; since `AppModel` lives in `LidCodeApp`, which has no test target today, either (a) add a minimal test target for `LidCodeApp`-level logic by extracting `collectWithTimeout` into a small, independently testable free function/type inside `LidCodeKit` (preferred — keeps the existing one-test-target structure), or (b) document in the phase completion report that this specific fix is verified only by manual reproduction (kill network mid-refresh, confirm the flag clears within 20s) because `LidCodeApp` has no test target and adding one is out of scope for this plan. **Decision for EXECUTE: prefer (a)** — move `collectWithTimeout` to `Sources/LidCodeKit/Session/AIUsageCollector.swift` as `AIUsageCollector.collectBounded(_:previous:timeoutSecond:)`, call it from `AppModel.refreshUsage()`, and test the bounded/timeout behavior directly in `Tests/LidCodeKitTest/AIUsageCollectorTest.swift` (existing file) with a fake slow profile/directory.

New file `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift`:
- `testConfirmedStallFiresOnceAfterThreeSweeps()` — use `backdateTickForTest(bySecond:)` (existing seam, line 1578) to simulate a stall, manually invoke the watchdog's internal check (expose a `checkForStallForTest()` seam mirroring `tickForTest()`), and assert `onConfirmedStall` fires exactly once after 3 simulated sweeps and not before.

Manual verification (documented in the Phase 1 completion report, not automatable without the real app running):
- Blank-glyph fix: temporarily set every `menuBarShow*` toggle off via `lidcode set` (or by hand-editing `~/.lidcode/setting.json`), relaunch, confirm the bolt/slash glyph still renders.
- Confirmed-stall relaunch: this is hard to trigger for real without a debug hook; Phase 4's live verification plan includes a deliberate `SIGSTOP`/`SIGCONT` test (`kill -STOP <pid>` for 2 minutes, then `kill -CONT`) to prove the watchdog or the OS itself recovers — see Phase 4.5.

### 1.7 Phase 1 touchpoints summary

| File | Change |
|---|---|
| `Sources/LidCodeKit/Session/AgentSessionReader.swift` | Add `AgentSessionReading` protocol; conform `AgentSessionReader` to it |
| `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift` | `sessionReader` type → protocol; add `fileReaderQueue`, `sessionReadTimeoutSecond`, `readSessionBounded`, `readUsage` closure + bounded usage read, `onConfirmedStall`, `stallConfirmCount`, rewritten `checkForStall()`, new `isSessionReadStale` |
| `Sources/LidCodeKit/Model/AwakeState.swift` | New `RuntimeSnapshot.isSessionReadStale: Bool` field + `init`/`init(from:)` wiring |
| `Sources/LidCodeKit/Session/AIUsageCollector.swift` | New `collectBounded(_:previous:timeoutSecond:)` |
| `Sources/LidCodeApp/AppModel.swift` | `refreshUsage()` rewritten with `defer`-based flag clearing + `collectBounded`; new `onNeedsRestart` callback wired to `runtime.onConfirmedStall` |
| `Sources/LidCodeApp/LidCodeApp.swift` | Fix hardcoded `show*` flags in `MenuBarContent.init`; always-draw-a-glyph fallback in `applyStatusBar`; wire `model.onNeedsRestart = restartApp`; call `AppRelaunchAgent.install()` and `SingleInstanceGuard.enforceOrExit()` |
| `Sources/LidCodeApp/AppRelaunchAgent.swift` | New file |
| `Sources/LidCodeApp/SingleInstanceGuard.swift` | New file |
| `Tests/LidCodeKitTest/BoundedSessionReadTest.swift` | New file |
| `Tests/LidCodeKitTest/WatchdogRelaunchTest.swift` | New file |
| `Tests/LidCodeKitTest/AIUsageCollectorTest.swift` | Extended with `collectBounded` timeout test |

**Public contracts touched:** `AgentSessionReader`'s public API is additive only (new protocol conformance). `RuntimeSnapshot`'s `Codable` surface gains one optional-defaulted field — back-compat preserved by the existing `decodeIfPresent` convention. `AppRequest`/`AppResponse` are untouched in this phase. `LidCodeRuntime`'s `sessionReader` init parameter type changes from a concrete class to a protocol it already conforms to — source-compatible for every existing call site (verified above).

**Blast radius:** `LidCodeRuntime.swift` (central, every test in `Tests/LidCodeKitTest/` that constructs a runtime touches code adjacent to this), `AgentSessionReader.swift`, `AwakeState.swift`, `AIUsageCollector.swift`, `AppModel.swift`, `LidCodeApp.swift`, two new small files. No change to `LidCodeHelper`, `LidCodeCli`, `Doctor.swift`, or the wire protocol.

**Verification evidence required to close Phase 1:** `swift build && swift test` green; the three new/extended test files passing; a manual run of the built app with every menu-bar toggle off showing a non-blank glyph; a log line confirming `runtime stalled` → `runtime recovered` cycle observed at least once in a deliberately induced slow-tick scenario (e.g. temporarily point `databaseURL` at a huge file in a debug build) — record the exact log lines in the phase completion report.

---

## Phase 2 — Session Truth, Alerts, Auto-Off, Settings UI

### 2.1 Codex `.blocked`/`.error` mapping — verified and unverified parts

**File:** `Sources/LidCodeKit/Session/NativeSessionReader.swift`, `parse(url:profile:size:)` (lines 91–171), Codex branch (lines 134–157).

**Verified against real data** (grepped ~500 real `.jsonl` files under `~/.codex/sessions`, see Research Findings): a Codex `event_msg` with `payload.type == "task_complete"` can carry a **non-null `payload.error`** object (e.g. `{"message": "You've hit your usage limit...", ...}` or `{"message": "Your access token could not be refreshed...", ...}`) alongside `payload.last_agent_message == null`. Today's mapping (line 141) does not look at this field:
```swift
case "task_started", "user_message": next = .running; event = "prompt_submit"
case "task_complete", "turn_complete", "turn_aborted": next = .finished; event = "stop"
```
**Fix** — split `task_complete` out and check for the error field:
```swift
case "task_started", "user_message": next = .running; event = "prompt_submit"
case "task_complete":
    let hasError = (payload["error"] as? [String: Any]) != nil
    next = hasError ? .error : .finished
    event = hasError ? "stop_failure" : "stop"
case "turn_complete", "turn_aborted": next = .finished; event = "stop"
```
This makes a Codex session that hit its usage limit or lost auth show up as `.error` (red badge, sticky — never pruned per `pruneAndTimeout`'s existing rule for `.error`/`.blocked` in `AgentSessionReader.swift`, and `NativeSessionReader.read(asOf:)`'s own staleness check at line 38–39 only prunes on *age*, not status, so this is consistent) instead of silently reading as a normal finish.

**Not verified — flagged explicitly, do not guess:** no "waiting for my approval" event was found in any of the ~500 real session files searched (`grep -ohE '"[a-z_]*approval[a-z_]*"'` only matched the config fields `approval_policy`/`approvals_reviewer`, never an event payload type). Codex's public event taxonomy is known to include approval-request-shaped events in some versions, but the exact `payload.type` string cannot be confirmed from this machine's data and must not be hardcoded from memory. **Required step before writing this part of the mapping:** during Phase 2 execution, start a real Codex session in a sandbox/approval mode that requires at least one approval (e.g. `codex --ask-for-approval` or whatever the installed Codex CLI's current flag is — check `codex --help` on this machine), trigger one approval prompt, and inspect the resulting `~/.codex/sessions/.../*.jsonl` file for the exact `event_msg.payload.type` (or `response_item` shape) it produces. Only then add the corresponding `case` mapping to `.blocked`. If this verification cannot be completed in the time available, **ship without this specific mapping** (leave approval-waiting Codex sessions as `.running` until the existing 600s `staleAfterSecond` timeout in `AgentSessionReader.swift:115`/`InternalSession.checkTimeout` demotes them, which is today's behavior and is not a regression) and record the gap explicitly in the phase completion report rather than shipping a guess.

### 2.2 `AlertMonitor` — session-complete, usage-threshold, lid-ending alerts

New file `Sources/LidCodeKit/Runtime/AlertMonitor.swift`:
```swift
import Foundation

/// One alert-worthy event, kept in a bounded ring for the CLI/MCP to read on demand
/// and also forwarded live through `LidCodeRuntime.onAlert`.
public struct AlertEvent: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case sessionCompleted, sessionWaiting, sessionErrored
        case usageWarning, usageCritical
        case lidEndingSoon, lidEnded
    }
    public var id: String
    public var kind: Kind
    public var message: String
    public var at: Date

    public init(id: String = UUID().uuidString, kind: Kind, message: String, at: Date = Date()) {
        self.id = id; self.kind = kind; self.message = message; self.at = at
    }
}

/// Pure-ish transition detector: given the previous and current tick's state, returns
/// the alerts that should fire this tick. Stateful only in the de-duplication sets it
/// must carry across ticks (which sessions/windows have already alerted), so the whole
/// thing is unit-testable without a real `LidCodeRuntime`.
public final class AlertMonitor: @unchecked Sendable {
    public struct Setting: Sendable {
        public var leadMinutesBeforeLidEnds: Int
        public var usageWarnPercent: Double
        public var usageCriticalPercent: Double
        public init(leadMinutesBeforeLidEnds: Int = 10, usageWarnPercent: Double = 80, usageCriticalPercent: Double = 95) {
            self.leadMinutesBeforeLidEnds = leadMinutesBeforeLidEnds
            self.usageWarnPercent = usageWarnPercent
            self.usageCriticalPercent = usageCriticalPercent
        }
    }

    private var previousStatusBySession: [String: AgentStatus] = [:]
    private var warnedUsageKey: Set<String> = []     // "<accountKey>:<window>:warn"/"critical", cleared on reset
    private var lastResetSeenAt: [String: Date] = [:] // accountKey:window -> resetsAt, to detect a rolled-over window
    private var hasWarnedLidEndingSoon = false
    private var hasWarnedLidEnded = false
    private var ring: [AlertEvent] = []
    private let ringLimit = 50

    public init() {}

    /// Called once per `LidCodeRuntime.tick()`. Returns every alert that should fire
    /// this tick (usually none).
    public func evaluate(
        sessions: AgentSessionSnapshot,
        usage: ClaudeUsage?,
        expiresAt: Date?,
        isClamshellActive: Bool,
        setting: Setting,
        now: Date = Date()
    ) -> [AlertEvent] {
        var fired: [AlertEvent] = []

        // Session completed / errored / waiting — edge-triggered on a status change.
        var nextStatus: [String: AgentStatus] = [:]
        for session in sessions.sessions {
            nextStatus[session.id] = session.status
            guard let previous = previousStatusBySession[session.id], previous != session.status else { continue }
            switch session.status {
            case .finished where previous == .running:
                fired.append(AlertEvent(kind: .sessionCompleted, message: "\(session.title) finished", at: now))
            case .error where previous != .error:
                fired.append(AlertEvent(kind: .sessionErrored, message: "\(session.title) hit an error", at: now))
            case .blocked where previous != .blocked:
                fired.append(AlertEvent(kind: .sessionWaiting, message: "\(session.title) is waiting for you", at: now))
            default: break
            }
        }
        previousStatusBySession = nextStatus

        // Usage thresholds — once per account per window per reset period.
        for account in usage?.accounts ?? [] where account.status == "ok" {
            for (window, value) in [("5h", account.fiveHour), ("7d", account.sevenDay)] {
                guard let value else { continue }
                let key = "\(account.key):\(window)"
                if let resetsAt = value.resetsAt, lastResetSeenAt[key] != resetsAt {
                    lastResetSeenAt[key] = resetsAt
                    warnedUsageKey.remove("\(key):warn")
                    warnedUsageKey.remove("\(key):critical")
                }
                if value.utilization >= setting.usageCriticalPercent, warnedUsageKey.insert("\(key):critical").inserted {
                    fired.append(AlertEvent(kind: .usageCritical, message: "\(account.label) \(window) usage at \(Int(value.utilization))%", at: now))
                } else if value.utilization >= setting.usageWarnPercent, warnedUsageKey.insert("\(key):warn").inserted {
                    fired.append(AlertEvent(kind: .usageWarning, message: "\(account.label) \(window) usage at \(Int(value.utilization))%", at: now))
                }
            }
        }

        // Lid-ending — early warning, then the actual end. Only meaningful while armed/active.
        if let expiresAt {
            let remaining = expiresAt.timeIntervalSince(now)
            if remaining <= TimeInterval(setting.leadMinutesBeforeLidEnds * 60), remaining > 0, !hasWarnedLidEndingSoon {
                hasWarnedLidEndingSoon = true
                fired.append(AlertEvent(kind: .lidEndingSoon, message: "Lid-closed protection ends in \(setting.leadMinutesBeforeLidEnds) minutes", at: now))
            }
            if remaining <= 0, !hasWarnedLidEnded {
                hasWarnedLidEnded = true
                fired.append(AlertEvent(kind: .lidEnded, message: "Lid-closed protection has ended", at: now))
            }
        } else {
            hasWarnedLidEndingSoon = false
            hasWarnedLidEnded = false
        }

        ring.append(contentsOf: fired)
        if ring.count > ringLimit { ring.removeFirst(ring.count - ringLimit) }
        return fired
    }

    public func recent(limit: Int) -> [AlertEvent] { Array(ring.suffix(limit)) }
}
```

Wiring into `LidCodeRuntime.swift`:
1. New stored property next to `history` (line 77): `private let alertMonitor = AlertMonitor()`.
2. New `Setting` fields in `Sources/LidCodeKit/Model/Setting.swift` (added with the same `decodeIfPresent` + default pattern as every other field): `isSessionAlertsOn: Bool` (default `true`), `isUsageAlertsOn: Bool` (default `true`), `isLidEndingAlertOn: Bool` (default `true`), `lidEndingLeadMinute: Int` (default `10`, range `1...60`), `usageWarnPercent: Int` (default `80`, range `50...99`), `usageCriticalPercent: Int` (default `95`, range `60...100`, must be `>` `usageWarnPercent`, enforced in `normalized()` the same way `memoryWarnSwapPercent`/`memoryCriticalSwapPercent` already are at lines 390–397). Add matching `SettingPatch` optional fields + `applied(to:)` branches, following the exact pattern already used for every other toggle in that file (`Sources/LidCodeKit/Ipc/SocketProtocol.swift`, `SettingPatch` struct, lines 42–171).
3. In `tick()`, after `agentSession = newAgentSession` and `usage = ClaudeUsageReader.read()` (or the bounded equivalent from Phase 1) and after `expiresAt`/`isClamshellActive` are current for this tick (i.e. after the timer-expiry early-return block, so an alert about "ending soon" never fires on a tick that is about to immediately stop the hold and report `lidEnded` in the same pass — place this call **after** the `if let deadline = expiresAt, Date() >= deadline { ...; return }` block, so by the time it runs, `expiresAt` is either still in the future or `nil` because `stopLocked` already cleared it; note that this means `lidEnded` can never actually fire from this path since the early return happens first — add the `lidEnded` alert instead from inside `stopLocked(reason: .timerExpired)` directly, as a one-line `onAlert?`-style call through the same wiring, since that is the only place that *knows* the timer genuinely expired. Simplify `AlertMonitor.evaluate`'s lid-ending section in light of this: it only ever needs to detect and fire `lidEndingSoon`; `lidEnded` is fired explicitly from `stopLocked` and from the manual-off path in `applyClamshellLocked`, not inferred from `expiresAt` reaching zero. Revise the sketch above accordingly during EXECUTE — this is exactly the kind of interaction the DECISIONS section flags as needing to be "defined clearly" and is called out here rather than glossed over.):
   ```swift
   let setting = AlertMonitor.Setting(
       leadMinutesBeforeLidEnds: self.setting.lidEndingLeadMinute,
       usageWarnPercent: Double(self.setting.usageWarnPercent),
       usageCriticalPercent: Double(self.setting.usageCriticalPercent))
   let firedAlerts = alertMonitor.evaluate(
       sessions: agentSession, usage: usage, expiresAt: expiresAt,
       isClamshellActive: isClamshellActive, setting: setting)
   for alert in firedAlerts {
       let allowed = (alert.kind == .sessionCompleted || alert.kind == .sessionWaiting || alert.kind == .sessionErrored) ? self.setting.isSessionAlertsOn
           : (alert.kind == .usageWarning || alert.kind == .usageCritical) ? self.setting.isUsageAlertsOn
           : self.setting.isLidEndingAlertOn
       guard allowed else { continue }
       log.append(LogEntry(kind: .note, detail: "alert: \(alert.message)"))
       onAlert?(alert.message)
   }
   ```
4. New public accessor on `LidCodeRuntime`, mirroring `recentLog(limit:)` (line 784): `public func recentAlert(limit: Int) -> [AlertEvent] { queue.sync { alertMonitor.recent(limit: limit) } }` (a `queue.sync` here is acceptable under the class's own documented exception for CLI-socket-handler-only APIs — this is reached only from the socket handler, never the main thread, same as `claim`/`renew`/`release`).
5. New `AppRequest` case in `Sources/LidCodeKit/Ipc/SocketProtocol.swift`: `case alerts(limit: Int)`, and new `AppResponse` case `case alertLog([AlertEvent])`. Wire in `AppModel.handleSync` (`Sources/LidCodeApp/AppModel.swift:449`): `case .alerts(let limit): return .alertLog(runtime.recentAlert(limit: limit))`.
6. New `lidcode alerts [-n 20]` CLI command in `Sources/LidCodeCli/main.swift`, modeled exactly on the existing `log` case (lines 369–371): parse `-n`, `send(.alerts(limit: limit))`, print each with its timestamp and kind.

### 2.3 Auto-off-when-done

New `Setting` field `isLidOffWhenDoneOn: Bool` (default `true`) + `SettingPatch.isLidOffWhenDoneOn`, same pattern as 2.2 step 2.

In `LidCodeRuntime.swift`, add a grace-tracked ivar next to `cooldownUntil` (line 158): `private var allSessionsFinishedSince: Date?`.

In `tick()`, after `hasRealWork`/`hasActiveSession` are computed (around line 1337–1339) and **only when `isClamshellArmed && isClamshellActive`** (so this never touches a user who never turned closed-lid mode on), add:
```swift
if isClamshellArmed, isClamshellActive, setting.isLidOffWhenDoneOn {
    if hasActiveSession {
        allSessionsFinishedSince = nil
    } else {
        if allSessionsFinishedSince == nil { allSessionsFinishedSince = Date() }
        if Date().timeIntervalSince(allSessionsFinishedSince!) >= Self.autoOffGraceSecond {
            log.append(LogEntry(kind: .note, detail: "auto-off: all sessions finished, turning closed-lid protection off"))
            onAlert?("All sessions finished — lid-closed protection turned off")
            isClamshellArmed = false
            persistLocked()
            setClamshellLocked(false)
            allSessionsFinishedSince = nil
        }
    }
} else {
    allSessionsFinishedSince = nil
}
```
with `public static let autoOffGraceSecond: TimeInterval = 90` (new constant next to `stallAfterSecond`) — chosen to be longer than one `activityWindow + activityGrace` cycle (75s, `AgentSessionReader.swift:126,130`) so a session that is merely between-turns (not actually finished) cannot trip auto-off, but short enough to be useful. Placement in `tick()`: after the existing `shouldHold`/auto-arm block (around line 1404–1406) and before the `guard isHeld || isClamshellActive else { publish(); return }` line (1417), since this logic needs `isClamshellActive`'s current-tick value, not last tick's.

This directly answers decision 4's required interplay: it only engages when the user explicitly armed closed-lid mode (`isClamshellArmed`), never fights `HoldMode.smart`'s own idle-release (`idleReleaseSecond`, which releases the *hold*/assertion, a different and already-existing mechanism this does not duplicate or race — the hold-release path and the clamshell-disarm path are independent and can both fire, in either order, without conflict since `setClamshellLocked(false)` only ever changes `isClamshellActive`/`disablesleep`, never `isHeld`), and never auto-*arms* anything, only auto-*disarms*.

### 2.4 Settings UI

`Sources/LidCodeApp/View/SettingSection.swift`: add, inside the existing `if isExpanded { ... }` block, after the existing `Toggle("Connect to Warp", ...)` (lines 46–50):
```swift
Divider().opacity(0.5)

Toggle("Turn off lid-closed mode when sessions finish", isOn: Binding(
    get: { setting.isLidOffWhenDoneOn },
    set: { model.updateSetting(SettingPatch(isLidOffWhenDoneOn: $0)) }
))

Toggle("Alert when a session finishes or needs you", isOn: Binding(
    get: { setting.isSessionAlertsOn },
    set: { model.updateSetting(SettingPatch(isSessionAlertsOn: $0)) }
))

Toggle("Alert near usage limits", isOn: Binding(
    get: { setting.isUsageAlertsOn },
    set: { model.updateSetting(SettingPatch(isUsageAlertsOn: $0)) }
))

Toggle("Warn before lid-closed protection ends", isOn: Binding(
    get: { setting.isLidEndingAlertOn },
    set: { model.updateSetting(SettingPatch(isLidEndingAlertOn: $0)) }
))
```
No new Stepper for `lidEndingLeadMinute`/usage percentages in this pass — ship with the defaults (10 min, 80%/95%) and the CLI (`lidcode set --lid-ending-lead 15m` etc., add matching flags to the existing `case "set":` block in `main.swift` following the exact `flagValue(...)`-then-assign pattern already used for every other threshold there) as the tunable surface, consistent with the existing split between "everyday preferences" in the SwiftUI drawer and "technical thresholds" in the CLI (see the doc comment at the top of `SettingSection.swift`, line 4).

### 2.5 Tests to add (Phase 2)

New file `Tests/LidCodeKitTest/AlertMonitorTest.swift` — pure unit tests against `AlertMonitor` directly (no runtime needed, by design):
- `testSessionCompletedFiresOnRunningToFinishedOnly()` — running→finished fires once; finished→finished (no change) does not; blocked→finished does not (only running→finished per the spec in 2.2).
- `testSessionWaitingAndErroredFireOnce()`.
- `testUsageWarningThenCriticalBothFireOnceAcrossRisingUtilization()` — feed 70% (no fire), 82% (warn fires), 96% (critical fires), 97% (nothing — already warned at this window), then a new `resetsAt` (both re-arm).
- `testUsageThresholdsDoNotRefireWithinSameWindow()`.
- `testLidEndingSoonFiresOnceAtLeadWindowAndResetsWhenExpiresAtClears()`.

Extend `Tests/LidCodeKitTest/SessionTimerTest.swift` or add `Tests/LidCodeKitTest/AutoOffWhenDoneTest.swift`:
- `testAutoOffDisarmsClamshellAfterGraceWhenAllSessionsFinish()` — use `setAgentSessionForTest` to go from an active session to `.empty`, advance time past `autoOffGraceSecond` via the existing `tickForTest()`/backdating seams, assert `isClamshellArmed`/`isClamshellActive` both become `false` and `setting.isLidOffWhenDoneOn` default is honored.
- `testAutoOffDoesNotDisarmDuringGraceWindow()`.
- `testAutoOffNeverEngagesWhenSettingIsOff()`.
- `testAutoOffDoesNotFightManualHold()` (i.e. a plain `isHeld` hold with no clamshell armed is never touched).

Extend `Tests/LidCodeKitTest/NativeSessionTest.swift`:
- `testCodexTaskCompleteWithErrorFieldMapsToErrorStatus()` — construct a fixture JSONL line matching the verified real shape (`payload.type == "task_complete"`, non-null `payload.error`), assert `.error`.
- `testCodexTaskCompleteWithoutErrorFieldStillMapsToFinished()` (regression guard for the existing behavior).

### 2.6 Phase 2 touchpoints summary

| File | Change |
|---|---|
| `Sources/LidCodeKit/Session/NativeSessionReader.swift` | Codex `task_complete` branch split into error/finished |
| `Sources/LidCodeKit/Runtime/AlertMonitor.swift` | New file |
| `Sources/LidCodeKit/Runtime/LidCodeRuntime.swift` | New `alertMonitor`, `autoOffGraceSecond`, `allSessionsFinishedSince`; tick() wiring for alerts + auto-off; new `recentAlert(limit:)` |
| `Sources/LidCodeKit/Model/Setting.swift` | 7 new fields + defaults + `normalized()` clamps + migration-safe decode |
| `Sources/LidCodeKit/Ipc/SocketProtocol.swift` | New `SettingPatch` fields; new `AppRequest.alerts(limit:)`; new `AppResponse.alertLog([AlertEvent])` |
| `Sources/LidCodeApp/AppModel.swift` | New `.alerts` case in `handleSync` |
| `Sources/LidCodeApp/View/SettingSection.swift` | 4 new toggles |
| `Sources/LidCodeCli/main.swift` | New `alerts` command; new `set` flags for lead-minutes/usage thresholds |
| `Tests/LidCodeKitTest/AlertMonitorTest.swift` | New file |
| `Tests/LidCodeKitTest/AutoOffWhenDoneTest.swift` | New file |
| `Tests/LidCodeKitTest/NativeSessionTest.swift` | Extended |

**Public contracts touched:** `AppRequest`/`AppResponse` gain additive cases (wire-compatible: `Codable` enum cases are additive-safe for this hand-rolled JSON framing as long as no existing case's associated values change — confirmed none do). `Setting`/`SettingPatch` gain additive, defaulted fields (back-compat preserved).

**Blast radius:** `LidCodeRuntime.swift` tick() (same hot path as Phase 1 — execute Phase 2 only after Phase 1 is merged/verified to avoid compounding diffs in one function), `Setting.swift`, `SocketProtocol.swift`, `NativeSessionReader.swift`, one new Kit file, one CLI file, one SwiftUI file.

**Verification evidence required to close Phase 2:** `swift build && swift test` green; all new test files passing; the Codex `.error` mapping fixture test passing against the real verified JSON shape (paste the actual anonymized line used in the test into the phase completion report); an explicit statement of whether the Codex approval→`.blocked` live verification (2.1) was completed, and if not, that it was deliberately deferred rather than guessed.

---

## Phase 3 — MCP Server

### 3.1 Protocol core (testable, in `LidCodeKit`)

New files under `Sources/LidCodeKit/Mcp/`:

**`McpWire.swift`** — JSON-RPC 2.0 envelope types:
```swift
import Foundation

public struct McpRequest: Codable, Sendable {
    public var jsonrpc: String = "2.0"
    public var id: McpId?
    public var method: String
    public var params: [String: McpValue]?
}

/// JSON-RPC ids are string OR number OR null. A notification (no reply expected) has
/// no id at all, which is distinct from `id: null` — both must round-trip correctly.
public enum McpId: Codable, Sendable, Equatable { case string(String), number(Int), null }

/// A minimal untyped-JSON value so `params`/`result` can carry arbitrary tool
/// arguments/results without a second JSON library or a giant fixed schema. This is
/// the same shape problem `AppRequest`'s `Codable` enum already solves for a fixed set
/// of cases; MCP's `params` are open-ended per method, so a value type is used instead.
public indirect enum McpValue: Codable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), null
    case array([McpValue]), object([String: McpValue])
    // Codable conformance: standard decode-by-trying-each-case / encode-by-switch,
    // mirroring the common "AnyCodable" pattern — implement directly, no dependency.
}

public struct McpResponse: Codable, Sendable {
    public var jsonrpc: String = "2.0"
    public var id: McpId
    public var result: McpValue?
    public var error: McpError?
}

public struct McpError: Codable, Sendable {
    public var code: Int
    public var message: String
}
```

**`McpServer.swift`** — the dispatcher, with the socket dependency injected so it is testable without a real Unix socket:
```swift
import Foundation

/// Everything the MCP server needs from the running app, abstracted so tests can
/// inject a fake instead of a real `LineSocketClient` against a real socket.
public protocol AppControlling: Sendable {
    func send(_ request: AppRequest, timeoutSecond: Int) -> AppResponse
}

/// Adapts the existing CLI socket client to `AppControlling`. Lives here, not in
/// `LidCodeCli`, so `McpServer` stays testable at the `LidCodeKit` level.
public struct LiveAppControl: AppControlling {
    public init() {}
    public func send(_ request: AppRequest, timeoutSecond: Int = 5) -> AppResponse {
        let client = LineSocketClient(path: LidCodePath.appSocket.path)
        do {
            try client.connect(timeoutSecond: timeoutSecond)
            return try client.roundTrip(request, expecting: AppResponse.self)
        } catch {
            return .failed("LidCode app is not reachable: \(error.localizedDescription)")
        }
    }
}

/// Hand-rolled MCP server: `initialize`, `notifications/initialized`, `tools/list`,
/// `tools/call`, `ping`. One JSON object per line on stdin, one per line on stdout —
/// the same newline framing `Wire` already uses for the app socket, which is why this
/// type does not need a different serialization story.
public final class McpServer {
    private let app: AppControlling
    public init(app: AppControlling = LiveAppControl()) { self.app = app }

    /// Pure request→response mapping. No stdin/stdout here — `runStdio()` (the only
    /// non-testable part) is a thin loop around this.
    public func handle(_ requestData: Data) -> Data? {
        // decode McpRequest; dispatch on method; encode McpResponse (or nil for a
        // notification, which gets no reply per JSON-RPC 2.0 and per MCP's
        // "notifications/initialized" having no response).
        ...
    }

    public static func runStdio(app: AppControlling = LiveAppControl()) {
        let server = McpServer(app: app)
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8), !data.isEmpty else { continue }
            if let replyData = server.handle(data) {
                FileHandle.standardOutput.write(replyData)
                FileHandle.standardOutput.write(Data([0x0A]))
            }
        }
    }
}
```

**`McpTools.swift`** — the 8 tools, each a small pure function from `AppControlling` + decoded arguments to an `McpValue` result:
1. `lidcode_status` — `app.send(.status)`; on `.snapshot(let s)`, return an object with `isRunning: true`, `isHeld`, `isClamshellActive`, `isClamshellArmed`, `physicalLid`, `remainingSecond`/`remainingDisplay`(from `RuntimeSnapshot.remainingDisplay`/`remainingSecond`), `battery`, `thermal`, `activeSessionCount` (`s.agentSession.activeCount`), `isStalled`. On `.failed`, return `isRunning: false` plus a `lidcode_restart_app` hint string, and (per decision 2) attempt one `.status` retry after calling the same relaunch path as tool 8 only if a dedicated flag is passed — **do not** auto-restart on every `status` call, since that would make a read-only query have a destructive side effect; keep auto-try explicit and opt-in via an `autoRestartIfDown: Bool` argument defaulting to `false`.
2. `lidcode_lid` — args `{on: Bool, minutes: Int?, mode: String?}`; maps to `AppRequest.clamshell(isOn:second:mode:)`, `mode` parsed via `HoldMode(rawValue:)` defaulting to `.manual` to match the CLI's own default at `main.swift:321`.
3. `lidcode_usage` — `app.send(.status)`, extract `s.usage?.accounts` into an array of `{key, label, provider, fiveHourPercent, fiveHourResetsAt, sevenDayPercent, sevenDayResetsAt, status}`.
4. `lidcode_sessions` — `app.send(.status)`, extract `s.agentSession.sessions` into `{id, agent, title, project, status, lastSeenAt, cwd}` per session — this is "running sessions (active vs idle) with titles" from the user's request, served directly from the already-corrected session truth (Phase 2).
5. `lidcode_alerts` — args `{limit: Int?}`; maps to the new `AppRequest.alerts(limit:)` from Phase 2; **hard dependency on Phase 2** — if Phase 2 has not landed, this tool is a stub returning an explicit "not available in this build" error rather than crashing, so Phase 3 can still be developed/tested independently if sequencing ever needs to change.
6. `lidcode_guard` — args `{battery: Bool?, thermal: Bool?}`; maps to `AppRequest.updateSetting(SettingPatch(isBatteryGuardOn:isThermalGuardOn:))`, exactly mirroring the CLI's existing `guard` command (`main.swift:273–289`) — same semantics, same wire call, different transport.
7. `lidcode_settings` — args `{patch: object?}` for writes (subset: `isLidOffWhenDoneOn`, `lidEndingLeadMinute`, `usageWarnPercent`, `usageCriticalPercent`, `isSessionAlertsOn`, `isUsageAlertsOn`, `isLidEndingAlertOn`), or a read when `patch` is absent, returning the current `AppRequest.settingList` text lines verbatim (reuse, do not re-derive).
8. `lidcode_restart_app` — args `{}`; runs `/usr/bin/open -n /Applications/LidCode.app` via `ShellCommand.run` (bounded) if the bundle exists at that fixed path, else returns an error naming the expected path; this is intentionally a dumb, generic relaunch (same shape as `AppDelegate.restartApp()`'s external half) rather than anything socket-aware, since by definition this tool is reached for an app that is *not* responding on its socket.

### 3.2 CLI wiring

`Sources/LidCodeCli/main.swift`: add a new case in the dispatch `switch` (after `case "doctor":`, before `case "--version"`):
```swift
case "mcp":
    McpServer.runStdio()
```
No argument parsing needed — `claude mcp add` invokes the binary directly with no flags for a stdio server. Add one line to the `lidcode` with-no-arguments help text (the triple-quoted string at lines 220–250): `"  lidcode mcp                       run as an MCP server for Claude Code (stdio)"`.

### 3.3 Registration

Both registrations target the **installed** CLI binary path, not the repo build output. Confirm the actual installed path before writing the registration command — per `Script/install-cli.sh`, the default install target is `~/.local/bin/lidcode` (no `--system` flag used); `AppModel.installCLI()` (`AppModel.swift:36`) independently symlinks `~/.local/bin/lidcode` → the bundle's `Contents/Helpers/lidcode`. Resolve `which lidcode` or `readlink -f ~/.local/bin/lidcode` at execution time rather than assuming.

1. Default account (`~/.claude.json`, confirmed present, `mcpServers` key already exists with 2 entries):
   ```
   claude mcp add --scope user lidcode -- <resolved-path-to-lidcode> mcp
   ```
2. Second account (`CLAUDE_CONFIG_DIR=~/.claude-advo`, confirmed to be an **empty directory** — no `.claude.json` inside it yet):
   ```
   CLAUDE_CONFIG_DIR=~/.claude-advo claude mcp add --scope user lidcode -- <resolved-path-to-lidcode> mcp
   ```
   Using the `claude mcp add` CLI (not hand-editing JSON) is deliberate specifically because this config directory has no existing file to merge into — the CLI creates it correctly; hand-writing a `~/.claude-advo/.claude.json` from scratch risks omitting required sibling keys the real `claude` binary expects.
3. Verify with `claude mcp list` (default account) and `CLAUDE_CONFIG_DIR=~/.claude-advo claude mcp list` (second account) showing `lidcode: ... - ✓ Connected` (or the installed Claude Code version's equivalent connected-state indicator — confirm the exact wording live during Phase 3 execution rather than assuming it matches an older CLI version's output).

### 3.4 Tests to add (Phase 3)

New file `Tests/LidCodeKitTest/McpServerTest.swift`:
- `testInitializeHandshake()` — send an `initialize` request, assert a well-formed result with `protocolVersion`/`capabilities`/`serverInfo`.
- `testNotificationsInitializedProducesNoReply()` — assert `handle(_:)` returns `nil` for a request with no `id`.
- `testToolsListReturnsAllEightTools()` — assert names, and that each has a `description` and an `inputSchema`.
- `testToolsCallStatusForwardsToAppControllingAndShapesResult()` — inject a fake `AppControlling` returning a canned `.snapshot(...)`, call `tools/call` for `lidcode_status`, assert the JSON result's fields match.
- `testToolsCallLidForwardsClamshellRequestWithCorrectArguments()` — assert the fake receives `AppRequest.clamshell(isOn: true, second: 600, mode: .manual)` for `{on: true, minutes: 10}`.
- `testToolsCallWhenAppUnreachableReturnsIsRunningFalseWithoutCrashing()` — fake returns `.failed(...)`; assert graceful shape, no auto-restart side effect unless explicitly requested.
- `testUnknownMethodReturnsJsonRpcMethodNotFoundError()`.
- `testMalformedJsonLineIsIgnoredNotCrashing()` (defensive — `runStdio`'s `readLine` loop must survive a garbage line from a misbehaving client).

### 3.5 Phase 3 touchpoints summary

| File | Change |
|---|---|
| `Sources/LidCodeKit/Mcp/McpWire.swift` | New file |
| `Sources/LidCodeKit/Mcp/McpServer.swift` | New file |
| `Sources/LidCodeKit/Mcp/McpTools.swift` | New file |
| `Sources/LidCodeCli/main.swift` | New `mcp` case; help text line |
| `Tests/LidCodeKitTest/McpServerTest.swift` | New file |

**Public contracts touched:** none existing — this phase is purely additive (new types, new CLI subcommand, no changes to `AppRequest`/`AppResponse`/`Setting` beyond what Phase 2 already added and this phase consumes read-only).

**Blast radius:** fully isolated to new files + one new `switch` case + one help line in `main.swift`. Zero risk to the runtime/menu-bar code paths touched in Phases 1–2.

**Verification evidence required to close Phase 3:** `swift build && swift test` green; all `McpServerTest` cases passing; `claude mcp list` showing `lidcode` connected in both config scopes; one real `tools/call` for `lidcode_status` through the actual `claude` CLI (e.g. `claude mcp call-tool lidcode lidcode_status '{}'` if that command exists in the installed Claude Code version, or equivalent manual stdio round-trip with `echo ... | lidcode mcp`) showing a real, non-fake response against the running app.

---

## Phase 4 — Build, Install, Live Verification, Screenshots

### 4.1 Version bump

`Sources/LidCodeKit/Model/LidCodeVersion.swift` line 15: `"0.2.1"` → `"0.2.2"`. Keep the literal on one line per the file's own doc comment (the release workflow's `sed` depends on this exact shape).

### 4.2 Build

```
Script/build-app.sh release
```
Confirms `dist/LidCode.app` is produced, signed (checks `security find-identity`-derived identity automatically per the script), and contains the updated CLI/helper binaries at `Contents/Helpers/`.

### 4.3 Install

```
osascript -e 'quit app "LidCode"' 2>/dev/null || true   # in case a stray instance is running
rm -rf /Applications/LidCode.app
cp -R dist/LidCode.app /Applications/LidCode.app
open -n /Applications/LidCode.app
```
Since `ps aux` currently shows **no** `LidCode` process running (only the root helper daemon), the quit step is a no-op safety net, not a required step — note this explicitly in the completion report so it is clear the "quit" was defensive, not evidence of a prior stuck instance being killed.

### 4.4 CLI install + MCP registration

```
Script/install-cli.sh              # installs to ~/.local/bin/lidcode by default
claude mcp add --scope user lidcode -- "$HOME/.local/bin/lidcode" mcp
CLAUDE_CONFIG_DIR="$HOME/.claude-advo" claude mcp add --scope user lidcode -- "$HOME/.local/bin/lidcode" mcp
claude mcp list
CLAUDE_CONFIG_DIR="$HOME/.claude-advo" claude mcp list
```

### 4.5 Live verification checklist

- [ ] `ps aux | grep LidCode` shows exactly one `LidCode` process (confirms `SingleInstanceGuard` did not block the real launch and nothing double-launched).
- [ ] `defaults read /Applications/LidCode.app/Contents/Info.plist CFBundleShortVersionString` → `0.2.2`.
- [ ] `lidcode --version` → `0.2.2` (confirms the CLI was rebuilt, not stale).
- [ ] Menu bar glyph visible immediately on launch, and after toggling every `menuBarShow*` setting off (via `lidcode set` or the drawer) and back on.
- [ ] `lidcode lid on --timer 2m` via the real CLI → lid-closed glyph appears; after ~1m50s, an OS notification fires for `lidEndingSoon`; at timer expiry, the hold ends and the menu reflects it (existing `.timerExpired` path, now also alerted per 2.2's wiring note).
- [ ] Start a real Claude or Codex session in a watched directory; confirm `lidcode_sessions` (via a manual `tools/call` or `lidcode status`) shows it `.running`, then `.finished` on completion, and a `sessionCompleted` OS notification fires.
- [ ] Toggle `isLidOffWhenDoneOn` on, arm lid-closed mode, finish the only active session, wait >90s, confirm closed-lid protection turns itself off and an alert fires.
- [ ] `lidcode guard battery off` then re-check Settings drawer shows "Override battery" — confirms the previously-uninstalled guard row is now live.
- [ ] Watchdog/relaunch smoke test: find the running PID, `kill -STOP <pid>`, wait 2 minutes, `kill -CONT <pid>` — confirms the process did not vanish and, separately, that a deliberately *un-resumed* `SIGSTOP`'d process cannot be distinguished from a real hang by the watchdog (a frozen-via-SIGSTOP process cannot run its own watchdog code either, so this specific test only proves the OS/process survives suspension, not that the in-process watchdog fires — that requires an actual wedged-syscall repro, which is why 1.1/1.2's unit tests, not this manual step, are the real proof for the in-process watchdog; document this nuance in the report rather than overclaiming what the manual test shows).
- [ ] Crash-relaunch smoke test: `kill -9 <pid>`, confirm a new `LidCode` process appears within a few seconds (proves the `com.lidcode.app` LaunchAgent's `KeepAlive.SuccessfulExit=false`), then do a normal Quit via the menu and confirm it does **not** relaunch.

### 4.6 Screenshots

Target directory: `~/Downloads/ADVO/LIDCODE/Screenshots/reliability-and-mcp-2026-10-19/` — check `~/Downloads/ADVO/` first for an existing folder with a matching or superseding name before creating a new one, per the plan brief's instruction.
- Settings drawer showing the 4 new toggles (2.4) plus the pre-existing but newly-shippable `guardRow` (battery/temp overrides).
- Menu bar glyph in at least two states (idle, lid-closed-active) to document the blank-glyph fix's visible effect.
- A terminal screenshot of `claude mcp list` showing `lidcode` connected.

### 4.7 Phase 4 touchpoints summary

| File | Change |
|---|---|
| `Sources/LidCodeKit/Model/LidCodeVersion.swift` | `0.2.1` → `0.2.2` |
| `/Applications/LidCode.app` | Replaced (not a repo file; a deployment target) |
| `~/.local/bin/lidcode` | Reinstalled |
| `~/.claude.json`, `~/.claude-advo/.claude.json` | New `mcpServers.lidcode` entry (second file created fresh) |

**Verification evidence required to close Phase 4:** every checklist item in 4.5 checked off with its observed result recorded (not just "done" — the actual PID, version string, and timestamps of the notifications seen), plus the three screenshots saved to the target directory and their paths recorded in the completion report.

---

## Cross-Phase Risks and Mitigations

| Risk | Mitigation |
|---|---|
| Changing `sessionReader`'s stored type to a protocol breaks an untested call site | Verified by grep (Phase 1, §1.1 step 2) — only one external construction site, and it remains compatible. Re-run the grep after the edit as a final check before moving to Phase 2. |
| `AlertMonitor`'s de-dup state (per-session status map, per-window warned set) grows unbounded over a very long uptime if sessions churn constantly | `previousStatusBySession` is naturally bounded by `AgentSessionSnapshot.sessions`, which `AgentSessionReader`/`NativeSessionReader` already prune (30-minute staleness); add an explicit test (`testAlertMonitorPrunesStaleSessionKeys` or fold into existing dedupe tests) confirming a session that disappears from `sessions` also disappears from `previousStatusBySession` on the next `evaluate` call, to avoid a slow leak — implement by rebuilding `previousStatusBySession` from only the sessions present each call (already the sketch's behavior via `nextStatus`/`previousStatusBySession = nextStatus`, so this is confirmed by construction, not a gap — call out in the test anyway as a regression guard). |
| The Codex approval→`.blocked` mapping (2.1) ships unverified or not at all | Explicitly scoped as optional in this plan; Phase 2 completion report must state its status either way. Not a blocker for Phases 3–4. |
| MCP tool `lidcode_restart_app` could be invoked in a loop by a misbehaving client | Out of scope to rate-limit inside the MCP server itself for v1 — `ShellCommand`'s own timeout bounds each individual call, and `open -n` on an already-running app is a documented no-op-ish launch rather than a crash risk. Flag as a backlog item if it becomes a real problem. |
| Two Claude account scopes (`~/.claude.json`, `~/.claude-advo`) could drift if only one is updated in a future change | Document the dual-registration requirement in this plan's completion report so `vc-update-process-agent` can capture it as a durable note if this repo gains a `process/context/` tree later. |

---

## Resume and Execution Handoff

**Selected plan file (pass this exact path to EXECUTE):**
`/Users/princewagan/lidcode/process/features/reliability-and-mcp/active/reliability-and-mcp_PLAN_19-10-26.md`

**Execution order:** Phase 1 → Phase 2 → Phase 3 → Phase 4, strictly sequential. Do not start Phase 2 until Phase 1's `swift build && swift test` is green and its manual verification (§1.6) is recorded. Phase 3 can technically be developed in isolation (its only soft dependency is Phase 2's `AppRequest.alerts` case for one of its 8 tools, and that tool is specified to degrade gracefully if absent — §3.1 item 5) but should still follow Phase 2 in this execution to keep the phase-completion reports linear and avoid a confusing "tools/list includes a tool that returns a stub" state in the delivered product.

**Per-phase completion artifact:** a short report per phase (not a new plan) at `process/features/reliability-and-mcp/reports/phase-N-completion_<dd-mm-yy>.md`, each containing: the verification evidence listed at the end of that phase's section above, the exact `swift test` output summary (pass count), and any deviation from this plan with rationale (per the project's own change-management expectations for a COMPLEX plan).

**If execution is interrupted and resumed later:** re-read this file in full before continuing — do not resume from a partial memory of "which phase was in progress." Check `git status`/`git log` against the touchpoint tables above to determine the actual last-completed phase if the completion reports are missing or ambiguous.

**Known open questions carried into EXECUTE (not blockers, but must be resolved there, not guessed here):**
1. The exact Codex "waiting for approval" event shape (§2.1) — requires a live-triggered approval during Phase 2.
2. Whether `MemoryReader.read()`'s subprocess calls are already fully bounded (§1.1 step 7) — a one-file read to confirm before deciding whether any change is needed there at all.
3. Whether `--render-preview` invocations need to coexist with a running app instance for `SingleInstanceGuard` (§1.5 step 3) — check existing CI/test usage of `--render-preview` before finalizing the guard's placement.

---

## Amendment 2 — review-fix pass (19-10-26)

A pre-install code review (`process/features/reliability-and-mcp/reports/reliability-and-mcp_review1_19-10-26.md`) found Critical/High/Medium/Low defects in the Phase 1–3 implementation before it was installed. This amendment records the design decisions used to fix every item, as directed by the orchestrator. Full item→fix→test mapping is in `process/features/reliability-and-mcp/reports/reliability-and-mcp_reviewfix_report_19-10-26.md`.

### A. Auto-off-when-done contract (Critical #1)

Auto-off fires only when **all** of the following hold:

- `setting.isLidOffWhenDoneOn` is on, lid mode is armed **and** actively applied (`isClamshellArmed && isClamshellActive`), and this specific arm did not opt out with "keep until timer" (`isClamshellKeepUntilTimer == false`).
- Work has been seen **since this arm** (`hasSeenWorkSinceArm`, reset to `false` on every arm — menu toggle, `lidcode lid on`, `lidcode_lid`). A fresh arm with no work yet never starts the grace clock.
- There has been **no** work, continuously, for `autoOffGraceSecond` (90s). Any work resets the clock.

"Work" = a `.running` session, OR a `.blocked` session (waiting on the user is not "done"), OR any non-process lease (hook leases, `lidcode -- <cmd>`, explicit `claim`s). `AgentSessionSnapshot.blockedCount` was added alongside the existing `activeCount` to make the `.blocked` check possible.

Opt-out is an explicit field (`keepUntilTimer: Bool`), not an overload of `HoldMode`, per the plan's own original decision #4 (changing `HoldMode.smart`'s meaning would break existing semantics). Threaded through `AppRequest.clamshell`, `LidCodeRuntime.setClamshell`/`setClamshellBlocking`/`applyClamshellLocked`, the CLI's `lidcode lid` (`--auto-off-when-done on` to opt IN; default is opted OUT, preserving the CLI's documented fixed-duration contract), and MCP's `lidcode_lid` (`keep_until_timer: true` to opt OUT; default is opted IN, i.e. auto-off applies). The menu UI's `AppModel.setClamshell`/`enableClamshell` calls use the function default (`false` = auto-off applies).

### C. Watchdog (High #2, #7) — prioritized ahead of B per the stall-order fallback

- **Lid-closed defer.** A confirmed main-thread stall is deferred (re-checked every sweep, not dropped) while `isClosedLidProtectionActive` (read from the lock-guarded `cachedSnapshot`, never the queue-confined ivars directly from `watchdogQueue`). The queue-stall relaunch path (`fireConfirmedStall`/`performQueueStallEscalationCheck`) deliberately does **not** consult this — the safety governor cannot run on a wedged queue at all, so relaunching is the safe failure there regardless of the lid.
- **`HelperInstaller` admin-prompt pause.** `LidCodeRuntime.pauseMainThreadWatchdog(forSecond:)`/`resumeMainThreadWatchdog()` (capped at 600s) tell the watchdog to treat the main thread as healthy for the duration. Wired around `HelperInstaller.install()`'s synchronous `NSAppleScript` call via two new closures (`willBlockMainThread`/`didUnblockMainThread`) passed from `AppModel.installHelper()`. `LidCodeHelper` itself is unchanged, as required.
- **Monotonic stall timing.** `cachedTickUptime`/`lastMainBeatUptime` (in `ProcessInfo.systemUptime` terms, which does not advance during sleep) now drive `isStalledByUptime`/`isMainThreadStalled`/the watchdog's confirm-count math. The existing Date-based `cachedTickAt`/`isStalled` stay for the public display API only. `recoverAfterWake()` additionally resets every watchdog confirm-counter on `watchdogQueue` as a second line of defense against a sweep landing right at a sleep/wake boundary.
- **Relaunch cap.** New `RelaunchLimiter` (`Sources/LidCodeKit/Runtime/RelaunchLimiter.swift`) persists relaunch timestamps under `~/.lidcode/relaunch-history.json` (injectable path) and allows at most `maxPerHour = 3` within any trailing hour; a denied attempt is not itself recorded (so the cap drains at a steady rate rather than extending itself), logs once, and posts one `onAlert` notification instead of relaunching.

### B. Launch ownership (High #5, Medium #6)

- **One launchd-owned copy.** `LaunchAgentPlist.build` now produces `RunAtLoad: true`, `KeepAlive.SuccessfulExit: false`, `ThrottleInterval: 10`, `LimitLoadToSessionType: "Aqua"`, `ProcessType: "Interactive"`. `AppRelaunchAgent.reconcile(isSupervised:)` (renamed from `install()`) is the single decision point: only acts when the running bundle is `/Applications/LidCode.app` (`LaunchSupervision.isInstalledBundle`); a launchd-started copy never calls `launchctl bootout`/`bootstrap` on itself (only rewrites the plist file content, if changed, for the *next* bootstrap); an unsupervised copy with the agent already installed attempts `launchctl kickstart` and hands off (returns `false` → caller `exit(0)`), falling back to staying unsupervised if kickstart fails (never zero copies); a first-ever unsupervised launch writes the plist and bootstraps it, then hands off the same way.
- **Supervision detection.** `LaunchSupervision.isStartedByLaunchd(environment:label:)` checks `XPC_SERVICE_NAME == label` (launchd sets this to the job's `Label` for a process it started; a Finder/LaunchServices launch gets a different, non-matching value). Computed once at launch (`AppDelegate.isSupervised`) and reused by every relaunch decision.
- **Single-instance lock.** `SingleInstanceLock` (new, `flock(LOCK_EX|LOCK_NB)` on `~/.lidcode/app.lock`, with a 3s retry window) replaces the `NSRunningApplication` enumeration race. `SingleInstanceGuard.enforceOrExit(isSupervised:)` calls `_exit(1)` on a losing supervised copy (so `KeepAlive` retries) or `exit(0)` on a losing unsupervised one.
- **Relaunch paths.** `MainThreadWatchdogRelauncher.relaunchAndExit(reason:isSupervised:)`: supervised → `_exit(1)` (no detached shell at all — `KeepAlive` handles it); unsupervised → a detached `kill -0` pid-wait loop (SIGKILL after a 10s timeout for a hung old copy) that passes the bundle path as a positional shell argument (`"$2"`), never string-interpolated. `AppDelegate.restartApp()` (Force Restart) and `McpTools.restartApp` (`lidcode_restart_app`) both: supervised → `launchctl kickstart -k` off main; `lidcode_restart_app` additionally `pkill -f` the installed executable path FIRST, so a HUNG-but-still-running copy is actually recoverable (previously `open -n` alone did nothing against it — the new copy's own guard just lost the race and exited).
- Blocking `launchctl`/`pkill` calls are dispatched off main everywhere (`DispatchQueue.global(qos: .utility).async` in `AppDelegate`, inside `restartApp()`, inside `AppRelaunchAgent`).

### D. Bounded reads (High #3, #4)

- **Real in-flight guard.** `isSessionReadInFlight`/`isUsageReadInFlight` (queue-confined) now actually prevent a second concurrent read from starting while one is still running on `fileReaderQueue` — the previous version's doc comment claimed this but never implemented it, so a sustained wedge piled up one new blocked thread per tick.
- **Late-result handoff.** `pendingSessionResult`/`pendingUsageResult` carry a read's result from `fileReaderQueue` back onto `queue` (via a guarded `queue.async`, never discarded), consumed by the NEXT tick's bounded-read call instead of being thrown away. The hand-off closure checks the in-flight flag before writing, so a result already consumed synchronously (landed inside the wait) cannot be redelivered as a stale duplicate.
- **Shorter wait.** `sessionReadTimeoutSecond` lowered from 4 tick-intervals (20s) to 2s.
- **Staleness excluded from keep-awake.** `sessionDataStaleSince`/`isSessionDataTooStaleToTrust` (threshold `sessionStaleKeepAwakeThresholdSecond = 180`) gate every `agentSession.activeCount`/`blockedCount` read that feeds the hold predicate (`tick()`, `applyScan()`, `claim()`) — once data has been stale continuously for 3 minutes, a frozen `.running`/`.blocked` session no longer counts toward keep-awake or auto-off, though the UI/MCP still show the sessions themselves (flagged via the existing `isSessionReadStale`).
- **`collectBounded` actually bounds a blocking hang.** Rewritten from `withTaskGroup` (which awaits every remaining child task at scope exit — `cancelAll()` does not make a synchronous, non-cooperating call return any sooner) to `withCheckedContinuation` + two independent `Task.detached` calls + a lock-guarded `resumeOnce`. Neither task is ever `await`ed by this function, so the loser can keep running in the background indefinitely without blocking the return.

### E. Alerts and MCP (Medium #8, #9, Low)

- **Session-completed suppressed for timeout demotions.** New `AgentSessionInfo.isTimedOutFinish` flag, set by both `AgentSessionReader`'s `InternalSession.timedOut` and `NativeSessionReader`'s own 600s staleness demotion (both set `lastEvent = "stop"` — identical to a real finish — so this flag is the only signal that survives). `AlertMonitor` requires `!isTimedOutFinish` to fire `sessionCompleted`.
- **Usage dedupe fixes.** The critical branch now also inserts the warn key (so usage first observed already ≥critical does not then fire warn on the next tick). Dedupe state (`warnedUsageKey`, `lastResetSeenAt`) persists to `~/.lidcode/alert-usage-dedupe.json` (injectable path via `AlertMonitor.init(usageDedupeFileURL:)`), so a relaunch does not re-fire an already-crossed threshold.
- **Lid-ending-soon fixes.** Gated on a new `isLidProtectionActive` parameter (`isClamshellArmed && isClamshellActive`) — never fires for a plain timed hold with no closed-lid protection armed. Message uses the real remaining minutes, not the configured lead time. Re-arms whenever `expiresAt` changes (tracked via `lastExpiresAtSeen`), not only when it clears to `nil` — an extended hold gets its own warning.
- **MCP/CLI polish.** `structuredContent` omitted (not sent as JSON `null`) when a tool result has no json. `recentAlert`/`AlertMonitor.recent(limit:)` returns most-recent-first (previously oldest-first, contradicting every tool/CLI description) and no longer goes through `queue.sync` (`AlertMonitor` has its own `ringLock`) so it cannot block behind a stalled runtime queue. `lidcode_restart_app` kills a hung copy by executable path before `open -n`. `lidcode_lid`'s description corrected (no longer claims an indefinite default hold). `lidcode set --lid-ending-lead 15` now parses a bare number as minutes directly (the flag's natural unit), not through the generic seconds-based `parseSecond` (which silently produced 0).

### Deferred / documented gaps (not fixed in this pass)

- `AgentSessionReader`'s "transcript corroboration" demotion path (separate from `InternalSession.checkTimeout`) is not wired to `isTimedOutFinish` — only the two explicit 600s-timeout demotion sites are. If that corroboration path can also demote `.running` → `.finished` without a real stop event, it is a follow-up.
- `lidcode set --lid-ending-lead`'s fix has no automated test — `LidCodeCli` has no test target (pre-existing project constraint, not introduced by this pass).
- `HelperInstaller`'s pause/resume wiring cannot be exercised by an automated test — it requires a real admin-authorization prompt; `LidCodeRuntime.pauseMainThreadWatchdog`/`resumeMainThreadWatchdog` themselves are unit-tested directly.
- `AppRelaunchAgent.reconcile`/`SingleInstanceGuard` live in `LidCodeApp`, which has no test target; their pure decision logic was extracted into unit-tested `LidCodeKit` types (`LaunchSupervision`, `SingleInstanceLock`, `LaunchAgentPlist`) wherever possible.
4. The exact current Codex CLI flag for forcing an approval prompt, and the exact `claude mcp list`/`tools/call` CLI syntax for the installed Claude Code version (§2.1, §3.3, §3.5) — both depend on tool versions installed on this machine at execution time, not on anything fixed in this repo.

---

## Amendment 3 — review 2 fixes (19-10-26)

A second verification review (`process/features/reliability-and-mcp/reports/reliability-and-mcp_review2_19-10-26.md`) found defects in Amendment 2's own fix pass — "NOT SAFE TO INSTALL until #1 and #2 are fixed". This amendment records the design decisions used to fix every item (Critical #1, High #2, Medium #3–#6, every Low). Full item→fix→test mapping is in `process/features/reliability-and-mcp/reports/reliability-and-mcp_reviewfix2_report_19-10-26.md`.

### Critical #1 — launchctl failure treated as success

`ShellCommand.run(...)` returns non-nil stdout even for a command that ran and FAILED (`nil` only ever meant "timed out", never "failed") — `AppRelaunchAgent.bootstrap()`/`kickstart()` tested `!= nil`, so a `launchctl kickstart` against an unloaded job (exit 113, empty stdout) read as success, and the hand-off exited into a job that did not exist: zero copies forever.

Fix: new `ShellCommand.runStatus(_:_:timeoutSecond:) -> (status: Int32?, output: String?)` reports the real exit status. New pure `LaunchctlOutcome` (`LidCodeKit`, fully unit-tested): `confirmedPid(exitStatus:stdout:)` requires `exitStatus == 0` AND a parseable positive PID from `launchctl kickstart -p`'s stdout; `bootstrapSucceeded(exitStatus:)` requires `exitStatus == 0`. `AppRelaunchAgent` now hands off ONLY on a confirmed `kickstart -p` PID (never on bootstrap's exit status alone) and keeps running unsupervised on any failure anywhere in the chain — never zero copies.

### High #2 — old CLI wire shape breaks

The installed `~/.local/bin/lidcode` is a real copy (not a symlink); `AppRequest.clamshell` gained a non-optional `keepUntilTimer` field, so its payload (missing that key) failed to decode entirely, and the socket handler's `(try? Wire.decode(...)) ?? .status` fallback silently answered with a status snapshot instead of running the actual request.

Fix: `keepUntilTimer` is now `Bool?` — Swift's synthesized `Decodable` `decodeIfPresent`s an `Optional`-typed associated value, so a missing key decodes to `nil` rather than throwing. `nil` is treated as `true` (the CLI's documented fixed-duration contract) at the one consumption site (`AppModel`'s `.clamshell` handler). New `Wire.decodeRequestOrFailure(from:) -> RequestDecodeOutcome` (pure, `LidCodeKit`) replaces the silent `?? .status` fallback with an explicit `.failed("unrecognized request...")` for anything that still fails to decode.

### Medium #3 — keepUntilTimer lost on relaunch

New `Setting.isClamshellKeepUntilTimer` field (`decodeIfPresent`, default `false`), derived from the `isClamshellKeepUntilTimer` ivar in `persistLocked()` exactly like `isClamshellArmed`, and restored alongside it in `start()`'s persisted-hold-restore block.

### Medium #4 — stale session data read as "done" for auto-off

The review #1 staleness exclusion (`hasActiveSession`/`hasBlockedSession` reading `false` while `isSessionDataTooStaleToTrust`) is exactly right for the keep-awake predicate, but naively shared with auto-off-when-done it meant a reader wedged mid-job made `hasWorkForAutoOff` read `false`, started the 90s grace clock, and disarmed closed-lid protection while the job was still running. Fix: an explicit `if isSessionDataTooStaleToTrust { allSessionsFinishedSince = nil }` branch, checked BEFORE the work/no-work branches, freezes the auto-off clock (never starts, never advances, never disarms) while the data is untrustworthy — the exclusion is now scoped to starting/keeping holds only, not reused for the "job is done" inference.

### Medium #5 — hand-off ordering and the 10s relaunch loop

`AppRelaunchAgent.reconcile` now runs **synchronously, before `SingleInstanceGuard` and `model.start()`** (previously: after `model.start()`, on a background queue) — a copy about to hand off and exit must never first bind the CLI socket, restore a persisted hold, or re-arm closed-lid mode (which flips `disablesleep` via the root helper). `SingleInstanceGuard.enforceOrExit()` now always `exit(0)` on losing the lock, never `_exit(1)` even when supervised — the lock is by construction held by some other live copy, so `_exit(1)` there is a guaranteed `ThrottleInterval` loop with nothing to recover from, not a crash-recovery signal.

### Medium #6 — relaunch cap double-counts one double-stall

A genuine double stall (runtime queue AND main thread both wedged) used to consume two `RelaunchLimiter` slots for one relaunch episode: `fireConfirmedStall`'s `@MainActor` hop (which cannot run while main is wedged) recorded one, and `performQueueStallEscalationCheck`'s guaranteed relaunch 15s later recorded a second. New `hasConsumedRelaunchSlotThisEpisode` flag, shared by both `fireConfirmedStall`/`fireConfirmedMainThreadStall` via `tryConsumeRelaunchSlotForThisEpisode()`, resets only once both the queue and the main thread are confirmed healthy again — one episode now costs exactly one slot, regardless of which path(s) actually fire the relaunch callback.

### Low items

- **Log flooding**: "main-thread relaunch deferred" now logs once per deferral episode (`hasLoggedMainThreadDeferThisEpisode`), not every 15s sweep.
- **Usage-refresh thread leak**: `AIUsageCollector.collectBounded`'s generic race now carries its own in-flight guard (`isOperationInFlight`, cleared exactly when the real `operation()` finishes, whichever side of the race already resumed) — a caller retrying on its own schedule after a timeout (`AppModel.refreshUsage()`'s 300s loop) can no longer start a second real operation on top of one still physically running.
- **Force Restart race**: a supervised copy's `restartApp()` no longer races a separately-spawned `launchctl kickstart -k` against `quitApp()`'s own teardown — it calls `model.shutdown()` then `exit(1)` directly, letting `KeepAlive` do the one and only restart.
- **Startup crash-loop guard**: new `StartupLoopGuard` (`LidCodeKit`, persisted, unit-tested) — more than 5 launches in 60s without reaching a healthy state (confirmed via `markHealthy()` ~15s after launch) breaks the loop with a clean `exit(0)` instead of feeding `KeepAlive`'s `ThrottleInterval` retry forever. Scoped to the real installed bundle only.
- **Decode compat**: `AgentSessionInfo` gained a hand-written `init(from:)` so `isTimedOutFinish` is `decodeIfPresent`'d (default `false`) — a newer CLI/MCP build reading an older running app's live snapshot no longer fails to decode the whole session list over one missing key.
- **Alert ring gaps**: new `AlertMonitor.record(_:)` lets `LidCodeRuntime` add an event directly to the ring from outside `evaluate()`. Both `stopLocked(reason: .timerExpired)` and the auto-off-when-done disarm branch now `record` a `.lidEnded` event alongside their existing `onAlert` call, so `lidcode alerts`/`lidcode_alerts` actually list it.
- **Dev-only path mismatch**: `MainThreadWatchdogRelauncher`'s detached relauncher now execs the raw executable directly for a non-`.app` (`.build`/`swift run`) binary instead of `open -n`-ing a bare directory; the doc comment's positional-argument reference was also corrected (`"$2"`, matching the actual script).

### Deferred / documented gaps (not fixed in this pass)

- Lid-ending-soon can still re-fire once after a relaunch that preserves the same live deadline — `hasWarnedLidEndingSoon`/`lastExpiresAtSeen` are `AlertMonitor` in-memory state, not yet persisted the way the usage-dedupe state and `isClamshellKeepUntilTimer` now are. A one-time, non-safety-affecting duplicate notification, not fixed in this pass given the remaining budget.
- `AppRelaunchAgent.reconcile`'s full branching (including the new hand-off-ordering and confirmed-PID logic) still has no direct test — `LidCodeApp` has no test target. The underlying decision primitives it calls (`LaunchctlOutcome`, `LaunchSupervision`, `SingleInstanceLock`) are each unit-tested in isolation.
