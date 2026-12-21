import Foundation
import LidCodeKit

/// Decides, and acts on, which single copy of LidCode launchd is allowed to own
/// (Amendment 2 review #5/#6; Amendment 3 review #1/#5).
///
/// The earlier version of this type installed a crash-only (`RunAtLoad: false`)
/// LaunchAgent unconditionally and left every other question — whether launchd
/// already owns a running copy, whether THIS copy is the one launchd started, what
/// a stray double-launch should do — entirely to `SingleInstanceGuard`. That left
/// three real bugs: the plist's `KeepAlive.SuccessfulExit` implies `RunAtLoad` per
/// `man launchd.plist`, so `bootstrap` immediately started a second copy anyway; a
/// user-launched instance and every `open -n` relaunch were never supervised by
/// launchd at all, so "crash relaunches" was false for the only copies actually
/// running; and a content change (e.g. an app upgrade) made a launchd-started copy
/// `bootout` itself, which `man launchd.plist` documents as unsupported from
/// inside the job it targets.
///
/// Amendment 3 (review #2, Critical #1) fixed a second bug one layer down:
/// `ShellCommand.run(...) != nil` is true even for a `launchctl` call that ran
/// and FAILED — `run` only ever reports "did not finish in time" via `nil`,
/// never "failed". A `launchctl kickstart` against an unloaded job exits 113
/// with empty stdout, which is still `!= nil`, so the hand-off "succeeded" and
/// every launch exited into a job that did not exist — zero copies forever.
/// Every decision below now goes through `ShellCommand.runStatus` (which
/// reports the real exit status) and `LaunchctlOutcome`'s pure predicates
/// (`confirmedPid`/`bootstrapSucceeded`), never output presence alone.
///
/// `reconcile(isSupervised:)` is the one place that owns this decision, and it
/// is called synchronously, before `SingleInstanceGuard` and `model.start()`
/// (review #2, Medium #5) — binding the CLI socket, restoring a hold, and
/// arming closed-lid mode (which flips `disablesleep` via the root helper)
/// must never happen in a copy that is about to hand off and exit.
enum AppRelaunchAgent {
    static let label = "com.lidcode.app"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// True once a plist for our label exists on disk.
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Call once from `applicationDidFinishLaunching`, BEFORE
    /// `SingleInstanceGuard.enforceOrExit()` and `model.start()`. Every branch
    /// below can shell out to `launchctl` with a bounded (5s) timeout — that
    /// blocking is deliberate and pre-UI here, which is the fix: running it
    /// AFTER the socket/hold/lid-mode were already live (the previous,
    /// `DispatchQueue.global().async` version) meant a copy that was about to
    /// hand off and exit had already flipped `disablesleep` and bound the CLI
    /// socket first.
    ///
    /// Returns `true` if this process should keep running as the live app
    /// (the normal case, and the only case for a launchd-supervised copy);
    /// `false` if it just handed off to — or confirmed the existence of — a
    /// launchd-owned sibling and should exit immediately, before doing
    /// anything else, so exactly one copy remains.
    ///
    /// Never hands off without a CONFIRMED PID from `launchctl kickstart -p`
    /// (review #2, Critical #1) — "the command exited 0" is not proof the job
    /// is actually running; "it printed back its own running PID" is. Any
    /// failure anywhere in this function keeps this copy running unsupervised
    /// rather than risk zero copies.
    @discardableResult
    static func reconcile(isSupervised: Bool) -> Bool {
        guard LaunchSupervision.isInstalledBundle(Bundle.main.bundleURL.path) else {
            // Never touch launchd for a dev build, a `dist/` copy, or a test
            // runner — only the one real installed copy is ever managed.
            return true
        }

        if isSupervised {
            // A launchd-started copy must never bootout itself. Still keep the
            // plist content current for the *next* bootstrap (e.g. after an
            // upgrade moves the executable path) — writing the file is harmless;
            // only the launchctl bootout/bootstrap pair is forbidden here.
            writePlistIfChanged()
            return true
        }

        if isInstalled {
            // launchd already owns a copy, but it did not start THIS one — a
            // stray double-launch, or a leftover unsupervised copy from before
            // the agent existed. Hand off only once `kickstart -p` confirms a
            // real running PID.
            if kickstartConfirmedPid() != nil {
                return false
            }
            // No confirmed PID (unloaded job, launchd unreachable, timeout) —
            // keep running unsupervised rather than leave zero copies running.
            return true
        }

        // First install, from an unsupervised copy: write the plist and
        // bootstrap it, THEN confirm with `kickstart -p` before handing off.
        // `RunAtLoad: true` means launchd starts the job as part of loading
        // it, but "bootstrap exited 0" is still not the same guarantee as a
        // confirmed PID, so the same `kickstart -p` check gates the hand-off
        // here too.
        guard writePlistIfChanged(), bootstrapSucceeded() else { return true }
        return kickstartConfirmedPid() != nil ? false : true
    }

    @discardableResult
    private static func writePlistIfChanged() -> Bool {
        guard let executable = Bundle.main.executableURL,
              let data = LaunchAgentPlist.build(label: label, executablePath: executable.path)
        else { return false }
        try? FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard LaunchAgentPlist.hasChanged(data, at: plistURL) else { return true }
        do {
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func bootstrapSucceeded() -> Bool {
        let uid = String(getuid())
        let (status, _) = ShellCommand.runStatus(
            "/bin/launchctl", ["bootstrap", "gui/\(uid)", plistURL.path], timeoutSecond: 5)
        return LaunchctlOutcome.bootstrapSucceeded(exitStatus: status)
    }

    /// `-p` makes `launchctl kickstart` print the job's PID on stdout when it
    /// is actually running afterward, and exit non-zero (no PID) when it is
    /// not loaded at all — the one call this type uses as its ground truth
    /// for "a launchd-owned copy genuinely exists right now".
    private static func kickstartConfirmedPid() -> Int32? {
        let uid = String(getuid())
        let (status, output) = ShellCommand.runStatus(
            "/bin/launchctl", ["kickstart", "-p", "gui/\(uid)/\(label)"], timeoutSecond: 5)
        return LaunchctlOutcome.confirmedPid(exitStatus: status, stdout: output)
    }
}
