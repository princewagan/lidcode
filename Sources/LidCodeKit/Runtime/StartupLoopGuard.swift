import Foundation

/// Detects a crash loop at startup — launchd's `KeepAlive.SuccessfulExit: false`
/// has no concept of "this keeps crashing before it ever becomes healthy"; left
/// alone it retries every `ThrottleInterval` (10s) forever. `RelaunchLimiter`
/// (Amendment 2, review #7) caps the WATCHDOG's own relaunches, but a crash that
/// happens before the watchdog (or anything else) ever starts is invisible to
/// it — this is the separate, narrower guard for exactly that gap (Amendment 3,
/// review #2, Low).
///
/// Persisted on disk (an injectable path, for tests) for the same reason
/// `RelaunchLimiter` is: the thing being counted is "how many times has THIS
/// process been launched recently", and an in-memory counter resets to zero on
/// every one of the launches it is supposed to be counting.
public struct StartupLoopGuard: Sendable {
    /// More than this many launches inside `windowSecond` without ever
    /// reaching a healthy state (see `markHealthy`) is treated as a crash
    /// loop.
    public static let maxLaunchesPerWindow = 5
    public static let windowSecond: TimeInterval = 60

    private let fileURL: URL

    public init(fileURL: URL = LidCodePath.startupLaunchHistory) {
        self.fileURL = fileURL
    }

    /// Records a launch attempt at `now` and returns whether the recent
    /// launch history now looks like a crash loop (more than
    /// `maxLaunchesPerWindow` launches inside `windowSecond`, none of which
    /// called `markHealthy()` in between).
    public func recordLaunchAndCheckForCrashLoop(now: Date = Date()) -> Bool {
        var timestamps = load()
        timestamps.removeAll { now.timeIntervalSince($0) > Self.windowSecond }
        timestamps.append(now)
        save(timestamps)
        return timestamps.count > Self.maxLaunchesPerWindow
    }

    /// Call once the app has run long enough to be confident this launch was
    /// NOT an immediate crash (e.g. a short delay after `model.start()`
    /// succeeds). Clears the history so a later, unrelated single crash does
    /// not inherit count from a run that was actually fine.
    public func markHealthy() {
        save([])
    }

    private func load() -> [Date] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Date].self, from: data)) ?? []
    }

    private func save(_ timestamps: [Date]) {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(timestamps) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
