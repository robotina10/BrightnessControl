import AppKit

/// Watches whether this login session is actually in front of the user: not
/// locked, not switched away to another account or the login window.
///
/// The XDR boost has to come down there. It keeps the panel running hot, and
/// on the lock/login screen neither the HUD nor the menu-bar sliders are
/// visible, so there's no way to notice it or turn it off.
final class SessionMonitor {
    /// Called on the main queue when the session becomes hidden/visible again.
    var onLockedChanged: ((Bool) -> Void)?

    private var lastReported = false

    /// Synchronous query, for code paths that must not act on a hidden
    /// session (the notifications above only cover transitions).
    static var isLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool { return !onConsole }
        return false
    }

    func start() {
        lastReported = Self.isLocked

        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: .init("com.apple.screenIsLocked"),
                                object: nil, queue: .main) { [weak self] _ in self?.report(true) }
        distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"),
                                object: nil, queue: .main) { [weak self] _ in self?.report(false) }

        // Fast user switching / the login window: the session stays alive but
        // stops being the one on screen.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
                              object: nil, queue: .main) { [weak self] _ in self?.report(true) }
        workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification,
                              object: nil, queue: .main) { [weak self] _ in
            // Coming back to a session that is still locked stays locked —
            // the unlock notification follows separately.
            self?.report(Self.isLocked)
        }
    }

    private func report(_ locked: Bool) {
        guard locked != lastReported else { return }
        lastReported = locked
        onLockedChanged?(locked)
    }
}
