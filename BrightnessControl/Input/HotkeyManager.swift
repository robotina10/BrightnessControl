import AppKit
import Carbon.HIToolbox

/// Global F1/F2 brightness hotkeys, two mechanisms:
///
/// 1. Carbon RegisterEventHotKey on plain F1/F2 — needs NO permissions, but
///    only fires when the keys actually produce F-key events ("Use F1, F2…
///    as standard function keys" enabled, Fn held, or third-party keyboards).
/// 2. Opt-in CGEventTap on NX_SYSDEFINED media-key events — intercepts the
///    native brightness keys Apple keyboards send by default. Requires the
///    Accessibility permission; the app works fully without it.
final class HotkeyManager {
    /// Invoked on the main queue with ±step.
    var onStep: ((Double) -> Void)?
    static let step = 1.0 / 16.0 // Apple's brightness-key granularity

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var carbonHandler: EventHandlerRef?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    // MARK: - Plain F1/F2 (Carbon, no permissions)

    func setFunctionKeysEnabled(_ enabled: Bool) {
        if enabled { registerFunctionKeys() } else { unregisterFunctionKeys() }
    }

    private func registerFunctionKeys() {
        guard hotKeyRefs.isEmpty else { return }
        if carbonHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                     eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData in
                guard let event, let userData else { return noErr }
                var hotKeyID = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                  EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let delta = hotKeyID.id == 1 ? HotkeyManager.step : -HotkeyManager.step
                DispatchQueue.main.async { manager.onStep?(delta) }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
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
        var trusted = AXIsProcessTrusted()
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
    }

    fileprivate func reenableTap() {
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
    let isKeyDown = ((event.data1 & 0x0000_FF00) >> 8) == 0x0A
    guard keyCode == 2 || keyCode == 3 else {
        return Unmanaged.passUnretained(cgEvent)
    }
    if isKeyDown {
        let delta = keyCode == 2 ? HotkeyManager.step : -HotkeyManager.step
        DispatchQueue.main.async { manager.onStep?(delta) }
    }
    return nil // swallow so macOS doesn't also act on the key
}
