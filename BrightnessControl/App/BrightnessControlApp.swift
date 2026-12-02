import SwiftUI

@main
struct BrightnessControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("BrightnessControl", systemImage: "sun.max.fill") {
            MenuBarView()
                .environmentObject(AppState.shared)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppState.shared.start()
    }

    /// Opening the app while it's already running has nothing to show (it
    /// lives in the menu bar) — but it's the moment to re-ask for a missing
    /// permission, since that's usually why the user opened it again.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        AppState.shared.checkPermissionsOnOpen()
        return true
    }
}
