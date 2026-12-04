import Foundation

/// UserDefaults-backed settings. Per-display brightness is keyed by the
/// display's stable prefsId so values survive reconnects and reboots.
final class SettingsStore {
    private let defaults = UserDefaults.standard

    private enum Key {
        static let sync = "syncEnabled"
        static let fkeys = "fkeysEnabled"
        static let brightnessShortcuts = "brightnessShortcuts"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let mediaKeys = "interceptMediaKeys"
        static let loginConfigured = "didConfigureLoginItem"
        static func brightness(_ prefsId: String) -> String { "brightness.\(prefsId)" }
        static func xdrBoost(_ prefsId: String) -> String { "xdrboost.\(prefsId)" }
    }

    var syncEnabled: Bool {
        get { defaults.bool(forKey: Key.sync) }
        set { defaults.set(newValue, forKey: Key.sync) }
    }

    /// F1/F2 hotkeys default to ON (core feature of this app).
    var fkeysEnabled: Bool {
        get { defaults.object(forKey: Key.fkeys) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.fkeys) }
    }

    var brightnessShortcuts: BrightnessShortcuts {
        get {
            guard let data = defaults.data(forKey: Key.brightnessShortcuts),
                  let shortcuts = try? JSONDecoder().decode(BrightnessShortcuts.self, from: data),
                  !shortcuts.hasDuplicate else { return .defaults }
            return shortcuts
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.brightnessShortcuts)
            }
        }
    }

    var showMenuBarIcon: Bool {
        get { defaults.object(forKey: Key.showMenuBarIcon) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showMenuBarIcon) }
    }

    /// Media-key interception defaults to OFF (needs Accessibility).
    var interceptMediaKeys: Bool {
        get { defaults.bool(forKey: Key.mediaKeys) }
        set { defaults.set(newValue, forKey: Key.mediaKeys) }
    }

    var didConfigureLoginItem: Bool {
        get { defaults.bool(forKey: Key.loginConfigured) }
        set { defaults.set(newValue, forKey: Key.loginConfigured) }
    }

    func brightness(for prefsId: String) -> Double? {
        defaults.object(forKey: Key.brightness(prefsId)) as? Double
    }

    func setBrightness(_ value: Double, for prefsId: String) {
        defaults.set(value, forKey: Key.brightness(prefsId))
    }

    func xdrBoost(for prefsId: String) -> Double? {
        defaults.object(forKey: Key.xdrBoost(prefsId)) as? Double
    }

    func setXDRBoost(_ value: Double, for prefsId: String) {
        defaults.set(value, forKey: Key.xdrBoost(prefsId))
    }
}
