import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

struct CapturedDisplaySnapshot: @unchecked Sendable {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let topSafeInset: CGFloat
    let scale: CGFloat
    let image: CGImage
    /// Front-to-back visible software window rects already projected into this display's local coordinates (Y-up).
    let visibleWindowRects: [CGRect]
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

        // Capture visible software window bounds ONCE at freeze time (zero polling during mouse move)
        let globalVisibleWindowRects = snapshotVisibleWindowRectsInCocoaGlobal(
            excludingWindowNumbers: excludingWindowNumbers
        )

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
            guard let screenNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(screenNum.uint32Value)
            guard let scDisplay = displayByID[displayID] else {
                continue
            }

            let backingScale = max(1.0, screen.backingScaleFactor)
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
            let config = SCStreamConfiguration()
            config.width = Int(round(screen.frame.width * backingScale))
            config.height = Int(round(screen.frame.height * backingScale))
            config.scalesToFit = false
            config.showsCursor = false
            config.captureResolution = .best
            config.pixelFormat = kCVPixelFormatType_32BGRA

            do {
                let cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                let actualScale = screen.frame.width > 0
                    ? max(1.0, CGFloat(cgImage.width) / screen.frame.width)
                    : backingScale
                let localWindows = projectWindowRects(globalVisibleWindowRects, onto: screen.frame)
                let visibleFrame = screen.visibleFrame
                let menuBarInset = max(0, screen.frame.maxY - visibleFrame.maxY)
                let topSafeInset = max(screen.safeAreaInsets.top, menuBarInset)
                snapshots.append(
                    CapturedDisplaySnapshot(
                        screen: screen,
                        displayID: displayID,
                        frame: screen.frame,
                        topSafeInset: topSafeInset,
                        scale: actualScale,
                        image: cgImage,
                        visibleWindowRects: localWindows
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

    /// Queries `CGWindowListCopyWindowInfo` once at capture freeze time and returns front-to-back
    /// visible software window bounds converted to Cocoa global coordinates (origin bottom-left of primary screen).
    private static func snapshotVisibleWindowRectsInCocoaGlobal(
        excludingWindowNumbers: Set<Int>
    ) -> [CGRect] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        var result: [CGRect] = []
        result.reserveCapacity(rawList.count)

        for info in rawList {
            if let winNumber = info[kCGWindowNumber as String] as? Int,
               excludingWindowNumbers.contains(winNumber) {
                continue
            }
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  layer >= 0 && layer < dockLayer else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            if let owner = info[kCGWindowOwnerName as String] as? String,
               owner == "Window Server" || owner == "Dock" || owner == "SystemUIServer" {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 32, cgRect.height >= 32 else {
                continue
            }

            let cocoaGlobal = CGRect(
                x: cgRect.origin.x,
                y: primaryHeight - cgRect.origin.y - cgRect.height,
                width: cgRect.width,
                height: cgRect.height
            )
            result.append(cocoaGlobal)
        }
        return result
    }

    private static func projectWindowRects(_ globalRects: [CGRect], onto displayFrame: CGRect) -> [CGRect] {
        var projected: [CGRect] = []
        for global in globalRects {
            let clipped = global.intersection(displayFrame)
            guard !clipped.isNull, clipped.width >= 32, clipped.height >= 32 else { continue }
            let local = CGRect(
                x: floor(clipped.minX - displayFrame.minX),
                y: floor(clipped.minY - displayFrame.minY),
                width: ceil(clipped.width),
                height: ceil(clipped.height)
            )
            // Skip duplicate identical frames
            if !projected.contains(local) {
                projected.append(local)
            }
        }
        return projected
    }
}
