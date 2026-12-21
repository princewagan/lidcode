import Foundation

/// Caps automatic watchdog relaunches so a persistent root cause (a hung `powerd`,
/// a wedged kernel driver, anything the bounded readers and the watchdog itself
/// cannot fix) cannot relaunch LidCode every ~90s forever, filling the user's
/// notification history and Console log with a loop that never recovers anything.
///
/// Timestamps are persisted on disk (an injectable path, for tests) rather than kept
/// in an in-memory counter, specifically because the thing being limited is a
/// relaunch: an in-memory counter resets to zero on every relaunch it is supposed
/// to be throttling, which makes it worthless for this exact job. (Review #7.)
public struct RelaunchLimiter: Sendable {
    /// At most this many automatic relaunches are allowed inside any trailing hour.
    public static let maxPerHour = 3

    private let fileURL: URL

    public init(fileURL: URL = LidCodePath.relaunchHistory) {
        self.fileURL = fileURL
    }

    /// Records a relaunch attempt at `now` and returns whether it may proceed.
    ///
    /// A denied attempt is deliberately NOT recorded — only relaunches that actually
    /// happen count toward the cap, so the window drains at a steady one-per-however-
    /// long-ago-the-oldest-one-was rate rather than being extended by every refused
    /// attempt (which would turn "capped for an hour" into "capped forever" under a
    /// watchdog sweeping every 15s).
    public func tryRecordRelaunch(now: Date = Date()) -> Bool {
        var timestamps = load()
        timestamps.removeAll { now.timeIntervalSince($0) > 3600 }
        guard timestamps.count < Self.maxPerHour else {
            save(timestamps)  // still prune what's on disk, even on a denial
            return false
        }
        timestamps.append(now)
        save(timestamps)
        return true
    }

    /// For logging/notification text: how many relaunches have happened in the
    /// trailing hour as of `now`, without recording a new attempt.
    public func recentCount(now: Date = Date()) -> Int {
        load().filter { now.timeIntervalSince($0) <= 3600 }.count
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
