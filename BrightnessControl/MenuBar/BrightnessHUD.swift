import AppKit
import SwiftUI

/// Custom on-screen brightness bezel, shown on the target display when a shortcut
/// or intercepted media key changes brightness. macOS's native bezel never
/// appears when a third-party app handles the keys — and it couldn't show
/// the XDR boost zone anyway — so we draw our own. Non-activating and
/// click-through: it never steals focus from the user's window.
final class BrightnessHUD {
    static let shared = BrightnessHUD()
    private var panel: NSPanel?
    private var hideTimer: Timer?
    private let model = HUDModel()
    private static let size = NSSize(width: 300, height: 64)

    func show(for display: Display) {
        model.name = display.name
        model.brightness = display.brightness
        model.boost = display.xdrBoost
        model.isXDR = display.xdr != nil
        model.isSoftware = display.method == .software

        guard let screen = NSScreen.screens.first(where: { $0.displayID == display.id }) else { return }
        if panel == nil { buildPanel() }
        guard let panel else { return }
        // Bottom-center of the target display, like the system bezel.
        let origin = NSPoint(x: screen.frame.midX - Self.size.width / 2,
                             y: screen.frame.minY + 120)
        panel.setFrameOrigin(origin)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideTimer?.invalidate()
        let timer = Timer(timeInterval: 1.4, repeats: false) { [weak self] timer in
            guard let panel = self?.panel else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.35
                panel.animator().alphaValue = 0
            }, completionHandler: {
                guard self?.hideTimer === timer else { return }
                panel.orderOut(nil)
                self?.hideTimer = nil
            })
        }
        hideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func buildPanel() {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.level = .statusBar
        // The HUD belongs over the frontmost app, including in its full-screen Space.
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = NSHostingView(rootView: HUDView(model: model))
        self.panel = panel
    }
}

final class HUDModel: ObservableObject {
    @Published var name = ""
    @Published var brightness = 0.0
    @Published var boost = 0.0
    @Published var isXDR = false
    @Published var isSoftware = false
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel

    private var boosting: Bool { model.boost > 0.001 }
    /// Fraction of the bar reserved for the XDR zone on capable panels.
    private var backlightZone: Double { model.isXDR ? 0.68 : 1.0 }

    private var label: String {
        if boosting {
            // ~600-nit SDR baseline up to ~1600-nit HDR peak.
            let nits = 600 + Int((model.boost * 1000).rounded())
            return "≈\(nits) nits"
        }
        return "\(Int((model.brightness * 100).rounded()))%"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: boosting ? "sun.max.fill" : "sun.max")
                .font(.system(size: 20))
                .foregroundStyle(boosting ? Color.yellow : Color.white)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(model.name + (model.isSoftware ? " · software" : ""))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                    Spacer()
                    Text(label)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(boosting ? Color.yellow : Color.white)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.22))
                        // Backlight fill (0–100%).
                        Capsule()
                            .fill(.white)
                            .frame(width: max(4, geo.size.width * backlightZone * model.brightness))
                        // XDR boost fill, growing from the 100% mark.
                        if boosting {
                            Capsule()
                                .fill(Color.yellow)
                                .frame(width: geo.size.width * (1 - backlightZone) * model.boost)
                                .offset(x: geo.size.width * backlightZone)
                        }
                        // Tick marking the 100% boundary of the boost zone.
                        if model.isXDR {
                            Rectangle()
                                .fill(.white.opacity(0.6))
                                .frame(width: 1.5, height: 10)
                                .offset(x: geo.size.width * backlightZone)
                        }
                    }
                }
                .frame(height: 7)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.8)))
        .padding(6)
    }
}
