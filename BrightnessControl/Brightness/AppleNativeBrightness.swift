import CoreGraphics
import Foundation

/// Real hardware brightness via the private DisplayServices.framework.
/// Covers built-in panels and Apple external displays (Studio Display,
/// Pro Display XDR, LG UltraFine).
final class AppleNativeBrightness: BrightnessController {
    let method: ControlMethod = .native
    private let displayID: CGDirectDisplayID

    /// A display is "Apple-native" iff DisplayServices can read a brightness
    /// for it — the same probe MonitorControl uses.
    static func canControl(_ id: CGDirectDisplayID) -> Bool {
        guard PrivateFrameworks.hasDisplayServices else { return false }
        var value: Float = -1
        return DisplayServicesGetBrightness(id, &value) == 0 && value >= 0
    }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    func readBrightness() -> Double? {
        var value: Float = 0
        guard DisplayServicesGetBrightness(displayID, &value) == 0 else { return nil }
        return Double(value)
    }

    @discardableResult
    func setBrightness(_ value: Double) -> Bool {
        let clamped = Float(min(max(value, 0), 1))
        guard DisplayServicesSetBrightness(displayID, clamped) == 0 else { return false }
        if PrivateFrameworks.hasBrightnessChangedNotify {
            DisplayServicesBrightnessChanged(displayID, Double(clamped))
        }
        return true
    }
}
