import AppKit

/// How a display's brightness is being controlled.
enum ControlMethod {
    case native      // DisplayServices (built-in panel, Apple external displays)
    case ddc         // DDC/CI over I2C (third-party external monitors)
    case software    // gamma-table dimming fallback (not real backlight control)
    case none        // display detected but not controllable

    var label: String {
        switch self {
        case .native: return "Hardware"
        case .ddc: return "DDC"
        case .software: return "Software dimming"
        case .none: return "Unavailable"
        }
    }
}

/// One connected physical display and its resolved brightness controller.
final class Display: ObservableObject, Identifiable {
    let id: CGDirectDisplayID
    let name: String
    /// Stable identity across reconnects/reboots (CGDirectDisplayID is not stable).
    let prefsId: String
    let isBuiltin: Bool
    let controller: BrightnessController
    /// Non-nil when this is an XDR-capable built-in panel (miniLED MacBook
    /// Pro) that can be boosted past its SDR cap toward 1600 nits.
    let xdr: XDRBoostController?

    @Published var method: ControlMethod
    @Published var brightness: Double = 0.75
    /// XDR boost fraction, 0 (off) ... 1 (full headroom). Separate from
    /// `brightness` so the boost zone is explicit, not accidental.
    @Published var xdrBoost: Double = 0

    init(id: CGDirectDisplayID, name: String, prefsId: String, isBuiltin: Bool,
         controller: BrightnessController, xdr: XDRBoostController? = nil) {
        self.id = id
        self.name = name
        self.prefsId = prefsId
        self.isBuiltin = isBuiltin
        self.controller = controller
        self.xdr = xdr
        self.method = controller.method
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
