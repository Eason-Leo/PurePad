import AppKit
import Foundation

/// Coordinates screenshot capture sessions, transient overlay windows, and floating pinned images.
/// Strictly allocates overlay windows & canvas buffers ONLY while actively taking a screenshot,
/// and releases all image buffers when closed so Launchpad stays locked at 120Hz with zero memory bloat.
@MainActor
final class ScreenshotCoordinator {
    var onWillBeginScreenshot: (() -> Void)?
    var getLaunchpadWindowNumber: (() -> Int?)?

    private var overlayWindows: [ScreenshotOverlayWindow] = []
    private var pinnedWindows: [PinnedImageWindow] = []
    private var ocrWindows: [OCRResultWindow] = []
    private var isStartingCapture = false
    private var isShowingSaveOrAlert = false

    var isScreenshotSessionActive: Bool {
        isStartingCapture || !overlayWindows.isEmpty || isShowingSaveOrAlert
    }

    var hasVisiblePinnedWindows: Bool {
        pinnedWindows.contains(where: { $0.isVisible }) || ocrWindows.contains(where: { $0.isVisible })
    }

    func teardownActiveSession() {
        teardownOverlays()
    }

    func startGlobalHotkeyListening() {
        ScreenshotHotkeyManager.shared.onHotkeyPressed = { [weak self] in
            self?.beginScreenshot()
        }
    }

    func beginScreenshot() {
        guard ScreenshotHotkeyManager.shared.isFeatureEnabled else { return }
        // If already in an active screenshot overlay, ignore duplicate trigger
        guard !isStartingCapture && overlayWindows.isEmpty else { return }
        isStartingCapture = true

        // If Launchpad fullscreen overlay is open, dismiss it cleanly first so we capture the user's real desktop
        onWillBeginScreenshot?()

        var excludedWindowNumbers: Set<Int> = []
        if let lpNum = getLaunchpadWindowNumber?(), lpNum > 0 {
            excludedWindowNumbers.insert(lpNum)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let snapshots = try await ScreenCaptureService.captureAllDisplays(
                    excludingWindowNumbers: excludedWindowNumbers
                )
                self.isStartingCapture = false
                self.presentOverlays(for: snapshots)
            } catch ScreenCaptureError.permissionDenied {
                self.isStartingCapture = false
                self.showScreenRecordingPermissionAlert()
            } catch {
                self.isStartingCapture = false
                self.showCaptureFailureAlert(message: error.localizedDescription)
            }
        }
    }

    private func presentOverlays(for snapshots: [CapturedDisplaySnapshot]) {
        teardownOverlays()

        let mouseLocation = NSEvent.mouseLocation
        var primaryWindow: ScreenshotOverlayWindow?

        for snapshot in snapshots {
            let win = ScreenshotOverlayWindow(snapshot: snapshot)
            win.overlayView.onActivateDisplay = { [weak self, weak win] in
                guard let self, let activeWin = win else { return }
                for other in self.overlayWindows where other !== activeWin {
                    other.overlayView.clearSelectionFromOtherDisplay()
                }
            }
            win.overlayView.onCaptureModeChanged = { [weak self, weak win] newMode in
                guard let self, let activeWin = win else { return }
                for other in self.overlayWindows where other !== activeWin {
                    other.overlayView.setCaptureMode(newMode)
                }
            }
            win.overlayView.onRequestOCR = { [weak self, weak win] image, screenRect in
                self?.presentOCRWindow(
                    for: image,
                    near: screenRect,
                    aboveScreenshotOverlay: true,
                    returnFocusTo: win
                )
            }
            win.overlayView.onFinish = { [weak self] action in
                self?.handleFinish(action)
            }
            overlayWindows.append(win)

            if NSMouseInRect(mouseLocation, snapshot.frame, false) {
                primaryWindow = win
            }
        }

        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        NSApp.activate(ignoringOtherApps: true)

        for win in overlayWindows {
            win.orderFrontRegardless()
        }
        let targetKey = primaryWindow ?? overlayWindows.first
        targetKey?.makeKeyAndOrderFront(nil)
        targetKey?.makeFirstResponder(targetKey?.overlayView)
        targetKey?.overlayView.updateHoverForCurrentMouse()
    }

    private func handleFinish(_ action: ScreenshotOverlayView.FinishAction) {
        teardownOverlays()

        switch action {
        case .cancel:
            break

        case .copyOnly(let image, let scale):
            ScreenshotImageIO.copyToPasteboard(cgImage: image, scale: scale)

        case .savePNG(let image, let scale):
            isShowingSaveOrAlert = true
            ScreenshotImageIO.saveAsPNGWithPanel(cgImage: image, scale: scale)
            isShowingSaveOrAlert = false

        case .pinAndCopy(let baseImage, let compositedImage, let localAnnotations, let screenRect, let scale, let initialZoom):
            // Copy Retina image to clipboard AND immediately float it at exact original screen rect
            ScreenshotImageIO.copyToPasteboard(cgImage: compositedImage, scale: scale)
            let pinWindow = PinnedImageWindow(
                baseImage: baseImage,
                compositedImage: compositedImage,
                annotations: localAnnotations,
                screenRect: screenRect,
                scale: scale,
                initialZoom: initialZoom
            )
            pinWindow.onDidClose = { [weak self] closed in
                self?.pinnedWindows.removeAll(where: { $0 === closed })
            }
            pinWindow.onRequestOCR = { [weak self] image, rect in
                self?.presentOCRWindow(for: image, near: rect, aboveScreenshotOverlay: false, returnFocusTo: nil)
            }
            pinnedWindows.append(pinWindow)
            pinWindow.orderFrontRegardless()
            pinWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func presentOCRWindow(
        for image: CGImage,
        near anchorRect: CGRect?,
        aboveScreenshotOverlay: Bool,
        returnFocusTo overlayWindow: ScreenshotOverlayWindow?
    ) {
        let ocrWin = OCRResultWindow(nearScreenRect: anchorRect, aboveScreenshotOverlay: aboveScreenshotOverlay)
        ocrWin.onDidClose = { [weak self, weak overlayWindow] closed in
            guard let self else { return }
            self.ocrWindows.removeAll(where: { $0 === closed })
            if let overlayWindow, self.overlayWindows.contains(where: { $0 === overlayWindow }) {
                overlayWindow.makeKeyAndOrderFront(nil)
                overlayWindow.makeFirstResponder(overlayWindow.overlayView)
            }
        }
        ocrWindows.append(ocrWin)
        NSApp.activate(ignoringOtherApps: true)
        ocrWin.orderFrontRegardless()
        ocrWin.makeKeyAndOrderFront(nil)
        ocrWin.runOCR(on: image)
    }

    private func teardownOverlays() {
        for win in overlayWindows {
            win.overlayView.cleanupResources()
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
        for ocrWin in ocrWindows {
            ocrWin.lowerToFloatingLevel()
        }
        NSCursor.arrow.set()
    }

    private func showScreenRecordingPermissionAlert() {
        isShowingSaveOrAlert = true
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要「屏幕录制」权限才能截图"
        alert.informativeText = "请前往「系统设置 → 隐私与安全性 → 录屏与系统录音」，勾选开启 PurePad，然后重新按下截图快捷键即可使用（首次勾选后如未生效，请重启一次 PurePad）。"
        alert.addButton(withTitle: "前往系统设置…")
        alert.addButton(withTitle: "稍后")
        let response = alert.runModal()
        isShowingSaveOrAlert = false

        if response == .alertFirstButtonReturn {
            ScreenCaptureService.openScreenRecordingPreferences()
        }
    }

    private func showCaptureFailureAlert(message: String) {
        isShowingSaveOrAlert = true
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法捕获屏幕画面"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
        isShowingSaveOrAlert = false
    }
}
