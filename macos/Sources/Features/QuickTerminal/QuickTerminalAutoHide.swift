import AppKit

extension Notification.Name {
    /// A terminal surface accepted a drop. The object is the surface view.
    static let ghosttySurfaceDidAcceptDrop = Notification.Name("GhosttySurfaceDidAcceptDrop")
}

/// Decides when an auto-hiding quick terminal hides after losing focus.
///
/// Upstream hides the moment the window resigns key. That makes it impossible
/// to drag a file in: pressing on the file in Finder, or opening a Dock stack,
/// takes focus first. So the hide waits while a mouse button is held (and for
/// the drop that may follow) and while the Dock has focus.
///
/// The decisions are pure functions so they can be tested without AppKit.
enum QuickTerminalAutoHidePolicy {
    static let dockBundleID = "com.apple.dock"

    /// What the deferral waits for.
    enum Wait: Equatable {
        /// A mouse button is held: decide when it is released.
        case mouseRelease
        /// The Dock (or a stack opened from it) has focus: wait until another
        /// app activates or the user clicks elsewhere.
        case dockDismissal
    }

    enum Decision: Equatable {
        /// Hide now, as upstream does.
        case hide
        /// Stay visible and take focus back.
        case keep
        /// Defer the decision.
        case wait(Wait)
    }

    /// Whether focus went to the Dock rather than to a window or another app.
    /// Clicking a Dock stack often leaves us the active app with no key window.
    static func dockHasFocus(
        frontmostBundleID: String?,
        appIsActive: Bool,
        hasOtherKeyWindow: Bool
    ) -> Bool {
        frontmostBundleID == dockBundleID || (appIsActive && !hasOtherKeyWindow)
    }

    /// The quick terminal resigned key.
    static func onResignKey(buttonsPressed: Bool, dockHasFocus: Bool) -> Decision {
        if buttonsPressed { return .wait(.mouseRelease) }
        if dockHasFocus { return .wait(.dockDismissal) }
        return .hide
    }

    /// All mouse buttons were released while waiting for `.mouseRelease`.
    static func onMouseRelease(dropped: Bool, insideWindow: Bool, dockHasFocus: Bool) -> Decision {
        // A drop is delivered on release, so a release over us is a drop that
        // may not have been reported yet.
        if dropped || insideWindow { return .keep }
        if dockHasFocus { return .wait(.dockDismissal) }
        return .hide
    }

    /// A mouse button went down elsewhere while waiting for `.dockDismissal`.
    /// Returns nil to keep waiting.
    static func onMouseDown(insideWindow: Bool) -> Decision? {
        // A click in our window makes it key, which ends the deferral.
        // Elsewhere, decide on release: the press may start a drag (from a
        // Dock stack, say) that ends on us.
        insideWindow ? nil : .wait(.mouseRelease)
    }

    /// An app activated while waiting for `.dockDismissal`. Returns nil to keep waiting.
    static func onAppActivated(
        bundleID: String?,
        ourBundleID: String?,
        buttonsPressed: Bool
    ) -> Decision? {
        if bundleID == dockBundleID { return nil }
        if let bundleID, bundleID == ourBundleID { return nil }
        // Pressing on a file in Finder activates Finder before the drag begins.
        if buttonsPressed { return .wait(.mouseRelease) }
        return .hide
    }
}

/// Runs `QuickTerminalAutoHidePolicy` against live events for one window.
///
/// Every monitor and observer exists only while a deferral is active, and all
/// of them are removed when it ends, is cancelled, or this object goes away.
final class QuickTerminalAutoHide {
    typealias Policy = QuickTerminalAutoHidePolicy

    private weak var window: NSWindow?
    private let hide: () -> Void
    private let keep: () -> Void

    private(set) var waiting: Policy.Wait?
    private var dropped = false
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var pollTimer: Timer?

    /// - Parameters:
    ///   - hide: hide the quick terminal (the upstream resign-key path).
    ///   - keep: show the quick terminal and make it key again.
    init(window: NSWindow, hide: @escaping () -> Void, keep: @escaping () -> Void) {
        self.window = window
        self.hide = hide
        self.keep = keep
    }

    deinit {
        stop()
    }

    /// Call when the quick terminal resigned key and would auto-hide.
    /// Returns true when the hide is deferred; the caller hides otherwise.
    func resignedKey() -> Bool {
        stop()
        let decision = Policy.onResignKey(
            buttonsPressed: NSEvent.pressedMouseButtons != 0,
            dockHasFocus: dockHasFocus())
        guard case .wait(let wait) = decision else { return false }
        start(wait)
        return true
    }

    /// End any deferral without acting: the window became key again, or it is
    /// animating in or out by other means.
    func cancel() {
        stop()
    }

    // MARK: State machine

    private func apply(_ decision: Policy.Decision?) {
        guard let decision else { return }
        switch decision {
        case .wait(let wait):
            stop()
            start(wait)
        case .hide:
            stop()
            hide()
        case .keep:
            stop()
            keep()
        }
    }

    private func start(_ wait: Policy.Wait) {
        waiting = wait
        let center = NotificationCenter.default

        // A drop on any of our surfaces settles every deferral.
        observers.append(center.addObserver(
            forName: .ghosttySurfaceDidAcceptDrop, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let view = note.object as? NSView,
                  let window = self.window,
                  view.window === window else { return }
            self.dropped = true
            self.apply(.keep)
        })

        switch wait {
        case .mouseRelease:
            let ups: NSEvent.EventTypeMask = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
            addMonitors(ups) { [weak self] in self?.checkRelease() }

            // Mouse-up events can go missing (a drag session in another app,
            // a button released during a space switch), so also poll the
            // button state.
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.checkRelease()
            }
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer

        case .dockDismissal:
            let downs: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: downs, handler: { [weak self] _ in
                guard let self, self.waiting == .dockDismissal else { return }
                self.apply(Policy.onMouseDown(insideWindow: self.mouseIsInsideWindow()))
            }) {
                monitors.append(monitor)
            }

            observers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.waiting == .dockDismissal else { return }
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self.apply(Policy.onAppActivated(
                    bundleID: app?.bundleIdentifier,
                    ourBundleID: Bundle.main.bundleIdentifier,
                    buttonsPressed: NSEvent.pressedMouseButtons != 0))
            })

            // Another of our windows became key: hide as upstream does.
            observers.append(center.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let self, self.waiting == .dockDismissal,
                      let other = note.object as? NSWindow,
                      other !== self.window else { return }
                self.apply(.hide)
            })
        }
    }

    private func addMonitors(_ mask: NSEvent.EventTypeMask, _ handler: @escaping () -> Void) {
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in handler() }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            handler()
            return event
        }) {
            monitors.append(monitor)
        }
    }

    private func checkRelease() {
        guard waiting == .mouseRelease, NSEvent.pressedMouseButtons == 0 else { return }
        apply(Policy.onMouseRelease(
            dropped: dropped,
            insideWindow: mouseIsInsideWindow(),
            dockHasFocus: dockHasFocus()))
    }

    private func stop() {
        waiting = nil
        dropped = false
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
        observers.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: Inputs

    private func dockHasFocus() -> Bool {
        let key = NSApp.keyWindow
        return Policy.dockHasFocus(
            frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            appIsActive: NSApp.isActive,
            hasOtherKeyWindow: key != nil && key !== window)
    }

    private func mouseIsInsideWindow() -> Bool {
        guard let window, window.isVisible else { return false }
        return window.frame.contains(NSEvent.mouseLocation)
    }
}
