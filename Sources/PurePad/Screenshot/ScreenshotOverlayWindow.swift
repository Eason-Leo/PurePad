import AppKit

/// Fullscreen borderless overlay window covering menu bar & Dock for a single display during screenshot capture.
@MainActor
final class ScreenshotOverlayWindow: NSWindow {
    let overlayView: ScreenshotOverlayView
    let displayID: CGDirectDisplayID

    init(snapshot: CapturedDisplaySnapshot) {
        self.displayID = snapshot.displayID
        self.overlayView = ScreenshotOverlayView(snapshot: snapshot)

        super.init(
            contentRect: snapshot.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        // Sit above menu bar & Dock while taking screenshot
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        ignoresMouseEvents = false

        contentView = overlayView
        setFrame(snapshot.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        overlayView.handleKeyEvent(event)
    }
}
