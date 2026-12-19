import AppKit
import Carbon.HIToolbox
import Foundation

/// Persisted global shortcut definition using Carbon virtual keyCode & modifier flags.
struct ScreenshotShortcut: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    static let defaultShortcut = ScreenshotShortcut(
        keyCode: UInt32(kVK_ANSI_A),
        carbonModifiers: UInt32(optionKey)
    )

    private static let defaultsKey = "com.purepad.app.screenshotShortcut"
    private static let disabledSentinelKey = "com.purepad.app.screenshotShortcutDisabled"

    static func loadSaved() -> ScreenshotShortcut? {
        if UserDefaults.standard.bool(forKey: disabledSentinelKey) {
            return nil
        }
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ScreenshotShortcut.self, from: data) else {
            return .defaultShortcut
        }
        return decoded
    }

    static func save(_ shortcut: ScreenshotShortcut?) {
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(false, forKey: disabledSentinelKey)
            UserDefaults.standard.set(data, forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(true, forKey: disabledSentinelKey)
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    var displayString: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    static func isModifierOnlyKeyCode(_ keyCode: UInt16) -> Bool {
        switch Int(keyCode) {
        case kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift,
             kVK_CapsLock, kVK_Option, kVK_RightOption, kVK_Control, kVK_RightControl, kVK_Function:
            return true
        default:
            return false
        }
    }

    private static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Grave: return "`"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key(\(keyCode))"
        }
    }
}

/// Registers a system-wide Carbon HotKey via `RegisterEventHotKey` (zero Accessibility permissions needed).
@MainActor
final class ScreenshotHotkeyManager {
    static let shared = ScreenshotHotkeyManager()

    var onHotkeyPressed: (() -> Void)?
    private(set) var isFeatureEnabled: Bool = false
    private(set) var currentShortcut: ScreenshotShortcut?
    private(set) var lastRegistrationSucceeded: Bool = true

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var isPaused: Bool = false

    private static let featureEnabledKey = "com.purepad.app.screenshotFeatureEnabled"
    private static let hotKeySignature: OSType = 0x50505343 // 'PPSC'
    private static let hotKeyIDValue: UInt32 = 1

    private init() {
        if let savedEnabled = UserDefaults.standard.object(forKey: Self.featureEnabledKey) as? Bool {
            isFeatureEnabled = savedEnabled
        } else {
            isFeatureEnabled = false
        }
        currentShortcut = ScreenshotShortcut.loadSaved()
        if isFeatureEnabled {
            installEventHandlerIfNeeded()
            applyRegistration()
        }
    }

    @discardableResult
    func setFeatureEnabled(_ enabled: Bool) -> Bool {
        isFeatureEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.featureEnabledKey)
        if enabled {
            installEventHandlerIfNeeded()
            return applyRegistration()
        } else {
            unregisterCurrentHotKey()
            lastRegistrationSucceeded = true
            return true
        }
    }

    func updateShortcut(_ shortcut: ScreenshotShortcut?) -> Bool {
        currentShortcut = shortcut
        ScreenshotShortcut.save(shortcut)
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
               hotKeyID.signature == ScreenshotHotkeyManager.hotKeySignature,
               hotKeyID.id == ScreenshotHotkeyManager.hotKeyIDValue {
                let manager = Unmanaged<ScreenshotHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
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
        guard isFeatureEnabled, !isPaused, let shortcut = currentShortcut else {
            lastRegistrationSucceeded = (!isFeatureEnabled || currentShortcut == nil)
            return lastRegistrationSucceeded
        }
        installEventHandlerIfNeeded()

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
        guard isFeatureEnabled, !isPaused else { return }
        onHotkeyPressed?()
    }
}
