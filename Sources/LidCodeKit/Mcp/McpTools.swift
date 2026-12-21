import Foundation

/// One entry in `tools/list`. `inputSchema` is plain JSON Schema (`type: "object"`,
/// `properties`, `required`), the shape every MCP client already expects.
public struct McpToolDefinition: Sendable {
    public var name: String
    public var description: String
    public var inputSchema: McpValue
}

/// The result of one `tools/call`. `summary` is a short, human-readable sentence
/// written for Claude to read directly — e.g. "Lid mode ON · 1h 12m left · 2 active
/// sessions" — so a caller never has to parse `json` just to answer something like
/// "how much time is left". `json` carries the same facts in a structured shape for
/// anything that does need a specific field. `isError` marks a tool-level failure
/// (bad arguments, app unreachable) without failing the JSON-RPC call itself —
/// `tools/call` always succeeds at the protocol layer; only the tool's own outcome
/// can fail, which is the MCP convention for distinguishing "the server is broken"
/// from "the thing you asked for could not be done".
public struct McpToolResult: Sendable {
    public var summary: String
    public var json: McpValue
    public var isError: Bool

    public init(summary: String, json: McpValue = .null, isError: Bool = false) {
        self.summary = summary
        self.json = json
        self.isError = isError
    }
}

/// The 8 tools `lidcode mcp` exposes, each a small pure function from
/// `AppControlling` + decoded arguments to an `McpToolResult`. None of these touch
/// stdin/stdout directly — `McpServer` owns the JSON-RPC envelope around them.
public enum McpTools {
    public static func call(name: String, arguments: McpValue?, app: AppControlling) -> McpToolResult {
        switch name {
        case "lidcode_status":       return status(arguments: arguments, app: app)
        case "lidcode_lid":          return lid(arguments: arguments, app: app)
        case "lidcode_usage":        return usage(arguments: arguments, app: app)
        case "lidcode_sessions":     return sessions(arguments: arguments, app: app)
        case "lidcode_alerts":       return alerts(arguments: arguments, app: app)
        case "lidcode_guard":        return guardTool(arguments: arguments, app: app)
        case "lidcode_settings":     return settings(arguments: arguments, app: app)
        case "lidcode_restart_app":  return restartApp(arguments: arguments, app: app)
        default:
            return McpToolResult(summary: "Unknown tool '\(name)'. Call tools/list for the available tools.", isError: true)
        }
    }

    // MARK: - 1. lidcode_status

    /// Reads with a short, bounded socket timeout (a few seconds) so a hung app
    /// cannot block this call — or the whole stdio loop — indefinitely. If the app
    /// is down or hung, this reports that fact instead of throwing, and names
    /// `lidcode_restart_app` as the fix.
    static func status(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let autoRestart = arguments?["autoRestartIfDown"]?.boolValue ?? false
        // Short on purpose: this is the one tool that must never make stdio wait
        // through a full default timeout just to tell the caller "it's down".
        var response = app.send(.status, timeoutSecond: 3)
        if case .failed = response, autoRestart {
            _ = restartApp(arguments: nil, app: app)
            Thread.sleep(forTimeInterval: 3)
            response = app.send(.status, timeoutSecond: 3)
        }
        guard case .snapshot(let snapshot) = response else {
            let detail: String
            if case .failed(let message) = response { detail = message } else { detail = "no response" }
            return McpToolResult(
                summary: "LidCode app is not running or not responding (\(detail)). "
                    + "Call lidcode_restart_app to relaunch it, then try again.",
                json: .object(["isRunning": .bool(false), "detail": .string(detail)]))
        }

        let activeCount = snapshot.agentSession.activeCount
        var parts: [String] = []
        if snapshot.isClamshellActive {
            parts.append("Lid mode ON")
        } else if snapshot.isAwakeHeld {
            parts.append("Awake hold ON")
        } else {
            parts.append("Awake OFF")
        }
        if let remaining = snapshot.remainingDisplay?.caption { parts.append(remaining) }
        parts.append("\(activeCount) active session\(activeCount == 1 ? "" : "s")")
        if snapshot.isStalled { parts.append("WARNING: runtime appears stalled") }

        let json: McpValue = .object([
            "isRunning": .bool(true),
            "isHeld": .bool(snapshot.isAwakeHeld),
            "isClamshellActive": .bool(snapshot.isClamshellActive),
            "isClamshellArmed": .bool(snapshot.isClamshellArmed),
            "physicalLid": .string(snapshot.physicalLid.state.rawValue),
            "remainingSecond": snapshot.remainingSecond.map(McpValue.init) ?? .null,
            "remainingDisplay": McpValue(snapshot.remainingDisplay?.caption),
            "expiresAt": timeFields(snapshot.expiresAt),
            "battery": .string(snapshot.battery.display),
            "thermal": .string(snapshot.thermal.level.display),
            "activeSessionCount": .number(Double(activeCount)),
            "isStalled": .bool(snapshot.isStalled),
        ])
        return McpToolResult(summary: parts.joined(separator: " · "), json: json)
    }

    // MARK: - 2. lidcode_lid

    static func lid(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        guard let isOn = arguments?["on"]?.boolValue else {
            return McpToolResult(summary: "Argument 'on' (boolean) is required.", isError: true)
        }
        let minutes = arguments?["minutes"]?.intValue
        let second = minutes.map { $0 * 60 }
        // Default to `.manual`, matching the CLI's own `lidcode lid` default — a
        // smart-mode default would release after `idleReleaseSecond` with no running
        // session and make a timer argument silently meaningless.
        let mode = (arguments?["mode"]?.stringValue).flatMap(HoldMode.init(rawValue:)) ?? .manual
        // MCP's default is the opposite of the CLI's: auto-off-when-done applies
        // unless the caller explicitly opts out with `keep_until_timer: true`.
        // (Amendment 2, review #1.)
        let keepUntilTimer = arguments?["keep_until_timer"]?.boolValue ?? false
        let response = app.send(.clamshell(isOn: isOn, second: second, mode: mode, keepUntilTimer: keepUntilTimer), timeoutSecond: 5)
        return simpleResult(
            response,
            successPrefix: isOn ? "Lid-closed protection turned on" : "Lid-closed protection turned off")
    }

    // MARK: - 3. lidcode_usage

    static func usage(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let response = app.send(.status, timeoutSecond: 5)
        guard case .snapshot(let snapshot) = response else { return unreachableResult(response) }
        guard let usage = snapshot.usage, !usage.accounts.isEmpty else {
            return McpToolResult(summary: "No usage data available yet.", json: .object(["accounts": .array([])]))
        }
        let accounts: [McpValue] = usage.accounts.map { account in
            .object([
                "key": .string(account.key),
                "label": .string(account.label),
                "provider": .string(account.provider),
                "status": .string(account.status),
                "fiveHourPercent": account.fiveHour.map { McpValue($0.utilization) } ?? .null,
                "fiveHourResetsAt": timeFields(account.fiveHour?.resetsAt),
                "sevenDayPercent": account.sevenDay.map { McpValue($0.utilization) } ?? .null,
                "sevenDayResetsAt": timeFields(account.sevenDay?.resetsAt),
            ])
        }
        let worst = usage.accounts
            .map { max($0.fiveHour?.utilization ?? 0, $0.sevenDay?.utilization ?? 0) }
            .max() ?? 0
        let summary = "\(usage.accounts.count) account(s); highest usage \(Int(worst))%"
        return McpToolResult(summary: summary, json: .object(["accounts": .array(accounts)]))
    }

    // MARK: - 4. lidcode_sessions

    static func sessions(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let response = app.send(.status, timeoutSecond: 5)
        guard case .snapshot(let snapshot) = response else { return unreachableResult(response) }
        let sessions = snapshot.agentSession.sessions
        let items: [McpValue] = sessions.map { session in
            .object([
                "id": .string(session.id),
                "agent": .string(session.agent),
                "title": .string(session.title),
                "project": .string(session.project),
                "status": .string(session.status.rawValue),
                "lastSeenAt": timeFields(session.lastSeenAt),
                "cwd": .string(session.cwd),
            ])
        }
        let runningCount = sessions.filter { $0.status == .running }.count
        let summary = sessions.isEmpty
            ? "No tracked agent sessions."
            : "\(sessions.count) session(s), \(runningCount) currently running."
        return McpToolResult(summary: summary, json: .object(["sessions": .array(items)]))
    }

    // MARK: - 5. lidcode_alerts

    static func alerts(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let limit = (arguments?["limit"]?.intValue).map { max(1, min(50, $0)) } ?? 20
        let response = app.send(.alerts(limit: limit), timeoutSecond: 5)
        guard case .alertLog(let events) = response else { return unreachableResult(response) }
        let items: [McpValue] = events.map { event in
            .object([
                "kind": .string(event.kind.rawValue),
                "message": .string(event.message),
                "at": timeFields(event.at),
            ])
        }
        // `events` is most-recent-first (review #9) — the first element, not
        // the last, is the most recent one.
        let summary = events.isEmpty
            ? "No alerts recorded yet."
            : "\(events.count) recent alert(s); most recent: \(events.first?.message ?? "")"
        return McpToolResult(summary: summary, json: .object(["alerts": .array(items)]))
    }

    // MARK: - 6. lidcode_guard

    static func guardTool(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let battery = arguments?["battery"]?.boolValue
        let thermal = arguments?["thermal"]?.boolValue
        guard battery != nil || thermal != nil else {
            return McpToolResult(
                summary: "Provide at least one of 'battery' or 'thermal' (true = protect, false = override).",
                isError: true)
        }
        let patch = SettingPatch(isBatteryGuardOn: battery, isThermalGuardOn: thermal)
        return simpleResult(app.send(.updateSetting(patch), timeoutSecond: 5), successPrefix: "Guard settings updated")
    }

    // MARK: - 7. lidcode_settings

    static func settings(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        if let fields = arguments?["patch"]?.objectValue {
            var patch = SettingPatch()
            if let v = fields["isLidOffWhenDoneOn"]?.boolValue { patch.isLidOffWhenDoneOn = v }
            if let v = fields["lidEndingLeadMinute"]?.intValue { patch.lidEndingLeadMinute = v }
            if let v = fields["usageWarnPercent"]?.intValue { patch.usageWarnPercent = v }
            if let v = fields["usageCriticalPercent"]?.intValue { patch.usageCriticalPercent = v }
            if let v = fields["isSessionAlertsOn"]?.boolValue { patch.isSessionAlertsOn = v }
            if let v = fields["isUsageAlertsOn"]?.boolValue { patch.isUsageAlertsOn = v }
            if let v = fields["isLidEndingAlertOn"]?.boolValue { patch.isLidEndingAlertOn = v }
            guard !patch.isEmpty else {
                return McpToolResult(summary: "No recognized fields in 'patch'.", isError: true)
            }
            return simpleResult(app.send(.updateSetting(patch), timeoutSecond: 5), successPrefix: "Settings updated")
        }
        // No patch: a read. Reuses `AppRequest.settingList`'s text lines verbatim —
        // the same lines `lidcode setting` prints — rather than re-deriving them.
        let response = app.send(.settingList, timeoutSecond: 5)
        guard case .text(let lines) = response else { return unreachableResult(response) }
        return McpToolResult(
            summary: lines.joined(separator: " · "),
            json: .object(["lines": .array(lines.map(McpValue.init))]))
    }

    // MARK: - 8. lidcode_restart_app

    /// Recovers a HUNG copy, not just a missing one (Amendment 2, review #9).
    ///
    /// By definition this tool is reached for an app that is not responding on
    /// its socket — that includes a copy that is still running but wedged, not
    /// only one that has crashed or was never started. `open -n` alone against a
    /// still-alive hung copy does nothing useful: the new instance's own
    /// `SingleInstanceGuard` sees the hung copy still holding the lock and exits
    /// immediately, so "restart" silently failed to recover exactly the case it
    /// exists for. Killing the old copy first (by executable path, not by PID —
    /// this tool has no PID to work with) makes the subsequent launch actually
    /// land. If launchd owns the job, killing it also lets `KeepAlive` restart it
    /// on its own; the `open -n` fallback below is for the unsupervised case, and
    /// is a harmless no-op (refused by the new copy's own guard) if the
    /// supervised restart already won the race.
    static func restartApp(arguments: McpValue?, app: AppControlling) -> McpToolResult {
        let bundlePath = "/Applications/LidCode.app"
        guard FileManager.default.fileExists(atPath: bundlePath) else {
            return McpToolResult(
                summary: "LidCode.app was not found at \(bundlePath); cannot relaunch it automatically.",
                json: .object(["launched": .bool(false), "expectedPath": .string(bundlePath)]),
                isError: true)
        }
        let executablePath = bundlePath + "/Contents/MacOS/LidCode"
        _ = ShellCommand.run("/usr/bin/pkill", ["-f", executablePath], timeoutSecond: 5)
        _ = ShellCommand.run("/usr/bin/open", ["-n", bundlePath], timeoutSecond: 10)
        return McpToolResult(
            summary: "Relaunch requested for LidCode.app. Give it a few seconds, then call lidcode_status again.",
            json: .object(["launched": .bool(true), "path": .string(bundlePath)]))
    }

    // MARK: - Shared helpers

    private static func simpleResult(_ response: AppResponse, successPrefix: String) -> McpToolResult {
        switch response {
        case .ok(let message):
            return McpToolResult(summary: "\(successPrefix): \(message)", json: .object(["ok": .bool(true), "detail": .string(message)]))
        case .failed(let message):
            return McpToolResult(summary: "Failed: \(message)", json: .object(["ok": .bool(false), "detail": .string(message)]), isError: true)
        default:
            return unreachableResult(response)
        }
    }

    private static func unreachableResult(_ response: AppResponse) -> McpToolResult {
        let detail: String
        if case .failed(let message) = response { detail = message } else { detail = "unexpected response from LidCode app" }
        return McpToolResult(
            summary: "LidCode app is not running or not responding (\(detail)). Call lidcode_restart_app, then try again.",
            json: .object(["isRunning": .bool(false), "detail": .string(detail)]),
            isError: true)
    }

    /// Both absolute (local time) and relative ("in 42m") forms for a lid-end or
    /// usage-reset timestamp, so a caller never has to do its own date arithmetic
    /// just to answer "how much time is left".
    private static func timeFields(_ date: Date?, now: Date = Date()) -> McpValue {
        guard let date else { return .null }
        return .object([
            "at": .string(DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)),
            "relative": .string(relativeDescription(secondFromNow: date.timeIntervalSince(now))),
        ])
    }

    private static func relativeDescription(secondFromNow: TimeInterval) -> String {
        let isPast = secondFromNow < 0
        let total = Int(abs(secondFromNow).rounded())
        let hour = total / 3600
        let minute = (total % 3600) / 60
        let magnitude: String
        if hour > 0 {
            magnitude = "\(hour)h \(minute)m"
        } else if minute > 0 {
            magnitude = "\(minute)m"
        } else {
            magnitude = "under a minute"
        }
        return isPast ? "\(magnitude) ago" : "in \(magnitude)"
    }

    // MARK: - Tool directory (`tools/list`)

    public static let all: [McpToolDefinition] = [
        McpToolDefinition(
            name: "lidcode_status",
            description: """
                Returns LidCode's current state: whether the Mac is being kept awake, \
                whether closed-lid protection is on and how long it has left, battery/thermal \
                readings, and the number of active agent sessions. Use this to answer "is my Mac \
                staying awake", "how much time is left on the lid timer", or "is anything running". \
                Works even if the app is down or hung — reports that explicitly instead of hanging, \
                with a short (few-second) timeout.
                """,
            inputSchema: schema([
                "autoRestartIfDown": boolProp(
                    "If true and the app does not respond, attempt one relaunch and retry once "
                        + "before giving up. Defaults to false — a plain status check should never "
                        + "have a side effect unless explicitly asked for."),
            ])),
        McpToolDefinition(
            name: "lidcode_lid",
            description: """
                Turns closed-lid protection on or off, optionally for a fixed number of minutes. \
                Use this when asked to "keep the Mac awake with the lid closed", "turn off lid \
                mode", or "keep it awake for 2 hours". `on: false` turns protection off immediately. \
                By default, protection turns itself off automatically once every tracked session \
                has finished (auto-off-when-done); pass `keep_until_timer: true` to hold for the \
                full duration regardless of session activity.
                """,
            inputSchema: schema([
                "on": boolProp("true to turn closed-lid protection on, false to turn it off."),
                "minutes": intProp(
                    "Optional duration in minutes. Omit to use the configured default hold "
                        + "duration (1 hour unless changed in Settings) rather than an indefinite hold.",
                    minimum: 1, maximum: 180),
                "mode": enumProp(
                    "How the hold behaves once work goes quiet. 'manual' holds for the full "
                        + "duration regardless of activity (the default). 'smart' releases early "
                        + "once no agent session has been active for a while.",
                    values: ["manual", "smart"]),
                "keep_until_timer": boolProp(
                    "If true, this arm is exempt from auto-off-when-done and holds for the full "
                        + "duration regardless of session activity. Defaults to false (auto-off applies)."),
            ], required: ["on"])),
        McpToolDefinition(
            name: "lidcode_usage",
            description: """
                Returns Claude/Codex rate-limit usage per configured account: percentage used in \
                the current 5-hour and 7-day windows, and when each window resets (both absolute \
                local time and relative, e.g. "in 2h 10m"). Use this to answer "how much usage do \
                I have left" or "when does my limit reset".
                """,
            inputSchema: schema([:])),
        McpToolDefinition(
            name: "lidcode_sessions",
            description: """
                Lists every tracked Claude/Codex agent session with its status (running, blocked \
                on you, errored, or finished), title, project, and working directory. Use this to \
                answer "what is currently running" or "is anything waiting on me".
                """,
            inputSchema: schema([:])),
        McpToolDefinition(
            name: "lidcode_alerts",
            description: """
                Returns the most recent session-complete/waiting/errored, usage-threshold, and \
                lid-ending-soon alerts LidCode has fired, most recent first. Use this to answer \
                "what happened while I was away" or "did anything need my attention".
                """,
            inputSchema: schema([
                "limit": intProp("Maximum number of alerts to return. Defaults to 20.", minimum: 1, maximum: 50),
            ])),
        McpToolDefinition(
            name: "lidcode_guard",
            description: """
                Turns the battery-floor or thermal-ceiling safety guard on (protected, the default) \
                or off (override — keep going past the floor/ceiling). Use this when asked to \
                "override the battery guard" or "stop LidCode from pausing when it gets hot".
                """,
            inputSchema: schema([
                "battery": boolProp("true = enforce the battery floor, false = override it."),
                "thermal": boolProp("true = enforce the thermal ceiling, false = override it."),
            ])),
        McpToolDefinition(
            name: "lidcode_settings",
            description: """
                Reads or writes LidCode's tunable thresholds. Call with no arguments to read the \
                current settings as text lines. Pass a 'patch' object to change one or more of: \
                isLidOffWhenDoneOn, lidEndingLeadMinute (1-60), usageWarnPercent (50-99), \
                usageCriticalPercent (60-100), isSessionAlertsOn, isUsageAlertsOn, isLidEndingAlertOn.
                """,
            inputSchema: schema([
                "patch": .object([
                    "type": .string("object"),
                    "description": .string(
                        "Only the fields to change; every field is optional and anything omitted "
                            + "is left alone."),
                    "properties": .object([
                        "isLidOffWhenDoneOn": boolProp("Turn closed-lid protection off automatically once all sessions finish."),
                        "lidEndingLeadMinute": intProp("Minutes before timer expiry the warning fires.", minimum: 1, maximum: 60),
                        "usageWarnPercent": intProp("Usage percent that triggers the 'approaching limit' alert.", minimum: 50, maximum: 99),
                        "usageCriticalPercent": intProp("Usage percent that triggers the 'at limit' alert.", minimum: 60, maximum: 100),
                        "isSessionAlertsOn": boolProp("Notify when a session finishes, errors, or needs you."),
                        "isUsageAlertsOn": boolProp("Notify when usage crosses the warn/critical thresholds."),
                        "isLidEndingAlertOn": boolProp("Notify a few minutes before closed-lid protection's timer ends."),
                    ]),
                ]),
            ])),
        McpToolDefinition(
            name: "lidcode_restart_app",
            description: """
                Relaunches /Applications/LidCode.app. Use this after lidcode_status reports the \
                app is not running or not responding, then call lidcode_status again a few \
                seconds later to confirm it is back.
                """,
            inputSchema: schema([:])),
    ]

    private static func schema(_ properties: [String: McpValue], required: [String] = []) -> McpValue {
        var object: [String: McpValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty { object["required"] = .array(required.map(McpValue.string)) }
        return .object(object)
    }

    private static func boolProp(_ description: String) -> McpValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    private static func intProp(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> McpValue {
        var object: [String: McpValue] = ["type": .string("integer"), "description": .string(description)]
        if let minimum { object["minimum"] = .number(Double(minimum)) }
        if let maximum { object["maximum"] = .number(Double(maximum)) }
        return .object(object)
    }

    private static func enumProp(_ description: String, values: [String]) -> McpValue {
        .object([
            "type": .string("string"),
            "description": .string(description),
            "enum": .array(values.map(McpValue.string)),
        ])
    }
}
