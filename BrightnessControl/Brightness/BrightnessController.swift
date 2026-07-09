import CoreGraphics

/// Abstraction over the three ways this app can change a display's brightness.
/// Implementations must be safe to call with any value in 0.0...1.0 and must
/// never crash on failure — they return false and the UI degrades.
protocol BrightnessController: AnyObject {
    var method: ControlMethod { get }
    /// Current brightness if the underlying mechanism can report it.
    func readBrightness() -> Double?
    @discardableResult
    func setBrightness(_ value: Double) -> Bool
}

enum ControllerResolver {
    /// Picks the best available control path for a display:
    /// real hardware (DisplayServices) → DDC/CI → software gamma dimming.
    static func resolve(id: CGDirectDisplayID, ddc: MatchedService?) -> BrightnessController {
        if PrivateFrameworks.hasDisplayServices, AppleNativeBrightness.canControl(id) {
            return AppleNativeBrightness(displayID: id)
        }
        if PrivateFrameworks.hasIOAVService, let ddc {
            // HDMI-downstream links get a DDC attempt too — the controller's
            // startup probe decides whether the port actually passes I2C.
            return DDCBrightnessController(displayID: id, service: ddc.service,
                                           hdmiDownstream: ddc.discouraged)
        }
        return GammaDimmingController(displayID: id)
    }
}
