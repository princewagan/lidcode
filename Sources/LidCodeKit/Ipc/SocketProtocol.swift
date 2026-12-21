import Foundation

// MARK: - App ↔ CLI

/// Everything `lidcode` can ask the running app to do. The app owns all state; the CLI
/// is a thin client, so a script and the menu bar always read one shared truth.
public enum AppRequest: Codable, Sendable {
    case status
    case start(second: Int?, mode: HoldMode)
    case stop
    /// `keepUntilTimer` opts this arm out of auto-off-when-done entirely (Amendment
    /// 2): the menu UI passes `false` (auto-off applies by default), the CLI's
    /// `lidcode lid on` passes `true` by default to preserve its documented
    /// fixed-duration contract, and MCP's `lidcode_lid` passes `false` by default
    /// with an explicit opt-out.
    ///
    /// `Bool?`, not `Bool` (Amendment 3, review #2 High #2): an already-installed
    /// CLI predating this field (`~/.local/bin/lidcode`, which is a real copy, not
    /// a symlink — an upgrade does not touch it) sends a `clamshell` payload with
    /// no `keepUntilTimer` key at all. Swift's synthesized `Decodable` only
    /// `decodeIfPresent`s an `Optional`-typed associated value, so a missing key
    /// decodes to `nil` here instead of throwing `keyNotFound` and failing the
    /// whole request. `nil` is then treated as `true` at the one call site that
    /// consumes it (`AppModel`'s `.clamshell` handler) — the CLI's documented
    /// contract (fixed-duration hold, unaffected by session activity), exactly
    /// what an old CLI binary already expects.
    case clamshell(isOn: Bool, second: Int?, mode: HoldMode, keepUntilTimer: Bool?)
    case autowatch(isOn: Bool)
    case watch(pattern: String)
    case unwatch(pattern: String)
    case pattern
    /// Explicit work lease — the agent-awareness path. An agent declares it is busy
    /// instead of being inferred from a process name at 0% CPU.
    ///
    /// `key` makes a claim idempotent: claiming twice with the same key renews the
    /// one lease rather than stacking two. That is what lets a hook fire on every
    /// turn without leaking a lease per turn.
    case claim(label: String, ttlSecond: Int, key: String?)
    case renew(token: String, ttlSecond: Int)
    case release(token: String)
    case releaseKey(key: String)
    case lease
    case recentLog(limit: Int)
    case notify(title: String, body: String)
    case settingList
    /// Session-complete/waiting/errored, usage-threshold, and lid-ending-soon
    /// alerts, most recent first within the runtime's bounded ring buffer.
    case alerts(limit: Int)
    /// Also how the two safety guards are turned on and off — they are persisted
    /// settings, not a transient mode, so they travel in the same patch as every other
    /// threshold. This replaces the old `override(second:)` request, which expressed a
    /// bounded waiver the product no longer has.
    case updateSetting(SettingPatch)
    /// The same sweep the menu bar draws, as text. Shares one implementation with the
    /// panel so a script and the UI can never disagree about what is broken.
    case health
}

/// Only the fields a caller actually passed. Anything nil is left alone, so
/// `lidcode set --soft-battery 25` cannot silently reset every other threshold.
public struct SettingPatch: Codable, Sendable {
    public var softBatteryPercent: Int?
    public var hardBatteryPercent: Int?
    public var idleReleaseSecond: Int?
    public var isChargingOnly: Bool?
    public var thermalCeiling: ThermalLevel?
    public var isNetworkProbeOn: Bool?
    public var isWarpIntegrationOn: Bool?
    public var isBatteryGuardOn: Bool?
    public var isThermalGuardOn: Bool?
    public var sustainedHeatSecond: Int?
    public var holdSecond: Int?
    // Menu bar icon visibility toggles (I1, I2)
    public var menuBarShowStateIcon: Bool?
    public var menuBarShowActiveBadge: Bool?
    public var menuBarShowBlockedBadge: Bool?
    public var menuBarShowErrorBadge: Bool?
    public var menuBarShowTempWarnIcon: Bool?
    public var menuBarShowAlertIcon: Bool?
    public var menuBarShowClaude5h: Bool?
    public var menuBarShowClaude1w: Bool?
    public var menuBarShowCodex5h: Bool?
    public var menuBarShowCodex1w: Bool?
    public var isDimOnLidCloseOn: Bool?
    public var isMemoryWarningOn: Bool?
    public var memoryWarnSwapPercent: Int?
    public var memoryCriticalSwapPercent: Int?
    public var memoryAppRowCount: Int?
    // Alerts and auto-off (Phase 2)
    public var isSessionAlertsOn: Bool?
    public var isUsageAlertsOn: Bool?
    public var isLidEndingAlertOn: Bool?
    public var lidEndingLeadMinute: Int?
    public var usageWarnPercent: Int?
    public var usageCriticalPercent: Int?
    public var isLidOffWhenDoneOn: Bool?

    public init(
        softBatteryPercent: Int? = nil,
        hardBatteryPercent: Int? = nil,
        idleReleaseSecond: Int? = nil,
        isChargingOnly: Bool? = nil,
        thermalCeiling: ThermalLevel? = nil,
        isNetworkProbeOn: Bool? = nil,
        isWarpIntegrationOn: Bool? = nil,
        isBatteryGuardOn: Bool? = nil,
        isThermalGuardOn: Bool? = nil,
        sustainedHeatSecond: Int? = nil,
        holdSecond: Int? = nil,
        menuBarShowStateIcon: Bool? = nil,
        menuBarShowActiveBadge: Bool? = nil,
        menuBarShowBlockedBadge: Bool? = nil,
        menuBarShowErrorBadge: Bool? = nil,
        menuBarShowTempWarnIcon: Bool? = nil,
        menuBarShowAlertIcon: Bool? = nil,
        menuBarShowClaude5h: Bool? = nil,
        menuBarShowClaude1w: Bool? = nil,
        menuBarShowCodex5h: Bool? = nil,
        menuBarShowCodex1w: Bool? = nil,
        isDimOnLidCloseOn: Bool? = nil,
        isMemoryWarningOn: Bool? = nil,
        memoryWarnSwapPercent: Int? = nil,
        memoryCriticalSwapPercent: Int? = nil,
        memoryAppRowCount: Int? = nil,
        isSessionAlertsOn: Bool? = nil,
        isUsageAlertsOn: Bool? = nil,
        isLidEndingAlertOn: Bool? = nil,
        lidEndingLeadMinute: Int? = nil,
        usageWarnPercent: Int? = nil,
        usageCriticalPercent: Int? = nil,
        isLidOffWhenDoneOn: Bool? = nil
    ) {
        self.softBatteryPercent = softBatteryPercent
        self.hardBatteryPercent = hardBatteryPercent
        self.idleReleaseSecond = idleReleaseSecond
        self.isChargingOnly = isChargingOnly
        self.thermalCeiling = thermalCeiling
        self.isNetworkProbeOn = isNetworkProbeOn
        self.isWarpIntegrationOn = isWarpIntegrationOn
        self.isBatteryGuardOn = isBatteryGuardOn
        self.isThermalGuardOn = isThermalGuardOn
        self.sustainedHeatSecond = sustainedHeatSecond
        self.holdSecond = holdSecond
        self.menuBarShowStateIcon = menuBarShowStateIcon
        self.menuBarShowActiveBadge = menuBarShowActiveBadge
        self.menuBarShowBlockedBadge = menuBarShowBlockedBadge
        self.menuBarShowErrorBadge = menuBarShowErrorBadge
        self.menuBarShowTempWarnIcon = menuBarShowTempWarnIcon
        self.menuBarShowAlertIcon = menuBarShowAlertIcon
        self.menuBarShowClaude5h = menuBarShowClaude5h
        self.menuBarShowClaude1w = menuBarShowClaude1w
        self.menuBarShowCodex5h = menuBarShowCodex5h
        self.menuBarShowCodex1w = menuBarShowCodex1w
        self.isDimOnLidCloseOn = isDimOnLidCloseOn
        self.isMemoryWarningOn = isMemoryWarningOn
        self.memoryWarnSwapPercent = memoryWarnSwapPercent
        self.memoryCriticalSwapPercent = memoryCriticalSwapPercent
        self.memoryAppRowCount = memoryAppRowCount
        self.isSessionAlertsOn = isSessionAlertsOn
        self.isUsageAlertsOn = isUsageAlertsOn
        self.isLidEndingAlertOn = isLidEndingAlertOn
        self.lidEndingLeadMinute = lidEndingLeadMinute
        self.usageWarnPercent = usageWarnPercent
        self.usageCriticalPercent = usageCriticalPercent
        self.isLidOffWhenDoneOn = isLidOffWhenDoneOn
    }

    public var isEmpty: Bool {
        softBatteryPercent == nil && hardBatteryPercent == nil && idleReleaseSecond == nil
            && isChargingOnly == nil && thermalCeiling == nil && isNetworkProbeOn == nil
            && isBatteryGuardOn == nil && isThermalGuardOn == nil && isWarpIntegrationOn == nil
            && sustainedHeatSecond == nil && holdSecond == nil
            && menuBarShowStateIcon == nil && menuBarShowActiveBadge == nil
            && menuBarShowBlockedBadge == nil && menuBarShowErrorBadge == nil
            && menuBarShowTempWarnIcon == nil && menuBarShowAlertIcon == nil
            && menuBarShowClaude5h == nil && menuBarShowClaude1w == nil
            && menuBarShowCodex5h == nil && menuBarShowCodex1w == nil
            && isDimOnLidCloseOn == nil
            && isMemoryWarningOn == nil && memoryWarnSwapPercent == nil
            && memoryCriticalSwapPercent == nil && memoryAppRowCount == nil
            && isSessionAlertsOn == nil && isUsageAlertsOn == nil && isLidEndingAlertOn == nil
            && lidEndingLeadMinute == nil && usageWarnPercent == nil
            && usageCriticalPercent == nil && isLidOffWhenDoneOn == nil
    }

    public func applied(to setting: Setting) -> Setting {
        var copy = setting
        if let softBatteryPercent { copy.softBatteryPercent = softBatteryPercent }
        if let hardBatteryPercent { copy.hardBatteryPercent = hardBatteryPercent }
        if let idleReleaseSecond { copy.idleReleaseSecond = idleReleaseSecond }
        if let isChargingOnly { copy.isChargingOnly = isChargingOnly }
        if let thermalCeiling { copy.thermalCeiling = thermalCeiling }
        if let isNetworkProbeOn { copy.isNetworkProbeOn = isNetworkProbeOn }
        if let isWarpIntegrationOn { copy.isWarpIntegrationOn = isWarpIntegrationOn }
        if let isBatteryGuardOn { copy.isBatteryGuardOn = isBatteryGuardOn }
        if let isThermalGuardOn { copy.isThermalGuardOn = isThermalGuardOn }
        if let sustainedHeatSecond { copy.sustainedHeatSecond = sustainedHeatSecond }
        if let holdSecond { copy.holdSecond = holdSecond }
        if let menuBarShowStateIcon { copy.menuBarShowStateIcon = menuBarShowStateIcon }
        if let menuBarShowActiveBadge { copy.menuBarShowActiveBadge = menuBarShowActiveBadge }
        if let menuBarShowBlockedBadge { copy.menuBarShowBlockedBadge = menuBarShowBlockedBadge }
        if let menuBarShowErrorBadge { copy.menuBarShowErrorBadge = menuBarShowErrorBadge }
        if let menuBarShowTempWarnIcon { copy.menuBarShowTempWarnIcon = menuBarShowTempWarnIcon }
        if let menuBarShowAlertIcon { copy.menuBarShowAlertIcon = menuBarShowAlertIcon }
        if let menuBarShowClaude5h { copy.menuBarShowClaude5h = menuBarShowClaude5h }
        if let menuBarShowClaude1w { copy.menuBarShowClaude1w = menuBarShowClaude1w }
        if let menuBarShowCodex5h { copy.menuBarShowCodex5h = menuBarShowCodex5h }
        if let menuBarShowCodex1w { copy.menuBarShowCodex1w = menuBarShowCodex1w }
        if let isDimOnLidCloseOn { copy.isDimOnLidCloseOn = isDimOnLidCloseOn }
        if let isMemoryWarningOn { copy.isMemoryWarningOn = isMemoryWarningOn }
        if let memoryWarnSwapPercent { copy.memoryWarnSwapPercent = memoryWarnSwapPercent }
        if let memoryCriticalSwapPercent { copy.memoryCriticalSwapPercent = memoryCriticalSwapPercent }
        if let memoryAppRowCount { copy.memoryAppRowCount = memoryAppRowCount }
        if let isSessionAlertsOn { copy.isSessionAlertsOn = isSessionAlertsOn }
        if let isUsageAlertsOn { copy.isUsageAlertsOn = isUsageAlertsOn }
        if let isLidEndingAlertOn { copy.isLidEndingAlertOn = isLidEndingAlertOn }
        if let lidEndingLeadMinute { copy.lidEndingLeadMinute = lidEndingLeadMinute }
        if let usageWarnPercent { copy.usageWarnPercent = usageWarnPercent }
        if let usageCriticalPercent { copy.usageCriticalPercent = usageCriticalPercent }
        if let isLidOffWhenDoneOn { copy.isLidOffWhenDoneOn = isLidOffWhenDoneOn }
        return copy.normalized()
    }
}

public enum AppResponse: Codable, Sendable {
    case ok(String)
    case failed(String)
    case snapshot(RuntimeSnapshot)
    case token(String)
    case text([String])
    case log([LogEntry])
    case alertLog([AlertEvent])
}

// MARK: - App ↔ root helper

/// The privileged surface, kept as small as it can possibly be: two power settings
/// and a heartbeat. The helper does not run arbitrary commands on the app's behalf.
public enum HelperRequest: Codable, Sendable {
    /// Set `pmset -a disablesleep`. The helper starts a deadman timer when turning on.
    case setClamshell(isOn: Bool)
    /// Keep the deadman switch fed. Miss it and the helper reverts on its own.
    case heartbeat
    /// `pmset sleepnow` — the hard battery floor, which must win over every assertion.
    case sleepNow(reason: String)
    case status
}

public struct HelperStatus: Codable, Sendable {
    public var isClamshellOn: Bool
    public var isOwnedByLidCode: Bool
    public var secondSinceHeartbeat: Int?
    public var version: String

    public init(isClamshellOn: Bool, isOwnedByLidCode: Bool, secondSinceHeartbeat: Int?, version: String) {
        self.isClamshellOn = isClamshellOn
        self.isOwnedByLidCode = isOwnedByLidCode
        self.secondSinceHeartbeat = secondSinceHeartbeat
        self.version = version
    }
}

public enum HelperResponse: Codable, Sendable {
    case ok
    case failed(String)
    case status(HelperStatus)
}

// MARK: - Framing

public enum Wire {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// One JSON object per line. Newline framing keeps the protocol debuggable with `nc`.
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        try decoder.decode(type, from: line)
    }

    /// Decodes one CLI/MCP request line, or produces an explicit `.failed`
    /// response instead of silently defaulting to `.status` when decoding
    /// fails (Amendment 3, review #2 High #2). The previous behavior —
    /// `(try? Wire.decode(AppRequest.self, from: line)) ?? .status` — made an
    /// undecodable payload (most concretely: an already-installed CLI
    /// predating a newly added, non-optional field) look EXACTLY like a
    /// successful `lidcode status` call: the socket handler returned a real
    /// snapshot, `report(...)` printed it, the process exited 0, and whatever
    /// the caller actually asked for (e.g. `lidcode lid on --timer 8h`) never
    /// happened — with nothing in the output distinguishing that from a
    /// genuine status request. Extracted as a pure function (no socket, no
    /// `LidCodeApp`) so the decode-failure branch is directly unit-testable.
    public enum RequestDecodeOutcome: Sendable {
        case request(AppRequest)
        case failure(AppResponse)
    }

    public static func decodeRequestOrFailure(from line: Data) -> RequestDecodeOutcome {
        guard let request = try? decode(AppRequest.self, from: line) else {
            return .failure(.failed("unrecognized request; the running app does not understand this payload. Update the CLI/MCP server and try again."))
        }
        return .request(request)
    }
}

public enum SocketError: LocalizedError {
    case cannotCreate(String)
    case cannotBind(String)
    case cannotConnect(String)
    case timedOut
    case closed

    public var errorDescription: String? {
        switch self {
        case .cannotCreate(let m): return "cannot create socket: \(m)"
        case .cannotBind(let m):   return "cannot bind socket: \(m)"
        case .cannotConnect(let m):return "cannot connect: \(m)"
        case .timedOut:            return "timed out"
        case .closed:              return "connection closed"
        }
    }
}
