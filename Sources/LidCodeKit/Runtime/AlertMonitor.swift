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
        self.id = id
        self.kind = kind
        self.message = message
        self.at = at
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

    /// Persisted usage-threshold de-duplication state (Amendment 2, review #8):
    /// which "<accountKey>:<window>:warn"/"critical" keys have already fired, and
    /// the `resetsAt` last seen for each window (so a rolled-over window re-arms
    /// both thresholds for the new period). Kept on disk, not just in memory —
    /// without this, every app relaunch (including the watchdog's own automatic
    /// ones) re-fired every warning that was already past threshold, which is
    /// exactly the failure mode a relaunch-happy watchdog makes worse, not better.
    private struct UsageDedupeState: Codable {
        var warnedUsageKey: Set<String> = []
        var lastResetSeenAt: [String: Date] = [:]
    }

    private var previousStatusBySession: [String: AgentStatus] = [:]
    private var usageDedupe: UsageDedupeState
    private let usageDedupeFileURL: URL
    private var hasWarnedLidEndingSoon = false
    /// The `expiresAt` the lid-ending-soon warning was last evaluated against.
    /// When a live hold's deadline moves (extended, or a brand-new hold starts
    /// with a different deadline), this no longer matches and the warning
    /// re-arms for the new deadline, rather than staying "already warned"
    /// forever against a timestamp that no longer describes anything real
    /// (review #8: "not re-armed when the hold is extended").
    private var lastExpiresAtSeen: Date?
    /// Guards `ring` so `recent(limit:)` never has to go through
    /// `LidCodeRuntime`'s `queue` (review #9: the previous `recentAlert` was a
    /// `queue.sync`, which blocks the CLI socket handler calling it for as
    /// long as the runtime queue is stalled — the exact moment
    /// `lidcode_alerts`/`lidcode alerts` is most likely to be reached for).
    /// Every other field on this type is still queue-confined by
    /// `LidCodeRuntime`'s own contract (only `evaluate` touches them, and only
    /// `tick()` calls `evaluate`); this lock is scoped to `ring` alone.
    private let ringLock = NSLock()
    private var ring: [AlertEvent] = []
    private let ringLimit = 50

    /// - Parameter usageDedupeFileURL: where the usage-threshold de-duplication
    ///   state is persisted. Injectable so tests use a scratch path instead of
    ///   the real `~/.lidcode/alert-usage-dedupe.json`.
    public init(usageDedupeFileURL: URL = LidCodePath.alertUsageDedupe) {
        self.usageDedupeFileURL = usageDedupeFileURL
        self.usageDedupe = Self.loadUsageDedupe(from: usageDedupeFileURL)
    }

    private static func loadUsageDedupe(from url: URL) -> UsageDedupeState {
        guard let data = try? Data(contentsOf: url) else { return UsageDedupeState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(UsageDedupeState.self, from: data)) ?? UsageDedupeState()
    }

    private func saveUsageDedupe() {
        try? FileManager.default.createDirectory(
            at: usageDedupeFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(usageDedupe) else { return }
        try? data.write(to: usageDedupeFileURL, options: .atomic)
    }

    /// Called once per `LidCodeRuntime.tick()`. Returns every alert that should fire
    /// this tick (usually none). `lidEnded` is NOT inferred here from `expiresAt`
    /// reaching zero — the only place that genuinely *knows* the timer expired is
    /// `LidCodeRuntime.stopLocked(reason: .timerExpired)`, which fires it directly
    /// through the same `onAlert` path this monitor's other events use. This method
    /// only ever needs to detect and fire the early `lidEndingSoon` warning.
    ///
    /// - Parameter isLidProtectionActive: whether closed-lid protection is
    ///   currently armed AND actively applied. `lidEndingSoon` only ever fires
    ///   while this is true (review #8): every ordinary timed hold has a
    ///   deadline too, and without this gate the warning fired 50 minutes into
    ///   every automatic hold even with lid mode never turned on at all.
    public func evaluate(
        sessions: AgentSessionSnapshot,
        usage: ClaudeUsage?,
        expiresAt: Date?,
        isLidProtectionActive: Bool,
        setting: Setting,
        now: Date = Date()
    ) -> [AlertEvent] {
        var fired: [AlertEvent] = []

        // Session completed / errored / waiting — edge-triggered on a status change.
        // Rebuilding `previousStatusBySession` from only the sessions present THIS
        // tick (rather than merging into the old dictionary) is what keeps it bounded
        // over a long uptime: a session that disappears from `sessions` (pruned by
        // `AgentSessionReader`'s own staleness rule) also disappears from here on the
        // very next call, by construction.
        var nextStatus: [String: AgentStatus] = [:]
        for session in sessions.sessions {
            nextStatus[session.id] = session.status
            guard let previous = previousStatusBySession[session.id], previous != session.status else { continue }
            switch session.status {
            // `!session.isTimedOutFinish` (review #8): both session readers set
            // `lastEvent = "stop"` on their own 10-minute running timeout
            // demotion — the identical string a REAL finish uses — so a plain
            // status-transition check alone cannot tell "the agent actually
            // finished" apart from "nobody looked at this session for 10
            // minutes". `isTimedOutFinish` is the one place that distinction
            // survives into the data this monitor reads.
            case .finished where previous == .running && !session.isTimedOutFinish:
                fired.append(AlertEvent(kind: .sessionCompleted, message: "\(session.title) finished", at: now))
            case .error where previous != .error:
                fired.append(AlertEvent(kind: .sessionErrored, message: "\(session.title) hit an error", at: now))
            case .blocked where previous != .blocked:
                fired.append(AlertEvent(kind: .sessionWaiting, message: "\(session.title) is waiting for you", at: now))
            default: break
            }
        }
        previousStatusBySession = nextStatus

        // Usage thresholds — once per account per window per reset period,
        // persisted so a relaunch does not re-fire a warning already crossed.
        var usageDedupeChanged = false
        for account in usage?.accounts ?? [] where account.status == "ok" {
            for (window, value) in [("5h", account.fiveHour), ("7d", account.sevenDay)] {
                guard let value else { continue }
                let key = "\(account.key):\(window)"
                if let resetsAt = value.resetsAt, usageDedupe.lastResetSeenAt[key] != resetsAt {
                    usageDedupe.lastResetSeenAt[key] = resetsAt
                    usageDedupe.warnedUsageKey.remove("\(key):warn")
                    usageDedupe.warnedUsageKey.remove("\(key):critical")
                    usageDedupeChanged = true
                }
                if value.utilization >= setting.usageCriticalPercent {
                    // The critical branch must also insert the warn key (review
                    // #8): without this, usage first observed already ≥95% fired
                    // critical on this tick, then fired warn AGAIN on the very
                    // next tick — critical already implies warn's threshold was
                    // crossed, so both are satisfied by the one alert.
                    let insertedCritical = usageDedupe.warnedUsageKey.insert("\(key):critical").inserted
                    let insertedWarn = usageDedupe.warnedUsageKey.insert("\(key):warn").inserted
                    usageDedupeChanged = usageDedupeChanged || insertedCritical || insertedWarn
                    if insertedCritical {
                        fired.append(AlertEvent(kind: .usageCritical, message: "\(account.label) \(window) usage at \(Int(value.utilization))%", at: now))
                    }
                } else if value.utilization >= setting.usageWarnPercent {
                    let insertedWarn = usageDedupe.warnedUsageKey.insert("\(key):warn").inserted
                    usageDedupeChanged = usageDedupeChanged || insertedWarn
                    if insertedWarn {
                        fired.append(AlertEvent(kind: .usageWarning, message: "\(account.label) \(window) usage at \(Int(value.utilization))%", at: now))
                    }
                }
            }
        }
        if usageDedupeChanged { saveUsageDedupe() }

        // Lid-ending-soon — early warning only, and only while closed-lid
        // protection is actually armed and active (review #8). Re-arms whenever
        // `expiresAt` changes (a fresh hold, or an extended deadline), not just
        // when it clears entirely, so an extended hold gets its own warning
        // rather than silently staying "already warned" against a deadline that
        // no longer describes anything real.
        if isLidProtectionActive, let expiresAt {
            if lastExpiresAtSeen != expiresAt {
                lastExpiresAtSeen = expiresAt
                hasWarnedLidEndingSoon = false
            }
            let remaining = expiresAt.timeIntervalSince(now)
            if remaining <= TimeInterval(setting.leadMinutesBeforeLidEnds * 60), remaining > 0, !hasWarnedLidEndingSoon {
                hasWarnedLidEndingSoon = true
                // Real remaining minutes, not the configured lead time (review
                // #8: "'10' hard-coded — a restored hold with 3 minutes left
                // still said 10"). Rounded up so "ends in 1 minute" never reads
                // as "ends in 0 minutes" in the last seconds before it fires.
                let remainingMinute = max(1, Int((remaining / 60).rounded(.up)))
                fired.append(AlertEvent(
                    kind: .lidEndingSoon,
                    message: "Lid-closed protection ends in \(remainingMinute) minute\(remainingMinute == 1 ? "" : "s")",
                    at: now))
            }
        } else {
            hasWarnedLidEndingSoon = false
            lastExpiresAtSeen = nil
        }

        ringLock.lock()
        ring.append(contentsOf: fired)
        if ring.count > ringLimit { ring.removeFirst(ring.count - ringLimit) }
        ringLock.unlock()
        return fired
    }

    /// Records an event directly into the ring, for the alert kinds that are
    /// decided somewhere other than `evaluate()` itself (Amendment 3, review
    /// #2, Low). `.lidEnded` specifically: the only place that genuinely
    /// *knows* closed-lid protection has ended — a timer expiring
    /// (`stopLocked(reason: .timerExpired)`) or auto-off-when-done disarming
    /// it — is `LidCodeRuntime`, not this transition detector (see the doc
    /// comment on `evaluate` for why `lidEnded` is deliberately not inferred
    /// here from `expiresAt` reaching zero). Both call `onAlert` for the live
    /// notification already; without also calling this, `lidcode alerts`/
    /// `lidcode_alerts` never listed either event even though a real
    /// notification had already fired for it.
    public func record(_ event: AlertEvent) {
        ringLock.lock()
        ring.append(event)
        if ring.count > ringLimit { ring.removeFirst(ring.count - ringLimit) }
        ringLock.unlock()
    }

    /// Most recent first (review #9: the previous version returned
    /// oldest-first while every tool/CLI description documented "most recent
    /// first").
    public func recent(limit: Int) -> [AlertEvent] {
        ringLock.lock()
        let slice = Array(ring.suffix(limit))
        ringLock.unlock()
        return slice.reversed()
    }
}
