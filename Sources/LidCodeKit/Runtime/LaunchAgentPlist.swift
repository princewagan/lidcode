import Foundation

/// Pure plist-building and change-detection logic for installing a per-user
/// LaunchAgent, factored out of `AppRelaunchAgent` (`LidCodeApp`) so the part that
/// actually matters — what gets written, and whether it needs rewriting at all — can
/// be unit-tested with an injected temp path, without `Bundle.main`, the real
/// `~/Library/LaunchAgents`, or a real `launchctl` invocation anywhere near the test.
public enum LaunchAgentPlist {
    /// Builds the exact XML plist the single launchd-owned copy of LidCode needs
    /// (Amendment 2, review #5, #6).
    ///
    /// `KeepAlive.SuccessfulExit = false` relaunches on a non-zero exit or a signal
    /// (a crash, or the watchdog's deliberate non-zero exit), but NOT on a normal
    /// `exit(0)`/`NSApplication.terminate` — which is exactly how `quitApp()`
    /// exits. `RunAtLoad: true` is deliberate now, not a bug: launchd is the single
    /// owner of launching LidCode, so it starts the app at login (the user has no
    /// separate login item, and should not need one). `ThrottleInterval: 10` stops
    /// a crash-loop from respawning faster than once every 10s. `ProcessType:
    /// Interactive` and `LimitLoadToSessionType: Aqua` keep this scoped to the
    /// user's logged-in GUI session — never a background/headless session, where a
    /// menu-bar app cannot do anything useful anyway.
    public static func build(label: String, executablePath: String) -> Data? {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
        return try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// True when `data` differs from whatever (if anything) already exists at `url`.
    /// `AppRelaunchAgent.install()` uses this to skip the `launchctl bootout`/
    /// `bootstrap` churn on every ordinary launch when nothing actually changed.
    public static func hasChanged(_ data: Data, at url: URL) -> Bool {
        (try? Data(contentsOf: url)) != data
    }
}
