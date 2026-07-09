import CoreGraphics
import Foundation

/// Software dimming fallback: scales the display's calibrated gamma tables.
/// This does NOT change the backlight — it only darkens rendered pixels —
/// so the UI must clearly label it as "Software dimming".
struct GammaTable {
    let red: [CGGammaValue]
    let green: [CGGammaValue]
    let blue: [CGGammaValue]

    /// Captures the display's current (assumed default) transfer tables.
    /// Call only after CGDisplayRestoreColorSyncSettings() so we don't
    /// capture an already-dimmed table.
    static func capture(_ id: CGDirectDisplayID) -> GammaTable? {
        let capacity = 256
        var r = [CGGammaValue](repeating: 0, count: capacity)
        var g = [CGGammaValue](repeating: 0, count: capacity)
        var b = [CGGammaValue](repeating: 0, count: capacity)
        var used: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, UInt32(capacity), &r, &g, &b, &used) == .success,
              used > 0 else { return nil }
        let n = Int(used)
        return GammaTable(red: Array(r.prefix(n)), green: Array(g.prefix(n)), blue: Array(b.prefix(n)))
    }
}

final class GammaDimmingController: BrightnessController {
    private let displayID: CGDirectDisplayID
    private let defaultTable: GammaTable?
    /// Never dim to full black — the screen must stay readable.
    private static let minimumFactor = 0.15

    var method: ControlMethod { defaultTable == nil ? .none : .software }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        self.defaultTable = GammaTable.capture(displayID)
    }

    func readBrightness() -> Double? { nil }

    @discardableResult
    func setBrightness(_ value: Double) -> Bool {
        guard let table = defaultTable else { return false }
        let clamped = min(max(value, 0), 1)
        let factor = CGGammaValue(Self.minimumFactor + (1 - Self.minimumFactor) * clamped)
        var r = table.red.map { $0 * factor }
        var g = table.green.map { $0 * factor }
        var b = table.blue.map { $0 * factor }
        return CGSetDisplayTransferByTable(displayID, UInt32(r.count), &r, &g, &b) == .success
    }
}
