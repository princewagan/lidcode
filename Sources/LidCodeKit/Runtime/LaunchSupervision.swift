import Foundation

/// Pure helpers for deciding whether this process was started by launchd (vs. a
/// user double-click, `open`, or a stray second launch), and whether the running
/// bundle is the one real installed copy the LaunchAgent is allowed to manage.
/// Kept side-effect-free and fully unit-testable — no `Bundle.main`, no real
/// environment, no real `launchctl`. (Amendment 2, review #5, #6.)
public enum LaunchSupervision {
    /// The only bundle path the launchd-owned LaunchAgent is ever installed for.
    /// Never `dist/`, never `.build/`, never a test runner's bundle — installing
    /// or acting as though installed against any of those would try to relaunch a
    /// throwaway build forever, or fight a developer's `swift run` for the lock.
    public static let installedBundlePath = "/Applications/LidCode.app"

    /// True only for the one real installed copy. Every launch-ownership decision
    /// (install the agent, kick-start a sibling, defer to launchd) is gated on
    /// this first.
    public static func isInstalledBundle(_ bundlePath: String) -> Bool {
        bundlePath == installedBundlePath
    }

    /// launchd sets `XPC_SERVICE_NAME` to the job's `Label` for a process it
    /// started as a LaunchAgent/LaunchDaemon. A user double-click, `open`, or a
    /// stray second launch gets a different (LaunchServices-assigned) value —
    /// never an exact match to our own label — so this is a reliable "did launchd
    /// start me" signal without any IPC round trip.
    public static func isStartedByLaunchd(environment: [String: String], label: String) -> Bool {
        environment["XPC_SERVICE_NAME"] == label
    }
}

/// Pure decision logic over `(exitStatus, stdout)` from a `launchctl` call —
/// factored out of `AppRelaunchAgent` so the actual bug class review #2 found
/// (treating `ShellCommand.run(...) != nil` as success, when `run` returns
/// non-nil stdout even for a command that ran and failed) can be unit-tested
/// without a real `launchctl`, a real LaunchAgent, or `AppRelaunchAgent`'s own
/// `LidCodeApp`-only, test-target-less branching. (Amendment 3, review #2
/// Critical #1.)
public enum LaunchctlOutcome {
    /// `launchctl kickstart -p <target>` prints the job's PID on stdout and
    /// exits 0 ONLY when it is actually running afterward. A non-zero exit
    /// (e.g. 113, "No such process", when the job isn't loaded at all) can
    /// still print stray text to stdout — `exitStatus == 0` is checked first,
    /// deliberately, so a failed call is never mistaken for a confirmed PID
    /// no matter what landed on stdout.
    public static func confirmedPid(exitStatus: Int32?, stdout: String?) -> Int32? {
        guard exitStatus == 0, let stdout else { return nil }
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let pid = Int32(trimmed), pid > 0 else { return nil }
        return pid
    }

    /// `launchctl bootstrap` has no `-p`-style confirmable output; success is
    /// exit status 0 and nothing else. A timeout (`exitStatus == nil`) is
    /// also not success — the previous version's `!= nil` check on
    /// `ShellCommand.run`'s stdout-only return conflated "the command ran"
    /// with "the command succeeded".
    public static func bootstrapSucceeded(exitStatus: Int32?) -> Bool {
        exitStatus == 0
    }
}
