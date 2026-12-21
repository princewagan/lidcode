import Foundation
import LidCodeKit

/// Refuses a second concurrent instance using a kernel-arbitrated `flock(2)`
/// (`SingleInstanceLock`), replacing the earlier `NSRunningApplication`
/// enumeration: two near-simultaneous launches racing that enumeration could both
/// observe "no other copy yet" and both proceed, because it was a read, not an
/// atomic claim (review #6).
enum SingleInstanceGuard {
    /// Held for the lifetime of the process once acquired — releasing it early
    /// would let a second launch through while this copy is still running.
    private static var heldLock: SingleInstanceLock?

    /// Call after `AppRelaunchAgent.reconcile(isSupervised:)` has already
    /// decided this copy should keep running, and before `model.start()`
    /// binds the CLI socket.
    ///
    /// If another instance already holds the lock, this copy always exits
    /// `0` — never `_exit(1)`, even when supervised (Amendment 3, review #2,
    /// Medium #5). `_exit(1)` under `KeepAlive.SuccessfulExit: false` tells
    /// launchd to retry after `ThrottleInterval`, which is correct for an
    /// actual crash, but wrong here: the lock is, by construction, held by
    /// SOME live copy (the normal case is the one `reconcile` just handed off
    /// to), so retrying every 10s forever is a guaranteed loop with no exit
    /// condition rather than a recovery. A copy that loses this race has
    /// nothing left to supervise — exiting cleanly is the correct outcome
    /// every time.
    static func enforceOrExit() {
        try? LidCodePath.ensureSupportDirectory()
        let candidate = SingleInstanceLock(path: LidCodePath.instanceLock.path)
        guard candidate.acquire(retryForSecond: 3) else {
            exit(0)
        }
        heldLock = candidate
    }
}
