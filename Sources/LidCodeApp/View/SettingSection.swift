import SwiftUI
import LidCodeKit

/// Everyday preferences. Technical thresholds remain in the configuration and CLI.
struct SettingSection: View {
    @AppStorage("showMemoryList") private var showMemoryList = true
    @AppStorage("appTheme") private var themeName = AppTheme.blue.rawValue
    @ObservedObject var model: AppModel
    @Binding var isExpanded: Bool

    private var setting: Setting { model.setting }
    private var theme: AppTheme { AppTheme(rawValue: themeName) ?? .blue }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isExpanded {
                Stepper(value: Binding(
                    get: { setting.softBatteryPercent },
                    set: { model.updateSetting(SettingPatch(softBatteryPercent: $0)) }
                ), in: Setting.softBatteryRange, step: 5) {
                    HStack {
                        Text("Sleep below")
                        Text("\(setting.softBatteryPercent)% battery")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .disabled(!setting.isBatteryGuardOn)
                .help(setting.isBatteryGuardOn
                      ? "Let your Mac sleep when the battery reaches this level."
                      : "Battery protection is disabled in your configuration.")

                guardRow

                Toggle("Keep awake only when plugged in", isOn: Binding(
                    get: { setting.isChargingOnly },
                    set: { model.updateSetting(SettingPatch(isChargingOnly: $0)) }
                ))

                Divider().opacity(0.5)

                Toggle("Show memory list", isOn: $showMemoryList)

                Toggle("Show memory warnings", isOn: Binding(
                    get: { setting.isMemoryWarningOn },
                    set: { model.updateSetting(SettingPatch(isMemoryWarningOn: $0)) }
                ))
                .help("Warn when memory is low. This does not stop your work.")

                Toggle("Connect to Warp", isOn: Binding(
                    get: { setting.isWarpIntegrationOn },
                    set: { model.updateSetting(SettingPatch(isWarpIntegrationOn: $0)) }
                ))
                .help("Use local Warp activity to detect running work.")

                Divider().opacity(0.5)

                Toggle("Turn off lid-closed mode when sessions finish", isOn: Binding(
                    get: { setting.isLidOffWhenDoneOn },
                    set: { model.updateSetting(SettingPatch(isLidOffWhenDoneOn: $0)) }
                ))
                .help("Once every running Claude/Codex session has finished, disarm closed-lid protection on its own.")

                Toggle("Alert when a session finishes or needs you", isOn: Binding(
                    get: { setting.isSessionAlertsOn },
                    set: { model.updateSetting(SettingPatch(isSessionAlertsOn: $0)) }
                ))

                Toggle("Alert near usage limits", isOn: Binding(
                    get: { setting.isUsageAlertsOn },
                    set: { model.updateSetting(SettingPatch(isUsageAlertsOn: $0)) }
                ))

                Toggle("Warn before lid-closed protection ends", isOn: Binding(
                    get: { setting.isLidEndingAlertOn },
                    set: { model.updateSetting(SettingPatch(isLidEndingAlertOn: $0)) }
                ))
            }
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .tint(theme.color)
        .toggleStyle(ThemeCheckboxStyle(color: theme.color))
    }

    /// Persistent overrides for the two user-waivable safety guards.
    private var guardRow: some View {
        HStack(spacing: 7) {
            GuardToggle(
                isOn: setting.isBatteryGuardOn,
                onLabel: "Sleep at \(setting.softBatteryPercent)%",
                offLabel: "Override battery",
                symbolName: "battery.25",
                detail: setting.isBatteryGuardOn
                    ? "Battery protection is on. LidCode releases the hold at \(setting.softBatteryPercent)% so the Mac can sleep with charge left to resume. Click to override it."
                    : "Battery protection is overridden. The hard \(setting.hardBatteryPercent)% floor still forces sleep and cannot be turned off.",
                onToggle: { model.setBatteryGuard($0) }
            )
            GuardToggle(
                isOn: setting.isThermalGuardOn,
                onLabel: "Sleep when hot",
                offLabel: "Override temp",
                symbolName: "thermometer.medium",
                detail: setting.isThermalGuardOn
                    ? "Temperature protection is on. LidCode releases the hold after \(setting.sustainedHeatSecond / 60) continuous minutes at or above \(setting.thermalCeiling.display). Click to override it."
                    : "Temperature protection is overridden. Critical heat while the lid is shut still forces sleep so the Mac can cool safely.",
                onToggle: { model.setThermalGuard($0) }
            )
        }
    }
}
