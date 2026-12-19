import AppKit
import Carbon.HIToolbox
import Foundation

/// Registers an optional system-wide Carbon HotKey (`RegisterEventHotKey`) to toggle Launchpad visibility.
/// Defaults to unset (no hotkey registered until the user configures one in Settings).
@MainActor
final class LaunchpadHotkeyManager {
    static let shared = LaunchpadHotkeyManager()

    var onHotkeyPressed: (() -> Void)?
    private(set) var currentShortcut: ScreenshotShortcut?
    private(set) var lastRegistrationSucceeded: Bool = true

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var isPaused: Bool = false

    private static let defaultsKey = "com.purepad.app.launchpadShortcut"
    private static let hotKeySignature: OSType = 0x50504C50 // 'PPLP'
    private static let hotKeyIDValue: UInt32 = 2

    private init() {
        currentShortcut = Self.loadSaved()
        if currentShortcut != nil {
            installEventHandlerIfNeeded()
            applyRegistration()
        }
    }

    @discardableResult
    func updateShortcut(_ shortcut: ScreenshotShortcut?) -> Bool {
        currentShortcut = shortcut
        Self.save(shortcut)
        if shortcut != nil {
            installEventHandlerIfNeeded()
        }
        return applyRegistration()
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            unregisterCurrentHotKey()
        } else {
            _ = applyRegistration()
        }
    }

    private static func loadSaved() -> ScreenshotShortcut? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ScreenshotShortcut.self, from: data) else {
            return nil
        }
        return decoded
    }

    private static func save(_ shortcut: ScreenshotShortcut?) {
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr,
               hotKeyID.signature == LaunchpadHotkeyManager.hotKeySignature,
               hotKeyID.id == LaunchpadHotkeyManager.hotKeyIDValue {
                let manager = Unmanaged<LaunchpadHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.handleHotKeyTriggered()
                }
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
    }

    @discardableResult
    private func applyRegistration() -> Bool {
        unregisterCurrentHotKey()
        guard !isPaused, let shortcut = currentShortcut else {
            lastRegistrationSucceeded = true
            return true
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.hotKeyIDValue
        )
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newRef
        )
        if status == noErr, let newRef {
            hotKeyRef = newRef
            lastRegistrationSucceeded = true
            return true
        } else {
            hotKeyRef = nil
            lastRegistrationSucceeded = false
            return false
        }
    }

    private func unregisterCurrentHotKey() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func handleHotKeyTriggered() {
        guard !isPaused else { return }
        onHotkeyPressed?()
    }
}
