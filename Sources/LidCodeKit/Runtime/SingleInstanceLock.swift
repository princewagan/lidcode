import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A per-user, per-path exclusive lock using `flock(2)`.
///
/// Replaces an earlier `NSRunningApplication.runningApplications(withBundleIdentifier:)`
/// enumeration (review #6): two near-simultaneous launches racing that enumeration
/// can both observe "no other copy yet" and both proceed — it is a read, not an
/// atomic claim. `flock(LOCK_EX | LOCK_NB)` on a shared file is a single
/// kernel-arbitrated decision, so at most one caller can ever hold it at a time.
public final class SingleInstanceLock {
    private let path: String
    private var descriptor: Int32 = -1

    public init(path: String) {
        self.path = path
    }

    /// Attempts to acquire the lock, retrying every `pollInterval` until
    /// `retryForSecond` has elapsed. A short retry window — not a single
    /// non-blocking attempt — exists for the handoff case: during the
    /// unsupervised-to-launchd-owned handoff, a freshly `bootstrap`ed copy can
    /// start within a second or two of the old copy beginning to exit. Without a
    /// retry, the new copy would lose the race against a lock that is in the
    /// middle of being released, not one genuinely held by a live, healthy app.
    @discardableResult
    public func acquire(retryForSecond: TimeInterval = 3, pollInterval: TimeInterval = 0.2) -> Bool {
        let deadline = Date().addingTimeInterval(retryForSecond)
        repeat {
            if tryAcquireOnce() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: pollInterval)
        } while true
    }

    private func tryAcquireOnce() -> Bool {
        if descriptor < 0 {
            descriptor = open(path, O_CREAT | O_RDWR, 0o600)
            guard descriptor >= 0 else { return false }
        }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }

    /// Releases the lock and closes the descriptor. Safe to call more than once,
    /// and safe to call even if `acquire` was never called or never succeeded.
    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
