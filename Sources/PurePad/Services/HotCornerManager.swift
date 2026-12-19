import AppKit
import Foundation

enum HotCornerPosition: String, CaseIterable, Codable, Sendable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var displayTitle: String {
        switch self {
        case .topLeft: return "左上"
        case .topRight: return "右上"
        case .bottomLeft: return "左下"
        case .bottomRight: return "右下"
        }
    }

    func panelFrame(on screen: NSScreen, size: CGFloat = 5.0) -> NSRect {
        let frame = screen.frame
        switch self {
        case .topLeft:
            return NSRect(x: frame.minX, y: frame.maxY - size, width: size, height: size)
        case .topRight:
            return NSRect(x: frame.maxX - size, y: frame.maxY - size, width: size, height: size)
        case .bottomLeft:
            return NSRect(x: frame.minX, y: frame.minY, width: size, height: size)
        case .bottomRight:
            return NSRect(x: frame.maxX - size, y: frame.minY, width: size, height: size)
        }
    }
}

enum HotCornerScreenScope: String, CaseIterable, Codable, Sendable {
    case primaryOnly
    case allScreens

    var displayTitle: String {
        switch self {
        case .primaryOnly: return "仅主屏幕"
        case .allScreens: return "所有屏幕"
        }
    }
}

struct HotCornerConfig: Codable, Equatable, Sendable {
    var isEnabled: Bool = false
    var corner: HotCornerPosition = .topLeft
    var screenScope: HotCornerScreenScope = .primaryOnly

    private static let defaultsKey = "com.purepad.app.hotCornerConfig"

    static func loadSaved() -> HotCornerConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(HotCornerConfig.self, from: data) else {
            return HotCornerConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Manages lightweight 5x5pt invisible corner sensor panels using `NSTrackingArea` (zero polling, zero Accessibility permission).
@MainActor
final class HotCornerManager {
    static let shared = HotCornerManager()

    var onTriggerLaunchpad: (() -> Void)?
    var canTriggerNow: (() -> Bool)?

    private(set) var config: HotCornerConfig

    private var panels: [HotCornerSensorPanel] = []
    private var dwellTimer: Timer?
    private var cooldownUntil: TimeInterval = 0
    private var requiresExitBeforeRetrigger = false
    private var isObservingScreens = false

    private static let dwellDelay: TimeInterval = 0.15
    private static let hideCooldown: TimeInterval = 0.80
    private static let sensorSize: CGFloat = 5.0

    private init() {
        self.config = HotCornerConfig.loadSaved()
    }

    func startIfConfigured() {
        installScreenObserverIfNeeded()
        rebuildPanels()
    }

    func updateConfig(_ newConfig: HotCornerConfig) {
        guard newConfig != config else { return }
        config = newConfig
        config.save()
        requiresExitBeforeRetrigger = false
        cancelDwellTimer()
        installScreenObserverIfNeeded()
        rebuildPanels()
    }

    /// Ensures the transparent corner sensor panels remain alive and frontmost even after `NSApp.hide(nil)`.
    func ensurePanelsAlive() {
        guard config.isEnabled else { return }
        if panels.isEmpty {
            rebuildPanels()
            return
        }
        for panel in panels {
            panel.orderFrontRegardless()
        }
    }

    /// Call whenever Launchpad finishes hiding so the corner enters a short cooldown and
    /// requires the cursor to leave the corner before triggering again.
    /// Note: This cooldown ONLY gates HotCornerManager itself and never blocks Dock or Hotkey triggers.
    func notifyLaunchpadDidHide() {
        cancelDwellTimer()
        cooldownUntil = ProcessInfo.processInfo.systemUptime + Self.hideCooldown
        ensurePanelsAlive()
        let mouse = NSEvent.mouseLocation
        // Explicitly sync exit-gate state: if cursor is already outside the corner, clear the gate immediately
        requiresExitBeforeRetrigger = panels.contains(where: {
            NSMouseInRect(mouse, $0.frame.insetBy(dx: -1, dy: -1), false)
        })
    }

    /// Opens System Settings -> Desktop & Dock so the user can disable the matching macOS Hot Corner.
    static func openSystemHotCornerSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Desktop-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.dock"
        ]
        for urlString in candidates {
            if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func installScreenObserverIfNeeded() {
        guard !isObservingScreens else { return }
        isObservingScreens = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersChanged() {
        requiresExitBeforeRetrigger = false
        guard config.isEnabled else { return }
        rebuildPanels()
    }

    @objc private func handleSystemDidWake() {
        requiresExitBeforeRetrigger = false
        cooldownUntil = 0
        guard config.isEnabled else { return }
        rebuildPanels()
    }

    private func rebuildPanels() {
        cancelDwellTimer()
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()

        guard config.isEnabled else { return }

        let targetScreens: [NSScreen]
        switch config.screenScope {
        case .primaryOnly:
            if let primary = NSScreen.screens.first {
                targetScreens = [primary]
            } else {
                targetScreens = []
            }
        case .allScreens:
            targetScreens = NSScreen.screens
        }

        for screen in targetScreens {
            let rect = config.corner.panelFrame(on: screen, size: Self.sensorSize)
            let panel = HotCornerSensorPanel(frame: rect)
            panel.onMouseEntered = { [weak self, weak panel] in
                guard let self, let panel else { return }
                self.handleMouseEntered(panel: panel)
            }
            panel.onMouseExited = { [weak self] in
                self?.handleMouseExited()
            }
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    private func handleMouseEntered(panel: HotCornerSensorPanel) {
        guard config.isEnabled else { return }
        guard !requiresExitBeforeRetrigger else { return }
        guard canTriggerNow?() ?? true else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let remainingCooldown = max(0, cooldownUntil - now)
        let effectiveDelay = max(Self.dwellDelay, remainingCooldown)

        cancelDwellTimer()
        dwellTimer = Timer.scheduledTimer(withTimeInterval: effectiveDelay, repeats: false) { [weak self, weak panel] _ in
            Task { @MainActor [weak self, weak panel] in
                guard let self, let panel else { return }
                self.fireDwellTrigger(for: panel)
            }
        }
    }

    private func handleMouseExited() {
        cancelDwellTimer()
        requiresExitBeforeRetrigger = false
    }

    private func fireDwellTrigger(for panel: HotCornerSensorPanel) {
        dwellTimer = nil
        guard config.isEnabled else { return }
        guard !requiresExitBeforeRetrigger else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now >= cooldownUntil else { return }
        guard canTriggerNow?() ?? true else { return }

        // Confirm cursor is still resting inside the 5x5pt corner sensor
        let mouse = NSEvent.mouseLocation
        guard NSMouseInRect(mouse, panel.frame.insetBy(dx: -1, dy: -1), false) else { return }

        requiresExitBeforeRetrigger = true
        onTriggerLaunchpad?()
    }

    private func cancelDwellTimer() {
        dwellTimer?.invalidate()
        dwellTimer = nil
    }
}

// MARK: - 5x5pt Transparent Borderless Corner Sensor Panel

@MainActor
private final class HotCornerSensorPanel: NSPanel {
    var onMouseEntered: (() -> Void)? {
        didSet { sensorView.onMouseEntered = onMouseEntered }
    }
    var onMouseExited: (() -> Void)? {
        didSet { sensorView.onMouseExited = onMouseExited }
    }

    private let sensorView: HotCornerTrackingView

    init(frame: NSRect) {
        self.sensorView = HotCornerTrackingView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovable = false
        self.ignoresMouseEvents = false
        self.hidesOnDeactivate = false
        self.canHide = false
        self.isReleasedWhenClosed = false
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        self.contentView = sensorView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class HotCornerTrackingView: NSView {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Virtually invisible (alpha 0.001 -> 0/255) while ensuring WindowServer always delivers tracking events
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.001).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseEntered?()
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }
}
