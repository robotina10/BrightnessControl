import AppKit
import ApplicationServices

/// Whether this process may use the Accessibility APIs.
///
/// Two checks, because the cheap one isn't always the truth of the moment.
/// `AXIsProcessTrusted()` reports what TCC has on record — fine for hot paths,
/// but it can answer before TCC is ready just after login. Before the app
/// nags the user about a missing permission it exercises the real thing
/// instead: a cross-process Accessibility read, exactly what the hotkeys do
/// when they look for the focused window.
enum AccessibilityPermission {
    /// Cheap; safe to call per keystroke.
    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Strict: only an outright success counts. Every way an untrusted process
    /// is refused (`.apiDisabled`, `.cannotComplete`) reads as not granted, so
    /// this can't talk the app out of asking when it genuinely needs to.
    static var isUsable: Bool {
        if isGranted { return true }
        let workspace = NSWorkspace.shared
        let target = workspace.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
            ?? workspace.frontmostApplication
        guard let target, target.processIdentifier != getpid() else { return false }
        let element = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var value: CFTypeRef?
        // Role is always readable on an app element — no dependence on the
        // target having a focused window at this instant.
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success
    }

    /// Confirms the permission really is missing before anything nags about
    /// it. A single cold read right after launch is not evidence: at login the
    /// app can be running before TCC will answer for it.
    /// Calls back with true only after it stayed missing across every retry.
    /// `isSatisfied` is what "granted" means to the caller — the app also
    /// requires the event tap to be running, not just the record to exist.
    static func confirmMissing(retries: Int = 3,
                               interval: TimeInterval = 1.5,
                               isSatisfied: @escaping () -> Bool = { isUsable },
                               completion: @escaping (Bool) -> Void) {
        if isSatisfied() {
            completion(false)
        } else if retries <= 0 {
            completion(true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
                confirmMissing(retries: retries - 1, interval: interval,
                               isSatisfied: isSatisfied, completion: completion)
            }
        }
    }
}
