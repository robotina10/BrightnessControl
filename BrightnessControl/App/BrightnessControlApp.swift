import AppKit
import Combine
import CoreServices
import SwiftUI

@main
struct BrightnessControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { appDelegate.showControlsWindow() }
                        .keyboardShortcut(",")
                }
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let appState = AppState.shared
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var controlsWindow: NSWindow?
    private var visibilityObservation: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        appState.start()
        visibilityObservation = appState.$showMenuBarIcon
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in self?.setMenuBarVisible(visible) }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let isLoginItem = launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
            || launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
        return !appState.showMenuBarIcon && !isLoginItem
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        showControlsWindow()
        appState.checkPermissionsOnOpen()
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showControlsWindow()
        appState.checkPermissionsOnOpen()
        return false
    }

    private func setMenuBarVisible(_ visible: Bool) {
        if visible {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = NSImage(named: "MenuBarIcon")
            item.button?.setAccessibilityLabel("BrightnessControl")
            item.button?.toolTip = "BrightnessControl"
            item.button?.target = self
            item.button?.action = #selector(togglePopover)
            statusItem = item
        } else if let statusItem {
            popover?.close()
            controlsWindow?.close()
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    @objc private func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem?.button else { return }
        if let controlsWindow {
            controlsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = makeControls()
        self.popover = popover
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        appState.endShortcutRecording()
        popover = nil
    }

    func showControlsWindow() {
        popover?.close()
        if controlsWindow == nil {
            let window = NSWindow(contentViewController: makeControls())
            window.styleMask = [.titled, .closable]
            window.title = "BrightnessControl"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            controlsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        controlsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        appState.endShortcutRecording()
        controlsWindow = nil
    }

    private func makeControls() -> NSViewController {
        NSHostingController(rootView: MenuBarView().environmentObject(appState))
    }
}
