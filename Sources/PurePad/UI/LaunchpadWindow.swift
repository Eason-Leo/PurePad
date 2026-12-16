import AppKit

/// Borderless fullscreen window positioned strictly above normal app windows and just BELOW
/// the system Dock so the Dock remains completely visible and interactive while Launchpad is open.
final class LaunchpadWindow: NSWindow {
    var onEscapePressed: (() -> Void)?

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovable = false
        self.isReleasedWhenClosed = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false

        // Position strictly below the Dock (kCGDockWindowLevel - 1) so the system Dock remains visible and clickable
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        self.level = NSWindow.Level(rawValue: dockLevel - 1)

        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}
