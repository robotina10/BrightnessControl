import AppKit
import MetalKit

/// Pushes an XDR-capable built-in panel (MacBook Pro miniLED) beyond its
/// ~600-nit SDR cap toward the 1600-nit HDR peak, for normal SDR content.
///
/// Technique (same as Vivid / BrightIntosh): a transparent, click-through,
/// fullscreen window hosting a CAMetalLayer with extended-dynamic-range
/// content enabled, drawing flat "white" above 1.0 with a `multiply`
/// compositing filter. WindowServer multiplies the desktop by that value,
/// which engages the panel's EDR mode and drives the backlight into its HDR
/// range. Uses only public APIs (Metal + AppKit), so it survives the macOS
/// 26.3 removal of the preset-based unlock.
final class XDRBoostController {
    private let displayID: CGDirectDisplayID
    private var window: NSWindow?
    private var overlay: BoostOverlayView?
    private var headroomTimer: Timer?
    private var teardownTimer: Timer?
    /// UI fraction 0 (off) ... 1 (full available headroom).
    private(set) var boost: Double = 0

    /// Kept just above 1.0 while idling at boost 0 so the panel stays in
    /// HDR mode: visually imperceptible, but it prevents the abrupt
    /// HDR-mode exit (a brief display blank) on every 100% crossing.
    private static let idleMultiplier = 1.01
    private static let teardownGrace: TimeInterval = 15

    /// ~2.66× over a ~600-nit SDR baseline ≈ 1600 nits (BrightIntosh's
    /// reference headroom for the miniLED panel family). The live headroom
    /// from NSScreen is the real ceiling and fluctuates with thermals.
    static let referenceHeadroom = 2.66

    static func isSupported(_ displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(displayID) != 0, let screen = screen(for: displayID) else { return false }
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.5
    }

    private static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == id }
    }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    deinit {
        // The window is also referenced by NSApp's window list — an orphaned
        // controller must not leave a stuck overlay behind.
        teardown()
    }

    func setBoost(_ fraction: Double) {
        boost = min(max(fraction, 0), 1)
        guard boost > 0.001 else {
            // Don't exit HDR mode on the keypress itself — the panel blanks
            // briefly when the last EDR content disappears. Idle at a
            // near-identity multiplier and tear down after a grace period.
            if window != nil {
                overlay?.multiplier = Self.idleMultiplier
                headroomTimer?.invalidate()
                headroomTimer = nil
                scheduleTeardown()
            }
            return
        }
        teardownTimer?.invalidate()
        teardownTimer = nil
        if window == nil { buildOverlay() }
        applyMultiplier()
        if headroomTimer == nil {
            // EDR engages asynchronously after the overlay appears, and the
            // OS lowers the headroom under thermal pressure — track both.
            headroomTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.applyMultiplier()
            }
        }
    }

    /// Rebuild after wake or display reconfiguration (frames go stale).
    func reassert() {
        guard boost > 0.001 else { return }
        let current = boost
        teardown()
        setBoost(current)
    }

    private func applyMultiplier() {
        guard let screen = Self.screen(for: displayID), let overlay else { return }
        let live = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
        let ceiling = max(1.0, min(live, Self.referenceHeadroom))
        overlay.multiplier = 1.0 + boost * (ceiling - 1.0)
    }

    private func buildOverlay() {
        guard let screen = Self.screen(for: displayID) else { return }
        let view = BoostOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let win = NSWindow(contentRect: screen.frame,
                           styleMask: [.borderless, .fullSizeContentView],
                           backing: .buffered,
                           defer: false)
        win.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        win.collectionBehavior = [.stationary, .canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
        win.isOpaque = false
        win.hasShadow = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.contentView = view
        win.setFrame(screen.frame, display: true)
        // Render the first frame BEFORE the window becomes visible: an empty
        // Metal layer composited with `multiply` is black — showing the
        // window first would black out the whole display for a beat.
        view.draw()
        win.orderFrontRegardless()
        window = win
        overlay = view
    }

    private func scheduleTeardown() {
        teardownTimer?.invalidate()
        teardownTimer = Timer.scheduledTimer(withTimeInterval: Self.teardownGrace, repeats: false) { [weak self] _ in
            self?.teardown()
        }
    }

    private func teardown() {
        teardownTimer?.invalidate()
        teardownTimer = nil
        headroomTimer?.invalidate()
        headroomTimer = nil
        window?.orderOut(nil)
        window = nil
        overlay = nil
    }
}

/// The extended-range layer. Rendering is just "clear to (m, m, m, 1)" —
/// the multiplier IS the image.
private final class BoostOverlayView: MTKView, MTKViewDelegate {
    var multiplier: Double = 1.0 {
        didSet { clearColor = MTLClearColorMake(multiplier, multiplier, multiplier, 1) }
    }
    private var commandQueue: MTLCommandQueue?

    init(frame: CGRect) {
        super.init(frame: frame, device: MTLCreateSystemDefaultDevice())
        delegate = self
        colorPixelFormat = .rgba16Float // half-float, required for EDR values > 1.0
        colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        preferredFramesPerSecond = 5    // static content; save power
        clearColor = MTLClearColorMake(1, 1, 1, 1)
        commandQueue = device?.makeCommandQueue()
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.isOpaque = false
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.compositingFilter = "multiply" // cross-window blend with the desktop below
            // Present in lockstep with CA transactions so frames never lag
            // window/layout changes — with a multiply filter, a stale or
            // missing frame flashes the screen black.
            metalLayer.presentsWithTransaction = true
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = currentDrawable,
              let descriptor = currentRenderPassDescriptor,
              let buffer = commandQueue?.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encoder.endEncoding()
        // presentsWithTransaction pattern: commit, wait until scheduled,
        // then present inside the current CoreAnimation transaction.
        buffer.commit()
        buffer.waitUntilScheduled()
        drawable.present()
    }
}
