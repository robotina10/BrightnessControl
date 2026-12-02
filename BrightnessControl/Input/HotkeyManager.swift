import AppKit
import Carbon.HIToolbox
import QuartzCore

/// Global F1/F2 brightness hotkeys, two mechanisms:
///
/// 1. Carbon RegisterEventHotKey on plain F1/F2 — needs NO permissions, but
///    only fires when the keys actually produce F-key events ("Use F1, F2…
///    as standard function keys" enabled, Fn held, or third-party keyboards).
/// 2. Opt-in CGEventTap on NX_SYSDEFINED media-key events — intercepts the
///    native brightness keys Apple keyboards send by default. Requires the
///    Accessibility permission; the app works fully without it.
final class HotkeyManager {
    /// Invoked on the main queue with ±step. `isRepeat` is true when the event
    /// comes from holding the key down rather than a fresh press, which lets
    /// callers stop a held ramp at a boundary (see `AppState.stepDisplay`).
    var onStep: ((Double, Bool) -> Void)?
    static let step = 1.0 / 16.0 // Apple's brightness-key granularity

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var carbonHandler: EventHandlerRef?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    /// Currently-held key per mechanism, so auto-repeat can be told apart from
    /// a new press. Tracked separately: the two ID spaces overlap.
    private var heldHotKey: UInt32?
    private var heldMediaKey: Int?
    private var lastHotKeyPress: CFTimeInterval = 0
    /// The tap is retried on a timer; log the refusal once, not every retry.
    private var didLogTapFailure = false
    /// Presses closer together than this are auto-repeat, not retaps.
    private static let repeatWindow: CFTimeInterval = 0.6

    static var isAccessibilityTrusted: Bool { AccessibilityPermission.isGranted }

    /// True once the media-key tap is actually installed — the only proof the
    /// permission works, as opposed to being recorded somewhere.
    var isMediaKeyTapActive: Bool { tap != nil }

    // MARK: - Plain F1/F2 (Carbon, no permissions)

    func setFunctionKeysEnabled(_ enabled: Bool) {
        if enabled { registerFunctionKeys() } else { unregisterFunctionKeys() }
    }

    private func registerFunctionKeys() {
        guard hotKeyRefs.isEmpty else { return }
        if carbonHandler == nil {
            // Released events are needed only to know when the key comes back
            // up — a press seen while the same key is still down is a repeat.
            var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                       eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                       eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData in
                guard let event, let userData else { return noErr }
                var hotKeyID = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                  EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                guard GetEventKind(event) == UInt32(kEventHotKeyPressed) else {
                    manager.hotKeyReleased(hotKeyID.id)
                    return noErr
                }
                let isRepeat = manager.hotKeyPressed(hotKeyID.id)
                let delta = hotKeyID.id == 1 ? HotkeyManager.step : -HotkeyManager.step
                DispatchQueue.main.async { manager.onStep?(delta, isRepeat) }
                return noErr
            }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
        }
        register(keyCode: UInt32(kVK_F2), hotKeyID: 1) // F2 = up
        register(keyCode: UInt32(kVK_F1), hotKeyID: 2) // F1 = down
    }

    private func register(keyCode: UInt32, hotKeyID: UInt32) {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x42524354 /* 'BRCT' */, id: hotKeyID)
        let status = RegisterEventHotKey(keyCode, 0, id, GetEventDispatcherTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        } else {
            NSLog("HotkeyManager: RegisterEventHotKey(keyCode \(keyCode)) failed: \(status)")
        }
    }

    private func unregisterFunctionKeys() {
        hotKeyRefs.forEach { UnregisterEventHotKey($0) }
        hotKeyRefs.removeAll()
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
