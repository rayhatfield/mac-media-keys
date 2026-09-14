import Foundation
import CoreGraphics

/// Modifier key that, when held with a media key, tells the app to step out
/// of the way for that press and let macOS route it as if we weren't running.
enum BypassModifier: String, CaseIterable {
    case option
    case control
    case command
    case shift
    case none

    static let `default`: BypassModifier = .option

    var displayName: String {
        switch self {
        case .option:  return "Option (\u{2325})"
        case .control: return "Control (\u{2303})"
        case .command: return "Command (\u{2318})"
        case .shift:   return "Shift (\u{21E7})"
        case .none:    return "Off"
        }
    }

    /// The CGEvent flag bit for this modifier, or nil when bypass is off.
    var eventFlag: CGEventFlags? {
        switch self {
        case .option:  return .maskAlternate
        case .control: return .maskControl
        case .command: return .maskCommand
        case .shift:   return .maskShift
        case .none:    return nil
        }
    }
}

/// Manages app configuration including which built-in apps are enabled and custom apps added by the user
class AppConfiguration {
    static let shared = AppConfiguration()

    private let enabledBuiltInAppsKey = "EnabledBuiltInApps"
    private let customAppsKey = "CustomApps"
    private let selectedAppBundleIdKey = "SelectedAppBundleId"
    private let showMenuBarIconKey = "ShowMenuBarIcon"
    private let debugLoggingEnabledKey = "DebugLoggingEnabled"
    private let automaticUpdateChecksEnabledKey = "AutomaticUpdateChecksEnabled"
    private let lastUpdateCheckDateKey = "LastUpdateCheckDate"
    private let skippedUpdateVersionKey = "SkippedUpdateVersion"
    private let nonScriptableAppsKey = "NonScriptableApps"
    private let bypassModifierKey = "BypassModifier"

    private init() {
        // Set default enabled apps if not configured
        if UserDefaults.standard.object(forKey: enabledBuiltInAppsKey) == nil {
            // Enable all built-in apps by default
            let defaultEnabled = MediaApp.allCases.map { $0.rawValue }
            UserDefaults.standard.set(defaultEnabled, forKey: enabledBuiltInAppsKey)
        }

        if UserDefaults.standard.object(forKey: showMenuBarIconKey) == nil {
            UserDefaults.standard.set(true, forKey: showMenuBarIconKey)
        }

        if UserDefaults.standard.object(forKey: automaticUpdateChecksEnabledKey) == nil {
            UserDefaults.standard.set(true, forKey: automaticUpdateChecksEnabledKey)
        }
    }

    // MARK: - App Appearance

    func showsMenuBarIcon() -> Bool {
        UserDefaults.standard.object(forKey: showMenuBarIconKey) as? Bool ?? true
    }

    func setShowsMenuBarIcon(_ shows: Bool) {
        UserDefaults.standard.set(shows, forKey: showMenuBarIconKey)
        NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
    }

    // MARK: - Update Checks

    func automaticUpdateChecksEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: automaticUpdateChecksEnabledKey)
    }

    func setAutomaticUpdateChecksEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: automaticUpdateChecksEnabledKey)
    }

    func lastUpdateCheckDate() -> Date? {
        UserDefaults.standard.object(forKey: lastUpdateCheckDateKey) as? Date
    }

    func setLastUpdateCheckDate(_ date: Date) {
        UserDefaults.standard.set(date, forKey: lastUpdateCheckDateKey)
    }

    /// The version the user chose to skip notifications for (from an automatic check).
    func skippedUpdateVersion() -> String? {
        UserDefaults.standard.string(forKey: skippedUpdateVersionKey)
    }

    func setSkippedUpdateVersion(_ version: String) {
        UserDefaults.standard.set(version, forKey: skippedUpdateVersionKey)
    }

    // MARK: - Bypass Key

    /// Modifier that disarms forwarding for a single media-key press.
    /// Defaults to Option; an unrecognized stored value also falls back to it.
    func bypassModifier() -> BypassModifier {
        guard let raw = UserDefaults.standard.string(forKey: bypassModifierKey),
              let modifier = BypassModifier(rawValue: raw) else {
            return .default
        }
        return modifier
    }

    func setBypassModifier(_ modifier: BypassModifier) {
        UserDefaults.standard.set(modifier.rawValue, forKey: bypassModifierKey)
        NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
    }

    // MARK: - Debug Logging

    func isDebugLoggingEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: debugLoggingEnabledKey)
    }

    func setDebugLoggingEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: debugLoggingEnabledKey)
    }

    // MARK: - AppleScript Support

    /// Whether we can drive this app with AppleScript. Learned at runtime:
    /// apps with no usable scripting dictionary (e.g. Qobuz) fail with a
    /// "command not defined" error, and we remember that so we can stop
    /// swallowing their track-navigation keys — those apps listen for the
    /// media key itself, which only reaches them if we let it through.
    func isAppScriptable(_ bundleId: String) -> Bool {
        let known = UserDefaults.standard.stringArray(forKey: nonScriptableAppsKey) ?? []
        return !known.contains(bundleId)
    }

    func setAppScriptable(_ scriptable: Bool, bundleId: String) {
        var known = UserDefaults.standard.stringArray(forKey: nonScriptableAppsKey) ?? []
        let contains = known.contains(bundleId)
        if scriptable {
            guard contains else { return }
            known.removeAll { $0 == bundleId }
        } else {
            guard !contains else { return }
            known.append(bundleId)
        }
        UserDefaults.standard.set(known, forKey: nonScriptableAppsKey)
        NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
    }

    // MARK: - Built-in Apps

    /// Get list of enabled built-in apps
    func enabledBuiltInApps() -> [MediaApp] {
        guard let enabledNames = UserDefaults.standard.stringArray(forKey: enabledBuiltInAppsKey) else {
            return MediaApp.allCases
        }
        return MediaApp.allCases.filter { enabledNames.contains($0.rawValue) }
    }

    /// Check if a built-in app is enabled
    func isBuiltInAppEnabled(_ app: MediaApp) -> Bool {
        guard let enabledNames = UserDefaults.standard.stringArray(forKey: enabledBuiltInAppsKey) else {
            return true
        }
        return enabledNames.contains(app.rawValue)
    }

    /// Enable or disable a built-in app
    func setBuiltInAppEnabled(_ app: MediaApp, enabled: Bool) {
        var enabledNames = UserDefaults.standard.stringArray(forKey: enabledBuiltInAppsKey) ?? MediaApp.allCases.map { $0.rawValue }

        if enabled {
            if !enabledNames.contains(app.rawValue) {
                enabledNames.append(app.rawValue)
            }
        } else {
            enabledNames.removeAll { $0 == app.rawValue }
        }

        UserDefaults.standard.set(enabledNames, forKey: enabledBuiltInAppsKey)
        NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
    }

    // MARK: - Custom Apps

    /// Get list of custom apps added by the user
    func customApps() -> [CustomMediaApp] {
        guard let data = UserDefaults.standard.data(forKey: customAppsKey),
              let apps = try? JSONDecoder().decode([CustomMediaApp].self, from: data) else {
            return []
        }
        return apps
    }

    /// Add a custom app
    func addCustomApp(_ app: CustomMediaApp) {
        var apps = customApps()
        // Don't add duplicates
        if !apps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
            apps.append(app)
            saveCustomApps(apps)
            NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
        }
    }

    /// Remove a custom app
    func removeCustomApp(_ app: CustomMediaApp) {
        var apps = customApps()
        apps.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        saveCustomApps(apps)
        NotificationCenter.default.post(name: .appConfigurationChanged, object: nil)
    }

    private func saveCustomApps(_ apps: [CustomMediaApp]) {
        if let data = try? JSONEncoder().encode(apps) {
            UserDefaults.standard.set(data, forKey: customAppsKey)
        }
    }

    // MARK: - All Available Apps

    /// Get all apps that should appear in the menu (enabled built-in + custom)
    func allAvailableApps() -> [CustomMediaApp] {
        var apps: [CustomMediaApp] = []

        // Add enabled built-in apps
        for builtIn in enabledBuiltInApps() {
            apps.append(builtIn.toCustomApp())
        }

        // Add custom apps
        apps.append(contentsOf: customApps())

        return apps
    }

    // MARK: - Selected App

    /// Get the currently selected app's bundle identifier
    func selectedAppBundleId() -> String? {
        return UserDefaults.standard.string(forKey: selectedAppBundleIdKey)
    }

    /// Set the selected app by bundle identifier
    func setSelectedAppBundleId(_ bundleId: String) {
        UserDefaults.standard.set(bundleId, forKey: selectedAppBundleIdKey)
    }

    /// Get the currently selected app, or default to first available
    func selectedApp() -> CustomMediaApp? {
        let available = allAvailableApps()
        if let bundleId = selectedAppBundleId(),
           let app = available.first(where: { $0.bundleIdentifier == bundleId }) {
            return app
        }
        return available.first
    }
}

// MARK: - Notification

extension Notification.Name {
    static let appConfigurationChanged = Notification.Name("AppConfigurationChanged")
    static let automationPermissionRequired = Notification.Name("AutomationPermissionRequired")
}
