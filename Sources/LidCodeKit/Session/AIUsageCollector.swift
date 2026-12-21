import Foundation
import CryptoKit

/// Runs inside the downloaded app. Reads existing CLI logins without installing a runtime,
/// copying credentials, or changing either tool's authentication state.
public enum AIUsageCollector {
    public static func collect(_ profiles: [AIProfile], previous: ClaudeUsage?, now: Date = Date()) async -> ClaudeUsage {
        var accounts: [ClaudeAccountUsage] = []
        for profile in profiles where profile.isEnabled {
            var account: ClaudeAccountUsage
            switch profile.provider {
            case .claude: account = await claude(profile, now: now, allowFallback: profiles.filter { $0.provider == .claude }.count == 1)
            case .codex: account = codex(profile, now: now)
            }
            if account.status == "error" || account.status == "expired",
               var old = previous?.accounts.first(where: { $0.key == profile.id && $0.status == "ok" }),
               old.storageDir == account.storageDir,
               let asOf = old.asOf, now.timeIntervalSince(asOf) < 6 * 3600 {
                old.label = profile.name; old.isCarried = true; old.degraded = account.status
                account = old
            }
            accounts.append(account)
        }
        let activeCodex = accounts.filter { $0.provider == "codex" }.max {
            ($0.lastUsedAt ?? .distantPast) < ($1.lastUsedAt ?? .distantPast)
        }?.key
        for index in accounts.indices where accounts[index].provider == "codex" {
            accounts[index].isActive = accounts[index].key == activeCodex && accounts[index].lastUsedAt != nil
        }
        let summary = accounts.first(where: { $0.status == "ok" && $0.provider == "claude" })
            ?? accounts.first(where: { $0.status == "ok" })
        return ClaudeUsage(fiveHour: summary?.fiveHour ?? UsageWindow(utilization: 0, resetsAt: nil),
                           sevenDay: summary?.sevenDay ?? UsageWindow(utilization: 0, resetsAt: nil),
                           severity: summary?.severity ?? "normal", fetchedAt: now, isStale: false, accounts: accounts)
    }

    /// Bounds the whole collection pass, including Codex's unbounded `FileHandle`
    /// reads. A pass that does not finish in time is treated the same as a failed
    /// pass: the caller keeps showing the last good numbers (via `previous`'s
    /// carry-forward logic inside `collect`), rather than this call hanging whatever
    /// flag the caller is using to track "a refresh is in flight".
    ///
    /// The 20s default is deliberately looser than the 15s network timeout already
    /// inside `claude(_:now:allowFallback:)`, so a genuinely slow-but-working network
    /// call is not punished, while a hung filesystem walk cannot hold the caller's
    /// flag forever.
    public static func collectBounded(
        _ profiles: [AIProfile], previous: ClaudeUsage?, timeoutSecond: UInt64 = 20, now: Date = Date()
    ) async -> ClaudeUsage? {
        await collectBounded(timeoutSecond: timeoutSecond) {
            await collect(profiles, previous: previous, now: now)
        }
    }

    /// True while a real `operation()` is physically running, regardless of
    /// whether the `collectBounded` call that started it has already given up
    /// waiting and returned. Guarded by `inFlightLock` — this is the in-flight
    /// guard below checks before starting ANOTHER real pass (Amendment 3,
    /// review #2, Low).
    ///
    /// Without this, every caller that re-tries on its own schedule after a
    /// timeout (`AppModel.refreshUsage()`'s 300s loop, concretely) strands one
    /// more cooperative-thread-pool thread per retry during a sustained hang
    /// — the 20s bound only ever protected the CALLER's "is a refresh in
    /// flight" flag (Phase 1's fix), it never stopped the real, unbounded,
    /// non-cooperating work underneath from being started again on top of a
    /// copy that is still running.
    private static let inFlightLock = NSLock()
    private static var isOperationInFlight = false

    /// Synchronous wrappers around `inFlightLock` — `NSLock.lock()`/`unlock()`
    /// called directly from inside an `async` closure is flagged unavailable
    /// under strict concurrency (and is a hard error in the Swift 6 language
    /// mode); routing through a plain synchronous function avoids that while
    /// keeping the same lock.
    private static func tryBeginOperationInFlight() -> Bool {
        inFlightLock.lock()
        defer { inFlightLock.unlock() }
        guard !isOperationInFlight else { return false }
        isOperationInFlight = true
        return true
    }

    private static func endOperationInFlight() {
        inFlightLock.lock()
        isOperationInFlight = false
        inFlightLock.unlock()
    }

    /// Resets the in-flight guard directly. Only ever needed by a test that
    /// deliberately leaves an orphaned, never-finishing operation running in
    /// the background (to prove `collectBounded` does not wait for it) and
    /// must not let that orphan's `isOperationInFlight = true` leak into a
    /// later, unrelated test in the same process.
    static func resetInFlightGuardForTest() {
        inFlightLock.lock()
        isOperationInFlight = false
        inFlightLock.unlock()
    }

    /// The timeout race itself, factored out so a test can bound a deliberately slow
    /// fake operation without waiting on real disk I/O or constructing a fake Codex
    /// session directory. Not `private`: `@testable import` reaches it, the public
    /// `collectBounded(_:previous:timeoutSecond:now:)` above is the production entry
    /// point.
    ///
    /// Review #4: `withTaskGroup` does NOT actually bound a blocking hang. Its
    /// documented contract awaits every remaining child task when the closure's
    /// scope exits — `group.cancelAll()` marks a task cancelled, but a
    /// synchronous, non-cooperating call (Codex's unbounded `FileHandle` reads)
    /// ignores cancellation entirely and keeps running, so the `await
    /// withTaskGroup { ... }` call itself does not return until that child
    /// finally finishes — verified by a scratch build where the timeout "won"
    /// the race internally but the call still blocked for the full hang
    /// duration. The caller's `defer` that was supposed to clear its "refresh in
    /// flight" flag therefore never ran within the timeout either.
    ///
    /// The fix: race via `withCheckedContinuation`, with two independent
    /// `Task.detached` operations each calling a lock-guarded `resumeOnce` the
    /// moment THEY finish — and critically, this function never `await`s
    /// either task itself, so the "loser" (whichever of the real operation or
    /// the timeout sleep finishes second) can keep running in the background
    /// indefinitely without blocking this call's return. `resumeOnce`'s lock
    /// makes the second caller's attempt a safe no-op.
    ///
    /// The in-flight guard (review #2, Low) wraps `operation` itself, not the
    /// race: `isOperationInFlight` is cleared exactly when the REAL operation
    /// finishes, whichever branch of the race already resumed the
    /// continuation — a second call arriving while that is still true skips
    /// starting another real operation entirely and returns `nil` immediately
    /// (the same answer a timeout already produces, so every caller's
    /// carry-forward logic already handles it).
    static func collectBounded(
        timeoutSecond: UInt64, operation: @escaping @Sendable () async -> ClaudeUsage?
    ) async -> ClaudeUsage? {
        guard tryBeginOperationInFlight() else { return nil }

        return await withCheckedContinuation { (continuation: CheckedContinuation<ClaudeUsage?, Never>) in
            let resumeLock = NSLock()
            var hasResumed = false
            func resumeOnce(_ value: ClaudeUsage?) {
                resumeLock.lock()
                defer { resumeLock.unlock() }
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(returning: value)
            }

            Task.detached {
                let result = await operation()
                endOperationInFlight()
                resumeOnce(result)
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: timeoutSecond * 1_000_000_000)
                resumeOnce(nil)
            }
        }
    }

    public static func write(_ usage: ClaudeUsage, to url: URL = ClaudeUsageReader.usageURL) throws {
        func window(_ value: UsageWindow?) -> Any {
            guard let value else { return NSNull() }
            return ["utilization": value.utilization,
                    "resets_at": value.resetsAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()] as [String: Any]
        }
        let formatter = ISO8601DateFormatter()
        let accounts: [[String: Any]] = usage.accounts.map { account in
            ["key": account.key, "label": account.label, "provider": account.provider,
             "status": account.status, "is_active": account.isActive,
             "storage_dir": account.storageDir as Any? ?? NSNull(),
             "last_used_at": account.lastUsedAt.map { formatter.string(from: $0) } as Any? ?? NSNull(),
             "as_of": account.asOf.map { formatter.string(from: $0) } as Any? ?? NSNull(),
             "carried": account.isCarried, "degraded": account.degraded as Any? ?? NSNull(),
             "severity": account.severity as Any? ?? NSNull(),
             "five_hour": window(account.fiveHour), "seven_day": window(account.sevenDay)]
        }
        let payload: [String: Any] = ["fetched_at": formatter.string(from: usage.fetchedAt),
                                      "accounts": accounts, "five_hour": window(usage.fiveHour),
                                      "seven_day": window(usage.sevenDay), "severity": usage.severity]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: payload).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func base(_ profile: AIProfile, status: String) -> ClaudeAccountUsage {
        ClaudeAccountUsage(key: profile.id, label: profile.name, provider: profile.provider.rawValue,
                           status: status, storageDir: profile.claudeStorageDirectory)
    }

    private static func claude(_ profile: AIProfile, now: Date, allowFallback: Bool) async -> ClaudeAccountUsage {
        // Read through the same bounded Keychain CLI used by the legacy collector.
        // Default profiles can follow a live custom Claude login when the default is empty.
        let resolved = await Task.detached(priority: .utility) { () -> (AIProfile, [String: Any]?) in
            if !allowFallback { return (profile, readClaudeCredential(profile)) }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let directories = (try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
            return resolveClaudeCredential(profile, activeDirectory: ActiveClaudeAccountReader.readStorageDir() ?? nil,
                customDirectories: directories.filter { $0.lastPathComponent.hasPrefix(".claude-") }.map(\.path),
                read: readClaudeCredential)
        }.value
        let effectiveProfile = resolved.0
        guard let token = accessToken(resolved.1) else {
            return base(effectiveProfile, status: resolved.1 == nil ? "signed_out" : "expired")
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse else { return base(effectiveProfile, status: "error") }
            guard response.statusCode == 200 else { return base(effectiveProfile, status: response.statusCode == 401 ? "expired" : "error") }
            guard let account = parseClaude(data, profile: effectiveProfile, now: now) else { return base(effectiveProfile, status: "error") }
            return account
        } catch { return base(effectiveProfile, status: "error") }
    }

    static func resolveClaudeCredential(_ profile: AIProfile, activeDirectory: String?,
                                       customDirectories: [String], read: (AIProfile) -> [String: Any]?) -> (AIProfile, [String: Any]?) {
        let original = read(profile)
        if accessToken(original) != nil || profile.claudeStorageDirectory != nil { return (profile, original) }
        if let directory = activeDirectory {
            var active = profile; active.directory = directory
            let credential = read(active)
            if accessToken(credential) != nil { return (active, credential) }
        }
        // Never guess between multiple authenticated accounts.
        let candidates = customDirectories.compactMap { directory -> (AIProfile, [String: Any])? in
            var candidate = profile; candidate.directory = directory
            guard let credential = read(candidate), accessToken(credential) != nil else { return nil }
            return (candidate, credential)
        }
        if candidates.count == 1 { return candidates[0] }
        return (profile, original)
    }

    private static func accessToken(_ credential: [String: Any]?) -> String? {
        guard let oauth = credential?["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        return token
    }

    private static func readClaudeCredential(_ profile: AIProfile) -> [String: Any]? {
        var service = "Claude Code-credentials"
        if let directory = profile.claudeStorageDirectory {
            let hash = SHA256.hash(data: Data(directory.precomposedStringWithCanonicalMapping.utf8))
                .map { String(format: "%02x", $0) }.joined()
            service += "-" + hash.prefix(8)
        }
        var keychainCredential: [String: Any]?
        if let raw = ShellCommand.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"], timeoutSecond: 5),
           let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           !object.isEmpty {
            keychainCredential = object
            if accessToken(object) != nil { return object }
        }
        let url = URL(fileURLWithPath: profile.expandedDirectory).appendingPathComponent(".credentials.json")
        guard let data = try? Data(contentsOf: url) else { return keychainCredential }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? keychainCredential
    }

    public static func parseClaude(_ data: Data, profile: AIProfile, now: Date = Date()) -> ClaudeAccountUsage? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func window(_ key: String) -> UsageWindow? {
            guard let raw = object[key] as? [String: Any], let used = raw["utilization"] as? Double,
                  used.isFinite else { return nil }
            return UsageWindow(utilization: min(100, max(0, used)),
                               resetsAt: (raw["resets_at"] as? String).flatMap(ClaudeUsageReader.date(fromIso:)), asOf: now)
        }
        let session = window("five_hour"), weekly = window("seven_day")
        guard session != nil || weekly != nil else { return nil }
        var account = base(profile, status: "ok")
        account.fiveHour = session; account.sevenDay = weekly; account.asOf = now
        account.severity = severity(max(session?.utilization ?? 0, weekly?.utilization ?? 0))
        return account
    }

    private static func codex(_ profile: AIProfile, now: Date) -> ClaudeAccountUsage {
        let root = URL(fileURLWithPath: profile.expandedDirectory).appendingPathComponent("sessions")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return base(profile, status: "no_data") }
        var recent: [(URL, Date)] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            recent.append((url, values.contentModificationDate ?? .distantPast))
            // Retain only the newest candidates; histories can contain years of logs.
            if recent.count > 64 { recent.sort { $0.1 > $1.1 }; recent = Array(recent.prefix(32)) }
        }
        recent.sort { $0.1 > $1.1 }
        var newest: ClaudeAccountUsage?
        for (url, modified) in recent.prefix(32) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd(),
                  (try? handle.seek(toOffset: size > 1_048_576 ? size - 1_048_576 : 0)) != nil,
                  let data = try? handle.readToEnd(),
                  let candidate = parseCodexTail(data, profile: profile, fallbackDate: modified, now: now) else { continue }
            if newest == nil || (candidate.asOf ?? .distantPast) > (newest?.asOf ?? .distantPast) { newest = candidate }
        }
        return newest ?? base(profile, status: "no_data")
    }

    public static func parseCodexTail(_ data: Data, profile: AIProfile, fallbackDate: Date, now: Date = Date()) -> ClaudeAccountUsage? {
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any], payload["type"] as? String == "token_count",
                  let limits = payload["rate_limits"] as? [String: Any] else { continue }
            func window(_ key: String) -> UsageWindow? {
                guard let raw = limits[key] as? [String: Any], let used = raw["used_percent"] as? Double,
                      used.isFinite else { return nil }
                return UsageWindow(utilization: min(100, max(0, used)),
                                   resetsAt: (raw["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }, asOf: now)
            }
            let session = window("primary"), weekly = window("secondary")
            guard session != nil || weekly != nil else { continue }
            var account = base(profile, status: "ok")
            account.fiveHour = session; account.sevenDay = weekly
            // A local log retains its original timestamp; opening Lidcode cannot make it fresh.
            account.asOf = (object["timestamp"] as? String).flatMap(ClaudeUsageReader.date(fromIso:)) ?? fallbackDate
            account.lastUsedAt = account.asOf
            account.isCarried = now.timeIntervalSince(account.asOf!) > ClaudeUsageReader.staleAfterSecond
            account.severity = severity(max(session?.utilization ?? 0, weekly?.utilization ?? 0))
            return account
        }
        return nil
    }

    private static func severity(_ used: Double) -> String { used >= 90 ? "critical" : used >= 70 ? "warning" : "normal" }
}
