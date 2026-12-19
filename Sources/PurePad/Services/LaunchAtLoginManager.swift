import AppKit
import CoreServices
import Foundation
import ServiceManagement

/// Manages native macOS Login Item registration via `SMAppService.mainApp`
/// and detects whether the current process was launched silently at user login.
@MainActor
enum LaunchAtLoginManager {
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static var isEnabled: Bool {
        status == .enabled
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Returns true if macOS launched PurePad automatically as a Login Item (via `SMAppService.mainApp`)
    /// or if invoked with `--silent`, so PurePad stays quietly resident in the background without popping up fullscreen Launchpad.
    static func isLaunchedSilentlyAtLogin() -> Bool {
        if ProcessInfo.processInfo.arguments.contains("--silent") {
            return true
        }
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else {
            return false
        }
        if event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil {
            return true
        }
        if event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == DescType(keyAELaunchedAsLogInItem) {
            return true
        }
        return false
    }
}
