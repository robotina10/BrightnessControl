import AppKit
import Carbon.HIToolbox
import QuartzCore

struct BrightnessShortcut: Codable {
    let keyCode: UInt32
    let modifiers: UInt32
    let label: String

    init(keyCode: UInt32, modifiers: UInt32 = 0, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        let modifiers: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
            (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
        ]
        let active = modifiers.filter { flags.contains($0.0) }
        let value = event.charactersIgnoringModifiers ?? ""
        let functionKey = value.unicodeScalars.first.flatMap { scalar -> String? in
            guard (NSF1FunctionKey...NSF20FunctionKey).contains(Int(scalar.value)) else { return nil }
            return "F\(Int(scalar.value) - NSF1FunctionKey + 1)"
        }
        // A global shortcut must not take over ordinary typing or navigation.
        guard functionKey != nil || !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        let keyName = functionKey ?? Self.specialKeyNames[Int(event.keyCode)] ?? value.uppercased()
        guard !keyName.isEmpty, keyName.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        self.init(keyCode: UInt32(event.keyCode),
                  modifiers: active.reduce(0) { $0 | UInt32($1.1) },
                  label: active.map { $0.2 }.joined() + keyName)
    }

    func matches(_ other: Self) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }

    private static let specialKeyNames = [
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Space: "Space", kVK_Tab: "Tab", kVK_Return: "Return", kVK_Escape: "Esc",
        kVK_Delete: "Delete", kVK_ForwardDelete: "Forward Delete", kVK_Home: "Home",
        kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
        kVK_ANSI_KeypadEnter: "Enter"
    ]
}

struct BrightnessShortcuts: Codable {
    var decrease: BrightnessShortcut
    var increase: BrightnessShortcut

    var hasDuplicate: Bool { decrease.matches(increase) }

    static let defaults = Self(decrease: .init(keyCode: UInt32(kVK_F1), label: "F1"),
                               increase: .init(keyCode: UInt32(kVK_F2), label: "F2"))
}

/// Global shortcuts use Carbon without permissions. Opt-in interception of
/// native brightness media keys uses an Accessibility event tap.
final class HotkeyManager {
    /// Invoked on the main queue with ±step. A repeat lets the caller stop
    /// a held ramp at the normal brightness limit (see AppState.stepDisplay).
    var onStep: ((Double, Bool) -> Void)?
    static let step = 1.0 / 16.0

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var registeredShortcuts: BrightnessShortcuts?
    private var carbonHandler: EventHandlerRef?
    var isRecordingShortcut = false {
        didSet { heldMediaKey = nil }
    }
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var heldHotKey: UInt32?
    private var heldMediaKey: Int?
    private var lastHotKeyPress: CFTimeInterval = 0
    /// The tap is retried on a timer; log the refusal once, not every retry.
    private var didLogTapFailure = false
    /// Presses closer together than this are auto-repeat, not retaps.
    private static let repeatWindow: CFTimeInterval = 0.6
    private static let signature: OSType = 0x42524354 // 'BRCT'

    static var isAccessibilityTrusted: Bool { AccessibilityPermission.isGranted }
    var isMediaKeyTapActive: Bool { tap != nil }

    // MARK: - Configured shortcuts (Carbon, no permissions)

    /// Applies both directions together. On failure, returns the unavailable key.
    func setShortcuts(_ shortcuts: BrightnessShortcuts?) -> BrightnessShortcut? {
        if let shortcuts, let registeredShortcuts,
           shortcuts.decrease.matches(registeredShortcuts.decrease),
           shortcuts.increase.matches(registeredShortcuts.increase) { return nil }

        unregisterShortcuts()
        guard let shortcuts else { return nil }
        guard installCarbonHandler(), register(shortcuts.increase, hotKeyID: 1) else { return shortcuts.increase }
        guard register(shortcuts.decrease, hotKeyID: 2) else {
            unregisterShortcuts()
            return shortcuts.decrease
        }
        registeredShortcuts = shortcuts
        return nil
    }

    private func installCarbonHandler() -> Bool {
        if carbonHandler != nil { return true }
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            guard GetEventKind(event) == UInt32(kEventHotKeyPressed) else {
                manager.hotKeyReleased(id.id)
                return noErr
            }
            let isRepeat = manager.hotKeyPressed(id.id)
            let delta = id.id == 1 ? HotkeyManager.step : -HotkeyManager.step
            DispatchQueue.main.async {
                guard !manager.isRecordingShortcut, manager.registeredShortcuts != nil else { return }
                manager.onStep?(delta, isRepeat)
            }
            return noErr
        }, specs.count, &specs, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
        return status == noErr
    }

    private func register(_ shortcut: BrightnessShortcut, hotKeyID: UInt32) -> Bool {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: hotKeyID)
        let isDefault = shortcut.matches(BrightnessShortcuts.defaults.decrease)
            || shortcut.matches(BrightnessShortcuts.defaults.increase)
        let options = isDefault ? kEventHotKeyNoOptions : kEventHotKeyExclusive
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id,
                                         GetEventDispatcherTarget(), OptionBits(options), &ref)
        guard status == noErr, let ref else { return false }
        hotKeyRefs.append(ref)
        return true
    }

    private func unregisterShortcuts() {
        hotKeyRefs.forEach { UnregisterEventHotKey($0) }
        hotKeyRefs.removeAll()
        registeredShortcuts = nil
        heldHotKey = nil
    }

    // MARK: - Press vs. repeat bookkeeping

    /// Records the press and reports whether it came from holding the key.
    /// Carbon hot keys don't guarantee a released event for every press, so a
    /// held key also has to look like one: repeats arrive far faster than a
    /// person can retap.
    fileprivate func hotKeyPressed(_ id: UInt32) -> Bool {
        let now = CACurrentMediaTime()
        defer {
            heldHotKey = id
            lastHotKeyPress = now
        }
        return heldHotKey == id && now - lastHotKeyPress < Self.repeatWindow
    }

    fileprivate func hotKeyReleased(_ id: UInt32) {
        if heldHotKey == id { heldHotKey = nil }
    }

    fileprivate func mediaKeyPressed(_ keyCode: Int) -> Bool {
        defer { heldMediaKey = keyCode }
        return heldMediaKey == keyCode
    }

    fileprivate func mediaKeyReleased(_ keyCode: Int) {
        if heldMediaKey == keyCode { heldMediaKey = nil }
    }

    // MARK: - Native brightness keys (event tap, Accessibility)

    /// Returns false when Accessibility isn't granted yet. `promptIfNeeded`
    /// shows the system permission dialog — pass false when polling for a
    /// grant so the user isn't re-prompted every few seconds.
    @discardableResult
    func setMediaKeyTapEnabled(_ enabled: Bool, promptIfNeeded: Bool = true) -> Bool {
        if !enabled {
            stopTap()
            return true
        }
        guard tap == nil else { return true }
        var trusted = AccessibilityPermission.isGranted
        if !trusted, promptIfNeeded {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            trusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        }
        guard trusted else { return false }

        let mask: CGEventMask = 1 << 14 // NX_SYSDEFINED
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: mediaKeyTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            // Trusted by TCC yet refused the tap: the record is stale (a new
            // build has a new signature). Worth saying out loud — it looks
            // like a granted permission that silently does nothing.
            if !didLogTapFailure {
                didLogTapFailure = true
                NSLog("HotkeyManager: CGEvent.tapCreate refused while AXIsProcessTrusted=\(AXIsProcessTrusted())")
            }
            return false
        }
        self.tap = tap
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func stopTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
        heldMediaKey = nil
    }

    fileprivate func reenableTap() {
        // A disabled tap may have missed the key-up; don't leave a key stuck
        // "held" or the next press would count as a repeat.
        heldMediaKey = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }
}

/// NX_SYSDEFINED subtype 8 carries media keys; data1 packs key code and state.
/// Brightness up/down are key codes 2/3 (NX_KEYTYPE_BRIGHTNESS_UP/DOWN).
private let mediaKeyTapCallback: CGEventTapCallBack = { _, type, cgEvent, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(cgEvent) }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        manager.reenableTap()
        return Unmanaged.passUnretained(cgEvent)
    }
    guard type.rawValue == 14, // NX_SYSDEFINED
          let event = NSEvent(cgEvent: cgEvent),
          event.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(cgEvent)
    }
    let keyCode = Int((event.data1 & 0xFFFF_0000) >> 16)
    let keyFlags = event.data1 & 0x0000_FFFF
    let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
    guard keyCode == 2 || keyCode == 3 else {
        return Unmanaged.passUnretained(cgEvent)
    }
    if manager.isRecordingShortcut { return nil }
    if isKeyDown {
        // Bit 0 is the auto-repeat flag, but not every keyboard driver sets
        // it — a key down with no intervening key up is a repeat as well.
        let stillHeld = manager.mediaKeyPressed(keyCode)
        let isRepeat = (keyFlags & 0x1) != 0 || stillHeld
        let delta = keyCode == 2 ? HotkeyManager.step : -HotkeyManager.step
        DispatchQueue.main.async { manager.onStep?(delta, isRepeat) }
    } else {
        manager.mediaKeyReleased(keyCode)
    }
    return nil // swallow so macOS doesn't also act on the key
}
