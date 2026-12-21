import Foundation

/// Relaunches LidCode from a thread other than main — the one recovery path that
/// cannot assume the main thread, AppKit, or even Swift concurrency's `@MainActor`
/// hop is able to run any code at all.
///
/// This exists for exactly one failure mode: "click the menu bar item and nothing
/// opens". `LidCodeRuntime`'s queue-stall watchdog (`onConfirmedStall`) cannot see
/// that freeze, because the runtime's own `queue` can keep ticking fine while the
/// main run loop is the thing that is wedged — and the normal recovery path
/// (`AppDelegate.restartApp()`) is itself AppKit code that only runs if the main
/// thread is still alive to run it. `LidCodeRuntime.onConfirmedMainThreadStall`
/// fires on the watchdog's own queue precisely so this type can act without
/// needing the main thread to cooperate.
enum MainThreadWatchdogRelauncher {
    /// Captured once, at process launch, rather than read again at the moment of a
    /// main-thread stall: `Bundle.main` is plain Foundation metadata and safe to read
    /// from any thread at any time, but the whole point of this type is that nothing
    /// else about the app can be trusted to still be working when it is needed, so
    /// there is no reason to defer this read and every reason to do it early.
    static let bundlePath: String = Bundle.main.bundleURL.path

    /// `open -n` only makes sense against a real `.app` bundle. A `swift run`/
    /// `.build` debug binary's `Bundle.main.bundleURL` is just the executable's
    /// own containing directory, and `open -n` on a directory opens a Finder
    /// window instead of relaunching anything (review #2, Low — dev-only, but
    /// a real difference in what actually happens). Mirrors the same
    /// `bundled ? "app" : "executable"` distinction `AppDelegate.restartApp()`
    /// already makes for its own unsupervised relaunch path.
    static let isRealAppBundle: Bool = Bundle.main.bundleURL.pathExtension == "app"
    static let launchPath: String = isRealAppBundle
        ? bundlePath
        : (Bundle.main.executableURL?.path ?? bundlePath)

    /// Called from `LidCodeRuntime`'s watchdog queue. Deliberately does **not** hop
    /// to `@MainActor`, post to `DispatchQueue.main`, or call any AppKit API — all
    /// three are exactly the things that may not be running right now.
    ///
    /// - Parameter isSupervised: whether THIS process was started by launchd
    ///   (Amendment 2, review #5, #6).
    ///   - Supervised: the clean, fast path is to simply exit non-zero —
    ///     `KeepAlive.SuccessfulExit = false` has launchd restart it immediately,
    ///     with no detached shell, no `open -n`, and no pid-wait needed.
    ///   - Unsupervised: there is no launchd to restart it, so a detached waiter
    ///     is spawned that polls this process's own pid with `kill -0` until it
    ///     actually exits (not a fixed `sleep`, which can race a slow teardown
    ///     and open a second copy before `SingleInstanceLock`'s fd is released),
    ///     force-killing it after a timeout if it never does, and only then opens
    ///     a fresh instance of the bundle captured at launch. The path is passed
    ///     as a positional shell argument (`"$2"`), never interpolated into the
    ///     script text, so a path containing `"`, `$`, or spaces cannot corrupt
    ///     or inject into the command. For a real `.app` bundle this is
    ///     `open -n`; for a dev `.build` binary (no `.app` to open) it execs the
    ///     raw executable path directly instead.
    static func relaunchAndExit(reason: String, isSupervised: Bool) {
        FileHandle.standardError.write(Data(
            "LidCode: \(reason) — relaunching from the watchdog queue (supervised: \(isSupervised))\n".utf8))

        guard !isSupervised else {
            // launchd owns this job; the cleanest recovery from a thread that
            // cannot trust anything else to run is to exit and let `KeepAlive`
            // do the rest.
            _exit(1)
        }

        let pid = String(ProcessInfo.processInfo.processIdentifier)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Positional args after the `-c` script become $0, $1, $2, $3, $4 inside
        // it — `sh` here is a conventional placeholder for $0 (the script's own
        // name, unused), so the real arguments start at $1.
        process.arguments = [
            "-c",
            #"""
            pid="$1"; path="$2"; isApp="$3"; timeout="$4"; waited=0
            while kill -0 "$pid" 2>/dev/null; do
                if [ "$waited" -ge "$timeout" ]; then kill -9 "$pid" 2>/dev/null; break; fi
                sleep 1; waited=$((waited + 1))
            done
            if [ "$isApp" = "1" ]; then /usr/bin/open -n "$path"; else exec "$path"; fi
            """#,
            "sh", pid, launchPath, isRealAppBundle ? "1" : "0", "10",
        ]
        try? process.run()
        _exit(1)
    }
}
