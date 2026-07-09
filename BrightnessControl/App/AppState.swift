import AppKit
import Combine

/// Central observable hub: owns the display list, sync mode, settings, and
/// wires hotkeys + display events to brightness changes. Main-thread only.
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published private(set) var displays: [Display] = []
    @Published var globalBrightness: Double = 0.75
    @Published var accessibilityTrusted = false

    @Published var syncEnabled: Bool {
        didSet {
            guard oldValue != syncEnabled else { return }
            settings.syncEnabled = syncEnabled
            if syncEnabled { setAllDisplays(globalBrightness) }
        }
    }
    @Published var fkeysEnabled: Bool {
        didSet {
            guard oldValue != fkeysEnabled else { return }
            settings.fkeysEnabled = fkeysEnabled
            hotkeys.setFunctionKeysEnabled(fkeysEnabled)
        }
    }
    @Published var interceptMediaKeys: Bool {
        didSet {
            guard oldValue != interceptMediaKeys else { return }
            settings.interceptMediaKeys = interceptMediaKeys
            applyMediaKeySetting()
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            guard oldValue != launchAtLogin else { return }
            LoginItem.setEnabled(launchAtLogin)
        }
    }

    private let settings = SettingsStore()
    private let displayManager = DisplayManager()
    private let hotkeys = HotkeyManager()

    private init() {
        syncEnabled = settings.syncEnabled
        fkeysEnabled = settings.fkeysEnabled
        interceptMediaKeys = settings.interceptMediaKeys
        launchAtLogin = LoginItem.isEnabled
    }

    func start() {
        PrivateFrameworks.loadAll()

        displayManager.onDisplaysChanged = { [weak self] reason in self?.refresh(reason) }
        displayManager.start()
        refresh(.initial)

        hotkeys.onStep = { [weak self] delta in self?.step(by: delta) }
        hotkeys.setFunctionKeysEnabled(fkeysEnabled)
        applyMediaKeySetting()

        // The user asked for launch-at-login by default: register once on
        // first run, then respect whatever they toggle afterwards.
        if !settings.didConfigureLoginItem {
            settings.didConfigureLoginItem = true
            LoginItem.setEnabled(true)
            launchAtLogin = LoginItem.isEnabled
        }
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
    }

    /// Called when the popover opens — cheap status re-sync.
    func popoverOpened() {
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
        let registered = LoginItem.isEnabled
        if launchAtLogin != registered { launchAtLogin = registered }
    }

    private var axPollTimer: Timer?

    private func applyMediaKeySetting() {
        if interceptMediaKeys {
            let engaged = hotkeys.setMediaKeyTapEnabled(true)
            // Permission not granted yet: watch for the grant and engage the
            // tap the moment it lands — no retoggle or relaunch needed.
            engaged ? stopAXPolling() : startAXPolling()
        } else {
            hotkeys.setMediaKeyTapEnabled(false)
            stopAXPolling()
        }
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
    }

    private func startAXPolling() {
        guard axPollTimer == nil else { return }
        axPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.interceptMediaKeys else { self.stopAXPolling(); return }
            if HotkeyManager.isAccessibilityTrusted,
               self.hotkeys.setMediaKeyTapEnabled(true, promptIfNeeded: false) {
                self.accessibilityTrusted = true
                self.stopAXPolling()
            }
        }
    }

    private func stopAXPolling() {
        axPollTimer?.invalidate()
        axPollTimer = nil
    }

    // MARK: - Brightness

    func setBrightness(_ value: Double, for display: Display) {
        let clamped = min(max(value, 0), 1)
        display.brightness = clamped
        display.controller.setBrightness(clamped)
        settings.setBrightness(clamped, for: display.prefsId)
    }

    func setAllDisplays(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        globalBrightness = clamped
        for display in displays where display.method != .none {
            setBrightness(clamped, for: display)
        }
    }

    /// F1/F2 handler. Sync mode steps everything; otherwise the display
    /// holding the focused (frontmost) window — e.g. watching YouTube on the
    /// second display targets that display. Cursor position is the fallback.
    func step(by delta: Double) {
        let target = displayForFocusedWindow() ?? displayUnderCursor()
        if syncEnabled {
            setAllDisplays(globalBrightness + delta)
            if let target { BrightnessHUD.shared.show(for: target) }
        } else if let target, target.method != .none {
            stepDisplay(target, by: delta)
            BrightnessHUD.shared.show(for: target)
        }
    }

    /// The display containing (most of) the frontmost app's front window.
    /// Window bounds via CGWindowList need no permission (unlike titles).
    private func displayForFocusedWindow() -> Display? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                          kCGNullWindowID) as? [[String: Any]] else { return nil }
        // Front-to-back order: the first normal-layer window of the
        // frontmost app is its focused window.
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == app.processIdentifier,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as! CFDictionary),
                  rect.width > 50, rect.height > 50 else { continue }
            var best: (display: Display, area: CGFloat)?
            for display in displays {
                let overlap = CGDisplayBounds(display.id).intersection(rect)
                guard !overlap.isNull else { continue }
                let area = overlap.width * overlap.height
                if area > (best?.area ?? 0) { best = (display, area) }
            }
            return best?.display
        }
        return nil
    }

    /// On XDR panels the keys continue past 100% into the boost zone
    /// (and coming down, drain the boost before touching the backlight).
    private func stepDisplay(_ display: Display, by delta: Double) {
        if display.xdr != nil {
            if delta > 0, display.brightness >= 0.999 {
                setXDRBoost(display.xdrBoost + delta, for: display)
                return
            }
            if delta < 0, display.xdrBoost > 0.001 {
                setXDRBoost(display.xdrBoost + delta, for: display)
                return
            }
        }
        setBrightness(display.brightness + delta, for: display)
    }

    func setXDRBoost(_ value: Double, for display: Display) {
        guard let xdr = display.xdr else { return }
        let clamped = min(max(value, 0), 1)
        display.xdrBoost = clamped
        xdr.setBoost(clamped)
        settings.setXDRBoost(clamped, for: display.prefsId)
    }

    private func displayUnderCursor() -> Display? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        guard let id = screen?.displayID else { return displays.first }
        return displays.first { $0.id == id } ?? displays.first
    }

    // MARK: - Display lifecycle

    func refresh(_ reason: RefreshReason) {
        let detected = displayManager.detectDisplays()
        for display in detected {
            wireCallbacks(display)
            if let persisted = settings.brightness(for: display.prefsId) {
                display.brightness = persisted
                if reason == .initial, display.method == .native {
                    // Don't jolt the panel at app launch — adopt what the
                    // hardware currently reports.
                    display.brightness = display.controller.readBrightness() ?? persisted
                } else {
                    // Restore after wake/reconnect (and re-assert gamma,
                    // which the WindowServer resets on reconfiguration).
                    display.controller.setBrightness(persisted)
                }
            } else if let current = display.controller.readBrightness() {
                display.brightness = current
            }
            if display.xdr != nil, let boost = settings.xdrBoost(for: display.prefsId), boost > 0 {
                setXDRBoost(boost, for: display)
            }
        }
        displays = detected
        if let first = displays.first { globalBrightness = first.brightness }
        if syncEnabled, reason != .initial { setAllDisplays(globalBrightness) }
    }

    private func wireCallbacks(_ display: Display) {
        guard let ddc = display.controller as? DDCBrightnessController else { return }
        let prefsId = display.prefsId
        ddc.onInitialValue = { [weak self, weak display] value in
            DispatchQueue.main.async {
                guard let self, let display, self.settings.brightness(for: prefsId) == nil else { return }
                display.brightness = value
            }
        }
        ddc.onDegradeToSoftware = { [weak display] in
            display?.method = .software
        }
    }
}
