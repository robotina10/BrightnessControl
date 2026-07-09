import Foundation
import ServiceManagement

/// Launch-at-login via SMAppService (macOS 13+). Works outside the App
/// Store with no entitlement; the item shows up in System Settings →
/// General → Login Items.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Registration can fail when running from a non-.app context
            // (e.g. bare debug binary) — non-fatal, the toggle re-syncs
            // from .status next time the popover opens.
            NSLog("LoginItem: \(enabled ? "register" : "unregister") failed: \(error)")
        }
    }
}
