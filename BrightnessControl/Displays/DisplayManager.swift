import AppKit
import CoreGraphics

enum RefreshReason {
    case initial, reconfigure, wake, manual
}

/// Enumerates displays, watches for connect/disconnect and sleep/wake,
/// and builds Display models with resolved brightness controllers.
final class DisplayManager {
    /// Called on the main queue after the debounce when the display set may
    /// have changed.
    var onDisplaysChanged: ((RefreshReason) -> Void)?
    private var debounce: DispatchWorkItem?

    func start() {
        // Fires several times per change (begin/end, per display) — debounced.
        CGDisplayRegisterReconfigurationCallback({ _, _, userInfo in
            guard let userInfo else { return }
            let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
            manager.scheduleRefresh(.reconfigure, delay: 1.0)
        }, Unmanaged.passUnretained(self).toOpaque())

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Displays take a moment to come back after wake (MonitorControl
                // uses the same 3 s delay before touching them).
                self?.scheduleRefresh(.wake, delay: 3.0)
            }
        }
    }

    private func scheduleRefresh(_ reason: RefreshReason, delay: TimeInterval) {
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.onDisplaysChanged?(reason) }
        debounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func detectDisplays() -> [Display] {
        // Clean gamma slate: ensures GammaTable.capture sees default tables
        // and clears stale dimming from before a reconfigure.
        CGDisplayRestoreColorSyncSettings()

        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        // Skip the secondary members of mirror sets — they follow the primary.
        let active = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == 0 }

        let externalIDs = active.filter { !AppleNativeBrightness.canControl($0) }
        let ddcMatches = DisplayMatching.matchExternalDisplays(Array(externalIDs))

        var displays: [Display] = []
        var nameCounts: [String: Int] = [:]
        for id in active {
            let screen = NSScreen.screens.first { $0.displayID == id }
            var name = screen?.localizedName ?? "Display"
            let seen = (nameCounts[name] ?? 0) + 1
            nameCounts[name] = seen
            if seen > 1 { name += " (\(seen))" }

            let controller = ControllerResolver.resolve(id: id, ddc: ddcMatches[id])
            let xdr = XDRBoostController.isSupported(id) ? XDRBoostController(displayID: id) : nil
            displays.append(Display(id: id,
                                    name: name,
                                    prefsId: Self.prefsId(for: id, name: name),
                                    isBuiltin: CGDisplayIsBuiltin(id) != 0,
                                    controller: controller,
                                    xdr: xdr))
        }
        return displays
    }

    /// Stable persistence key. CGDirectDisplayID changes across reboots, so
    /// identity comes from EDID-derived numbers (MonitorControl's scheme).
    /// Serial is often 0 — the name (with duplicate suffix) disambiguates.
    private static func prefsId(for id: CGDirectDisplayID, name: String) -> String {
        let compactName = name.filter { !$0.isWhitespace }
        return "\(compactName)-\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }
}
