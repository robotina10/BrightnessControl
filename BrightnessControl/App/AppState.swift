import AppKit
import ApplicationServices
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
            applyBrightnessShortcuts()
        }
    }
    @Published private(set) var brightnessShortcuts: BrightnessShortcuts
    @Published private(set) var shortcutRegistrationError: String?
    @Published var showMenuBarIcon: Bool {
        didSet { settings.showMenuBarIcon = showMenuBarIcon }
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
    private let session = SessionMonitor()

    private init() {
        syncEnabled = settings.syncEnabled
        fkeysEnabled = settings.fkeysEnabled
        brightnessShortcuts = settings.brightnessShortcuts
        showMenuBarIcon = settings.showMenuBarIcon
        interceptMediaKeys = settings.interceptMediaKeys
        launchAtLogin = LoginItem.isEnabled
    }

    func start() {
        PrivateFrameworks.loadAll()

        displayManager.onDisplaysChanged = { [weak self] reason in self?.refresh(reason) }
        displayManager.start()
        refresh(.initial)

        hotkeys.onStep = { [weak self] delta, isRepeat in self?.step(by: delta, isRepeat: isRepeat) }
        applyBrightnessShortcuts()
        // Only offer permission at launch if media-key interception was enabled.
        applyMediaKeySetting(promptIfNeeded: false)

        session.onLockedChanged = { [weak self] locked in
            locked ? self?.suspendXDRBoost() : self?.restoreXDRBoost()
        }
        session.start()
        if SessionMonitor.isLocked { suspendXDRBoost() }

        // The user asked for launch-at-login by default: register once on
        // first run, then respect whatever they toggle afterwards.
        if !settings.didConfigureLoginItem {
            settings.didConfigureLoginItem = true
            LoginItem.setEnabled(true)
            launchAtLogin = LoginItem.isEnabled
        }
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
        if showMenuBarIcon { checkPermissionsOnOpen() }
    }

    /// Re-sync settings backed by macOS when the controls open.
    func controlsOpened() {
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
        let registered = LoginItem.isEnabled
        if launchAtLogin != registered { launchAtLogin = registered }
    }

    /// Remind users who enabled media-key interception if it needs permission.
    func checkPermissionsOnOpen() {
        guard interceptMediaKeys else { return }
        accessibilityTrusted = AccessibilityPermission.isUsable
        // A permission that is on record but doesn't work counts as missing:
        // a stale entry grants on paper and still refuses the event tap.
        guard !permissionIsWorking, !isShowingPermissionAlert else { return }
        isShowingPermissionAlert = true
        // Don't take the first "no" for an answer, and don't run a modal panel
        // inside the launch/reopen callback.
        AccessibilityPermission.confirmMissing(isSatisfied: { [weak self] in
            self?.permissionIsWorking ?? true
        }) { [weak self] missing in
            guard let self else { return }
            defer { self.isShowingPermissionAlert = false }
            guard missing, self.interceptMediaKeys else {
                self.accessibilityTrusted = AccessibilityPermission.isUsable
                return
            }
            self.showAccessibilityAlert()
        }
    }

    private var isShowingPermissionAlert = false

    private func showAccessibilityAlert() {
        // The app has no Dock icon, so it has to pull itself forward or the
        // alert opens behind whatever the user is looking at.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "BrightnessControl needs Accessibility permission"
        alert.informativeText = """
        It lets the app receive the brightness keys and aim them at the display holding your focused window.

        Already switched on in the list? Then the entry is stale — this build is signed differently from the one you granted, and macOS matches the signature, not the name. Switch it off and on again (or remove it with “−” and add it back) and this window will close by itself.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")

        // Watch while the dialog is up: granting should make it go away by
        // itself rather than keep insisting on a permission that just landed.
        // A modal session only runs timers scheduled in the common modes.
        let watcher = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard self?.permissionIsWorking == true else { return }
            NSApp.abortModal()
        }
        RunLoop.main.add(watcher, forMode: .common)
        let response = alert.runModal()
        watcher.invalidate()
        alert.window.orderOut(nil)

        accessibilityTrusted = AccessibilityPermission.isGranted
        guard response == .alertFirstButtonReturn else { return }
        requestAccessibilityPermission()
    }

    /// Accessibility is optional for media keys but also what lets the hotkeys
    /// find the truly focused window instead of guessing at the frontmost one.
    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        accessibilityTrusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        startAXPolling()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private var axPollTimer: Timer?

    /// Media keys are wanted but the tap isn't installed — the state a stale
    /// permission record leaves the app in.
    private var isMediaKeyTapPending: Bool { interceptMediaKeys && !hotkeys.isMediaKeyTapActive }

    /// Everything the permission is needed for is actually working.
    private var permissionIsWorking: Bool { AccessibilityPermission.isUsable && !isMediaKeyTapPending }

    private func applyMediaKeySetting(promptIfNeeded: Bool = true) {
        if interceptMediaKeys {
            let engaged = hotkeys.setMediaKeyTapEnabled(true, promptIfNeeded: promptIfNeeded)
            // Permission not granted yet: watch for the grant and engage the
            // tap the moment it lands — no retoggle or relaunch needed.
            engaged ? stopAXPolling() : startAXPolling()
        } else {
            hotkeys.setMediaKeyTapEnabled(false)
            stopAXPolling()
        }
        accessibilityTrusted = HotkeyManager.isAccessibilityTrusted
    }

    /// Polls until the permission is both granted and actually working, then
    /// engages what depends on it. A healthy app never runs this timer.
    private func startAXPolling() {
        guard axPollTimer == nil, !AccessibilityPermission.isGranted || isMediaKeyTapPending else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let usable = AccessibilityPermission.isUsable
            if usable { self.accessibilityTrusted = true }
            // Being trusted isn't enough to stop: a stale record can be
            // trusted and still refuse the tap, so wait for the tap itself.
            if self.isMediaKeyTapPending {
                guard usable else { return }
                self.hotkeys.setMediaKeyTapEnabled(true, promptIfNeeded: false)
                if !self.isMediaKeyTapPending { self.stopAXPolling() }
            } else if usable {
                self.stopAXPolling()
            }
        }
        // Common modes, so the grant is still noticed while a menu is tracking
        // or a modal panel is up — the default mode stops firing in both.
        RunLoop.main.add(timer, forMode: .common)
        axPollTimer = timer
    }

    private func stopAXPolling() {
        axPollTimer?.invalidate()
        axPollTimer = nil
    }

    // MARK: - Keyboard shortcuts

    func beginShortcutRecording() {
        hotkeys.isRecordingShortcut = true
        _ = hotkeys.setShortcuts(nil)
    }

    func endShortcutRecording() {
        guard hotkeys.isRecordingShortcut else { return }
        hotkeys.isRecordingShortcut = false
        applyBrightnessShortcuts()
    }

    func saveBrightnessShortcuts(_ shortcuts: BrightnessShortcuts) -> String? {
        guard !shortcuts.hasDuplicate else { return "Choose a different shortcut for each direction." }
        if let unavailable = hotkeys.setShortcuts(shortcuts) {
            applyBrightnessShortcuts()
            return shortcutUnavailableMessage(unavailable)
        }
        brightnessShortcuts = shortcuts
        settings.brightnessShortcuts = shortcuts
        applyBrightnessShortcuts()
        return nil
    }

    private func applyBrightnessShortcuts() {
        let shortcuts = fkeysEnabled && !hotkeys.isRecordingShortcut ? brightnessShortcuts : nil
        shortcutRegistrationError = hotkeys.setShortcuts(shortcuts).map(shortcutUnavailableMessage)
    }

    private func shortcutUnavailableMessage(_ shortcut: BrightnessShortcut) -> String {
        "\(shortcut.label) is unavailable. Choose a different shortcut."
    }

    // MARK: - Brightness

    func setBrightness(_ value: Double, for display: Display) {
        let clamped = min(max(value, 0), 1)
        display.brightness = clamped
        display.controller.setBrightness(clamped)
        if let xdr = display.xdr {
            xdr.setPrepared(clamped >= 0.999 && !SessionMonitor.isLocked)
        }
        settings.setBrightness(clamped, for: display.prefsId)
    }

    func setAllDisplays(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        globalBrightness = clamped
        for display in displays where display.method != .none {
            setBrightness(clamped, for: display)
        }
    }

    /// Brightness-key handler. Sync mode steps everything; otherwise only the display
    /// the user is working on — see `activeDisplay()`.
    func step(by delta: Double, isRepeat: Bool = false) {
        let target = activeDisplay()
        // Auto-repeat comes in far faster than anyone retaps a key. The flag
        // from HotkeyManager is the primary signal; this interval is the net
        // for keyboards whose repeats arrive as plain key-down events.
        let now = CACurrentMediaTime()
        let held = isRepeat || (now - lastStepTime) < Self.retapInterval
        lastStepTime = now

        if syncEnabled {
            setAllDisplays(globalBrightness + delta)
            if let target { BrightnessHUD.shared.show(for: target) }
        } else if let target, target.method != .none {
            stepDisplay(target, by: delta, isHeld: held)
            BrightnessHUD.shared.show(for: target)
        }
    }

    private var lastStepTime: CFTimeInterval = 0
    /// Below this gap between key events, the key is being held, not retapped.
    private static let retapInterval: CFTimeInterval = 0.2

    /// The display the user is working on, most reliable source first:
    /// the focused window via Accessibility, then the frontmost app's front
    /// window via CGWindowList (no permission), then the pointer.
    private func activeDisplay() -> Display? {
        displayForAXFocusedWindow() ?? displayForFrontmostWindow() ?? displayUnderCursor()
    }

    /// The frontmost app, unless that's us (the popover or HUD being front
    /// must not retarget the keys).
    private var frontmostOtherApp: NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return app
    }

    /// Accessibility knows which window actually holds keyboard focus. With
    /// "Displays have separate Spaces" the CGWindowList z-order interleaves
    /// windows across displays, so the frontmost-window guess below can land
    /// on the wrong screen; this doesn't.
    private func displayForAXFocusedWindow() -> Display? {
        guard HotkeyManager.isAccessibilityTrusted, let app = frontmostOtherApp else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        // These are synchronous IPC calls on the main thread during a key
        // press: cap the wait so a hung app can't stall the hotkey.
        AXUIElementSetMessagingTimeout(axApp, 0.15)

        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString,
                                            &windowValue) == .success,
              let windowValue, CFGetTypeID(windowValue) == AXUIElementGetTypeID() else { return nil }
        let window = windowValue as! AXUIElement

        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString,
                                            &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString,
                                            &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        // AX frames use the same top-left global space as CGDisplayBounds.
        return display(holdingMostOf: CGRect(origin: origin, size: size))
    }

    /// The display containing (most of) the frontmost app's front window.
    /// Window bounds via CGWindowList need no permission (unlike titles).
    private func displayForFrontmostWindow() -> Display? {
        guard let app = frontmostOtherApp,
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
            return display(holdingMostOf: rect)
        }
        return nil
    }

    /// The managed display covering the largest part of a window frame.
    private func display(holdingMostOf rect: CGRect) -> Display? {
        var best: (display: Display, area: CGFloat)?
        for display in displays {
            let overlap = CGDisplayBounds(display.id).intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (display, area) }
        }
        return best?.display
    }

    /// On XDR panels the keys continue past 100% into the boost zone
    /// (and coming down, drain the boost before touching the backlight).
    private func stepDisplay(_ display: Display, by delta: Double, isHeld: Bool) {
        if display.xdr != nil {
            if delta > 0, display.brightness >= 0.999 {
                // Nothing above 100% while the session is hidden: the boost
                // would keep heating the panel with no HUD or slider in sight.
                if SessionMonitor.isLocked { return }
                // Entering the boost zone runs the panel hot, so it has to be
                // deliberate: a held key ramps up to 100% and stops there.
                // Releasing and pressing again crosses into the boost.
                if isHeld, display.xdrBoost <= 0.001 { return }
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
        guard let xdr = display.xdr, !SessionMonitor.isLocked else { return }
        let clamped = min(max(value, 0), 1)
        display.xdrBoost = clamped
        xdr.setBoost(clamped)
        settings.setXDRBoost(clamped, for: display.prefsId)
    }

    /// Screen locked / switched away: drop every panel back to its 100% cap.
    /// The stored value is deliberately left alone so unlocking restores it.
    private func suspendXDRBoost() {
        for display in displays where display.xdr != nil {
            display.xdrBoost = 0
            display.xdr?.suspend()
        }
    }

    /// Only the unlock transition calls this, so it trusts that signal rather
    /// than re-querying a session dictionary that can still read "locked" for
    /// a moment after the notification.
    private func restoreXDRBoost() {
        for display in displays {
            guard let xdr = display.xdr else { continue }
            xdr.setPrepared(display.brightness >= 0.999)
            guard let saved = settings.xdrBoost(for: display.prefsId), saved > 0.001 else { continue }
            display.xdrBoost = saved
            xdr.setBoost(saved)
        }
    }

    private func displayUnderCursor() -> Display? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
           let display = displays.first(where: { $0.id == screen.displayID }) {
            return display
        }
        // Last resort: the main display, never just whatever was enumerated
        // first — that could be the external the user isn't looking at.
        return displays.first { $0.id == CGMainDisplayID() } ?? displays.first
    }

    // MARK: - Display lifecycle

    func refresh(_ reason: RefreshReason) {
        let detected = displayManager.detectDisplays()
        let isLocked = SessionMonitor.isLocked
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
            if !isLocked { display.xdr?.setPrepared(display.brightness >= 0.999) }
            // A reconfigure while locked (lid, monitor unplug) must not bring
            // the boost back — unlocking does that.
            if display.xdr != nil, !isLocked,
               let boost = settings.xdrBoost(for: display.prefsId), boost > 0 {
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
