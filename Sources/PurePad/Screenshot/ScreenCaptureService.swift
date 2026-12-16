import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

struct CapturedDisplaySnapshot: @unchecked Sendable {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat
    let image: CGImage
}

enum ScreenCaptureError: Error {
    case permissionDenied
    case noDisplaysFound
    case captureFailed(String)
}

/// Captures crisp full-resolution Retina snapshots of all connected displays via ScreenCaptureKit.
@MainActor
enum ScreenCaptureService {
    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func openScreenRecordingPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Captures all connected screens simultaneously at their native Retina pixel resolution.
    /// Excludes specified window numbers (e.g. Launchpad's own window if dismissing).
    static func captureAllDisplays(excludingWindowNumbers: Set<Int> = []) async throws -> [CapturedDisplaySnapshot] {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw ScreenCaptureError.permissionDenied
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            throw ScreenCaptureError.noDisplaysFound
        }

        let excludedSCWindows: [SCWindow]
        if excludingWindowNumbers.isEmpty {
            excludedSCWindows = []
        } else {
            excludedSCWindows = shareable.windows.filter { excludingWindowNumbers.contains(Int($0.windowID)) }
        }

        var displayByID: [CGDirectDisplayID: SCDisplay] = [:]
        for display in shareable.displays {
            displayByID[display.displayID] = display
        }

        var snapshots: [CapturedDisplaySnapshot] = []
        snapshots.reserveCapacity(screens.count)

        for screen in screens {
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let scDisplay = displayByID[displayID] else {
                continue
            }

            let scale = max(1.0, screen.backingScaleFactor)
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
            let config = SCStreamConfiguration()
            config.width = Int(round(CGFloat(scDisplay.width) * scale))
            config.height = Int(round(CGFloat(scDisplay.height) * scale))
            config.scalesToFit = false
            config.showsCursor = false
            config.captureResolution = .best
            config.pixelFormat = kCVPixelFormatType_32BGRA

            do {
                let cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                snapshots.append(
                    CapturedDisplaySnapshot(
                        screen: screen,
                        displayID: displayID,
                        frame: screen.frame,
                        scale: scale,
                        image: cgImage
                    )
                )
            } catch {
                throw ScreenCaptureError.captureFailed(error.localizedDescription)
            }
        }

        guard !snapshots.isEmpty else {
            throw ScreenCaptureError.noDisplaysFound
        }
        return snapshots
    }
}
