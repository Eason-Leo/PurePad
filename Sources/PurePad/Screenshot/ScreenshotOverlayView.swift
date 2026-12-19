import AppKit
import QuartzCore

/// Interactive frozen-screen canvas with 42% dark veil, 100%-bright selection cutout,
/// 8 resize handles, real-time Retina pixel HUD, 6 annotation tools, and floating Liquid Glass toolbar.
@MainActor
final class ScreenshotOverlayView: NSView {
    enum FinishAction {
        case pinAndCopy(
            baseImage: CGImage,
            compositedImage: CGImage,
            localAnnotations: [AnnotationItem],
            screenRect: CGRect,
            scale: CGFloat,
            initialZoom: CGFloat
        )
        case copyOnly(image: CGImage, scale: CGFloat)
        case savePNG(image: CGImage, scale: CGFloat)
        case cancel
    }

    var onActivateDisplay: (() -> Void)?
    var onCaptureModeChanged: ((ScreenshotCaptureMode) -> Void)?
    var onRequestOCR: ((CGImage, CGRect) -> Void)?
    var onFinish: ((FinishAction) -> Void)?

    private var snapshot: CapturedDisplaySnapshot?
    private let displayFrame: CGRect
    private let topSafeInset: CGFloat
    private let displayScale: CGFloat
    private var cachedWindowRects: [CGRect]
    private var mosaicCache: MosaicImageCache?
    private let modeBarView = ScreenshotCaptureModeBarView()
    private let toolbarView = ScreenshotToolbarView()

    // Selection state
    private enum Mode {
        case idle
        case creatingSelection(anchor: CGPoint)
        case editing
    }
    private enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }
    private enum ActiveDrag {
        case none
        case moveSelection(lastPoint: CGPoint)
        case resizeSelection(handle: Handle)
        case drawingAnnotation
        case moveTextAnnotation(index: Int, grabOffset: CGPoint)
    }

    private var mode: Mode = .idle
    private var captureMode: ScreenshotCaptureMode = .region
    private var hoveredWindowRect: CGRect?
    private var pendingClickWindowRect: CGRect?
    private var selectionRect: CGRect = .zero
    private var activeDrag: ActiveDrag = .none

    // Fullscreen capture feedback: brief shutter flash + 95% centered floating preview canvas + smart toolbar dodge
    private enum FullscreenToolbarDock {
        case bottom
        case top
    }
    private var isFullscreenCanvasMode: Bool = false
    private var fullscreenToolbarDock: FullscreenToolbarDock = .bottom
    private var lastToolbarDodgeTime: CFTimeInterval = 0
    private var canvasVisualScale: CGFloat = 1.0
    private var canvasAnimStartTime: CFTimeInterval = 0
    private var canvasAnimDisplayLink: CADisplayLink?
    private let shutterFlashLayer = CALayer()
    private static let fullscreenTargetScale: CGFloat = 0.95
    private static let fullscreenScaleDuration: CFTimeInterval = 0.16
    private static let toolbarDodgePadding: CGFloat = 24.0
    private static let toolbarDodgeCooldown: CFTimeInterval = 0.26

    // Annotation state
    private var activeTool: AnnotationTool?
    private var selectedColor: AnnotationColor = .red
    private var selectedSizeTier: AnnotationSizeTier = .medium
    private var annotations: [AnnotationItem] = []
    private var redoStack: [[AnnotationItem]] = []
    private var undoSnapshots: [[AnnotationItem]] = []
    private var inProgressAnnotation: AnnotationItem?

    // Active transparent inline text editor (full Chinese IME support + draggable)
    private var activeTextEditor: InlineAnnotationTextEditor?

    private var trackingArea: NSTrackingArea?

    init(snapshot: CapturedDisplaySnapshot) {
        self.snapshot = snapshot
        self.displayFrame = snapshot.frame
        self.topSafeInset = snapshot.topSafeInset
        self.displayScale = snapshot.scale
        self.cachedWindowRects = snapshot.visibleWindowRects
        self.mosaicCache = MosaicImageCache(baseImage: snapshot.image, scale: snapshot.scale)
        super.init(frame: CGRect(origin: .zero, size: snapshot.frame.size))
        wantsLayer = true
        setupModeBar()
        setupToolbar()
        setupShutterFlashLayer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopCanvasScaleAnimation()
        }
    }

    func cleanupResources() {
        stopCanvasScaleAnimation()
        shutterFlashLayer.removeAllAnimations()
        shutterFlashLayer.isHidden = true
        dismissTextEditor(commit: false)
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        mosaicCache?.clear()
        mosaicCache = nil
        snapshot = nil
        cachedWindowRects.removeAll()
        hoveredWindowRect = nil
        pendingClickWindowRect = nil
        isFullscreenCanvasMode = false
        fullscreenToolbarDock = .bottom
        lastToolbarDodgeTime = 0
        canvasVisualScale = 1.0
        annotations.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        inProgressAnnotation = nil
        onActivateDisplay = nil
        onCaptureModeChanged = nil
        onRequestOCR = nil
        onFinish = nil
    }

    /// Resets this display back to clean idle veil when the user starts selecting on another monitor.
    func clearSelectionFromOtherDisplay() {
        stopCanvasScaleAnimation()
        dismissTextEditor(commit: false)
        mode = .idle
        isFullscreenCanvasMode = false
        fullscreenToolbarDock = .bottom
        lastToolbarDodgeTime = 0
        canvasVisualScale = 1.0
        selectionRect = .zero
        hoveredWindowRect = nil
        pendingClickWindowRect = nil
        activeDrag = .none
        activeTool = nil
        toolbarView.setActiveTool(nil)
        toolbarView.updateUndoRedo(canUndo: false, canRedo: false)
        inProgressAnnotation = nil
        annotations.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        toolbarView.isHidden = true
        modeBarView.isHidden = false
        needsDisplay = true
    }

    func setCaptureMode(_ newMode: ScreenshotCaptureMode) {
        captureMode = newMode
        modeBarView.setMode(newMode)
        if case .idle = mode {
            updateHoverForCurrentMouse()
        }
    }

    func updateHoverForCurrentMouse() {
        guard case .idle = mode, let window else { return }
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(pt) else {
            if hoveredWindowRect != nil {
                hoveredWindowRect = nil
                needsDisplay = true
            }
            return
        }
        updateHoveredWindow(at: pt)
        updateCursor(at: pt)
    }

    var hasActiveSelection: Bool {
        selectionRect.width >= 4 && selectionRect.height >= 4
    }

    var isEditingText: Bool {
        activeTextEditor != nil
    }

    private func setupModeBar() {
        let barSize = ScreenshotCaptureModeBarView.barSize
        let barX = floor((bounds.width - barSize.width) * 0.5)
        let barY = floor(bounds.height - max(topSafeInset, 24.0) - barSize.height - 14.0)
        modeBarView.frame = CGRect(x: barX, y: max(16.0, barY), width: barSize.width, height: barSize.height)
        modeBarView.onSelectMode = { [weak self] newMode in
            guard let self else { return }
            self.captureMode = newMode
            self.onCaptureModeChanged?(newMode)
            self.updateHoverForCurrentMouse()
        }
        modeBarView.onSelectFullscreen = { [weak self] in
            self?.selectFullscreen()
        }
        addSubview(modeBarView)
    }

    private func selectFullscreen() {
        onActivateDisplay?()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        isFullscreenCanvasMode = true
        fullscreenToolbarDock = .bottom
        lastToolbarDodgeTime = 0
        canvasVisualScale = 1.0
        enterEditingMode(with: bounds)
        playShutterFlash()
        startCanvasScaleAnimation()
    }

    private func setupShutterFlashLayer() {
        shutterFlashLayer.backgroundColor = NSColor.white.cgColor
        shutterFlashLayer.opacity = 0.0
        shutterFlashLayer.isHidden = true
        shutterFlashLayer.zPosition = 900
        shutterFlashLayer.frame = bounds
        shutterFlashLayer.actions = ["opacity": NSNull(), "frame": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(shutterFlashLayer)
    }

    private func playShutterFlash() {
        shutterFlashLayer.removeAllAnimations()
        shutterFlashLayer.frame = bounds
        shutterFlashLayer.isHidden = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                self?.shutterFlashLayer.isHidden = true
            }
        }
        let flash = CABasicAnimation(keyPath: "opacity")
        flash.fromValue = Float(0.46)
        flash.toValue = Float(0.0)
        flash.duration = 0.12
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shutterFlashLayer.opacity = 0.0
        shutterFlashLayer.add(flash, forKey: "fullscreenShutterFlash")
        CATransaction.commit()
    }

    private func startCanvasScaleAnimation() {
        stopCanvasScaleAnimation()
        canvasAnimStartTime = CACurrentMediaTime()
        let link = self.displayLink(target: self, selector: #selector(stepCanvasScaleAnimation(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        canvasAnimDisplayLink = link
    }

    private func stopCanvasScaleAnimation() {
        canvasAnimDisplayLink?.invalidate()
        canvasAnimDisplayLink = nil
    }

    @objc private func stepCanvasScaleAnimation(_ link: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - canvasAnimStartTime
        let progress = min(1.0, max(0.0, elapsed / Self.fullscreenScaleDuration))
        let eased = 1.0 - pow(1.0 - progress, 3.0)
        canvasVisualScale = 1.0 + (Self.fullscreenTargetScale - 1.0) * CGFloat(eased)
        repositionToolbar()
        needsDisplay = true
        if progress >= 1.0 {
            canvasVisualScale = Self.fullscreenTargetScale
            stopCanvasScaleAnimation()
            repositionToolbar()
            needsDisplay = true
        }
    }

    private var activeVisualSelectionRect: CGRect {
        isFullscreenCanvasMode ? imageToViewRect(bounds) : selectionRect
    }

    private func viewToImagePoint(_ pt: CGPoint) -> CGPoint {
        guard isFullscreenCanvasMode else { return pt }
        let s = max(0.1, canvasVisualScale)
        let ox = bounds.midX - bounds.width * s * 0.5
        let oy = bounds.midY - bounds.height * s * 0.5
        return CGPoint(x: (pt.x - ox) / s, y: (pt.y - oy) / s)
    }

    private func imageToViewRect(_ rect: CGRect) -> CGRect {
        guard isFullscreenCanvasMode else { return rect }
        let s = canvasVisualScale
        let ox = bounds.midX - bounds.width * s * 0.5
        let oy = bounds.midY - bounds.height * s * 0.5
        return CGRect(
            x: ox + rect.minX * s,
            y: oy + rect.minY * s,
            width: rect.width * s,
            height: rect.height * s
        )
    }

    private func enterEditingMode(with rect: CGRect) {
        selectionRect = CGRect(
            x: floor(max(bounds.minX, rect.minX)),
            y: floor(max(bounds.minY, rect.minY)),
            width: ceil(min(bounds.maxX, rect.maxX) - max(bounds.minX, rect.minX)),
            height: ceil(min(bounds.maxY, rect.maxY) - max(bounds.minY, rect.minY))
        )
        hoveredWindowRect = nil
        pendingClickWindowRect = nil
        mode = .editing
        modeBarView.isHidden = true
        toolbarView.isHidden = false
        repositionToolbar()
        needsDisplay = true
        updateCursorForCurrentMouse()
    }

    private func hitTestWindow(at pt: CGPoint) -> CGRect? {
        if !modeBarView.isHidden && modeBarView.frame.contains(pt) {
            return nil
        }
        return cachedWindowRects.first(where: { $0.contains(pt) })
    }

    private func updateHoveredWindow(at pt: CGPoint) {
        let next = hitTestWindow(at: pt)
        if next != hoveredWindowRect {
            hoveredWindowRect = next
            needsDisplay = true
        }
    }

    private func setupToolbar() {
        toolbarView.isHidden = true
        toolbarView.onSelectTool = { [weak self] tool in
            guard let self else { return }
            self.commitTextEditorIfNeeded()
            self.activeTool = tool
            self.repositionToolbar()
            self.updateCursorForCurrentMouse()
        }
        toolbarView.onSelectColor = { [weak self] color in
            guard let self else { return }
            self.selectedColor = color
            self.activeTextEditor?.updateStyle(color: color, sizeTier: self.selectedSizeTier)
        }
        toolbarView.onSelectSizeTier = { [weak self] tier in
            guard let self else { return }
            self.selectedSizeTier = tier
            self.activeTextEditor?.updateStyle(color: self.selectedColor, sizeTier: tier)
        }
        toolbarView.onUndo = { [weak self] in self?.performUndo() }
        toolbarView.onRedo = { [weak self] in self?.performRedo() }
        toolbarView.onOCR = { [weak self] in self?.finishWithOCR() }
        toolbarView.onCancel = { [weak self] in self?.onFinish?(.cancel) }
        toolbarView.onSave = { [weak self] in self?.finishWithSave() }
        toolbarView.onCopyOnly = { [weak self] in self?.finishWithCopyOnly() }
        toolbarView.onPinToTop = { [weak self] in self?.finishWithPinAndCopy() }
        addSubview(toolbarView)
    }

    // MARK: - Tracking & Cursors

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if case .idle = mode {
            updateHoveredWindow(at: pt)
        }
        updateCursor(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        if case .idle = mode, hoveredWindowRect != nil {
            hoveredWindowRect = nil
            needsDisplay = true
        }
    }

    private func updateCursorForCurrentMouse() {
        guard let window else { return }
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateCursor(at: pt)
    }

    private func updateCursor(at pt: CGPoint) {
        if !modeBarView.isHidden && modeBarView.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if let editor = activeTextEditor, editor.frame.contains(pt) {
            return
        }

        switch mode {
        case .idle:
            if captureMode == .window && hoveredWindowRect != nil {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.crosshair.set()
            }

        case .creatingSelection:
            NSCursor.crosshair.set()

        case .editing:
            let visualRect = activeVisualSelectionRect
            let imgPt = viewToImagePoint(pt)
            if !isFullscreenCanvasMode, let handle = hitTestHandle(at: pt) {
                cursor(for: handle).set()
            } else if activeTool == nil {
                if visualRect.contains(pt) {
                    if isFullscreenCanvasMode {
                        if hitTestTextAnnotation(at: imgPt) != nil {
                            NSCursor.openHand.set()
                        } else {
                            NSCursor.arrow.set()
                        }
                    } else {
                        NSCursor.openHand.set()
                    }
                } else {
                    NSCursor.arrow.set()
                }
            } else if visualRect.contains(pt) {
                if activeTool == .text {
                    if hitTestTextAnnotation(at: imgPt) != nil {
                        NSCursor.openHand.set()
                    } else {
                        NSCursor.iBeam.set()
                    }
                } else {
                    NSCursor.crosshair.set()
                }
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private func cursor(for handle: Handle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            return .crosshair
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let snapshot,
              let mosaicCache else { return }

        // Fullscreen Canvas Mode: centered 95% floating canvas over a dark matte surround with crisp frame
        if isFullscreenCanvasMode && hasActiveSelection {
            let canvasRect = imageToViewRect(bounds)

            // 1. Dark surround framing the 95% floating fullscreen canvas
            ctx.saveGState()
            ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.94).cgColor)
            ctx.fill(bounds)
            ctx.restoreGState()

            // 2. Soft ambient elevation shadow behind the floating canvas
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 24, color: NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(canvasRect)
            ctx.restoreGState()

            // 3. Draw full-resolution Retina screenshot + annotations mapped cleanly via canvasVisualScale
            ctx.saveGState()
            ctx.clip(to: canvasRect)
            ctx.translateBy(x: canvasRect.minX, y: canvasRect.minY)
            ctx.scaleBy(x: canvasVisualScale, y: canvasVisualScale)
            ctx.interpolationQuality = .high
            ctx.draw(snapshot.image, in: bounds)
            AnnotationRenderer.draw(
                items: annotations,
                in: ctx,
                displayBounds: bounds,
                mosaicCache: mosaicCache
            )
            if let current = inProgressAnnotation {
                AnnotationRenderer.draw(
                    item: current,
                    in: ctx,
                    displayBounds: bounds,
                    mosaicCache: mosaicCache
                )
            }
            ctx.restoreGState()

            // 4. Crisp luminous border around the 95% canvas + Retina pixel size HUD
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.88).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(canvasRect)
            ctx.restoreGState()

            drawPixelSizeHUD(for: canvasRect, logicalSize: bounds.size, in: ctx)
            return
        }

        // 1. Frozen full-resolution Retina desktop image
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(snapshot.image, in: bounds)
        ctx.restoreGState()

        // 2. Render committed & in-progress annotations clipped to selectionRect (below veil so borders stay crisp)
        if hasActiveSelection {
            ctx.saveGState()
            ctx.clip(to: selectionRect)
            AnnotationRenderer.draw(
                items: annotations,
                in: ctx,
                displayBounds: bounds,
                mosaicCache: mosaicCache
            )
            if let current = inProgressAnnotation {
                AnnotationRenderer.draw(
                    item: current,
                    in: ctx,
                    displayBounds: bounds,
                    mosaicCache: mosaicCache
                )
            }
            ctx.restoreGState()
        }

        // 3. 42% dark dimming veil with 100%-bright even-odd cutout for selectionRect (or hovered window)
        let activeCutoutRect: CGRect? = hasActiveSelection ? selectionRect : hoveredWindowRect
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addRect(bounds)
        if let cutout = activeCutoutRect {
            ctx.addRect(cutout)
        }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 4A. Hovered window auto-snap contour preview while idle (before finalizing selection)
        if !hasActiveSelection, let hoverRect = hoveredWindowRect {
            let strokeRect = hoverRect.insetBy(dx: 1.0, dy: 1.0)
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.32).cgColor)
            ctx.setLineWidth(5.0)
            ctx.stroke(strokeRect)

            ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.96).cgColor)
            ctx.setLineWidth(2.0)
            ctx.stroke(strokeRect)

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(0.75)
            ctx.stroke(strokeRect.insetBy(dx: 1.25, dy: 1.25))
            ctx.restoreGState()

            drawPixelSizeHUD(for: hoverRect, in: ctx)
            return
        }

        // 4B. Selection crisp 1.5px luminous border, 8 handles, and top-left Retina pixel size pill
        guard hasActiveSelection else { return }

        // Subtle dark outer hairline so the bright border pops even against pure white windows
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(2.6)
        ctx.stroke(selectionRect)

        // Crisp 1.5px luminous border
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(selectionRect)
        ctx.restoreGState()

        // 8 control handles (shown in editing mode)
        if case .editing = mode {
            drawHandles(in: ctx)
        }

        // Real-time Retina pixel dimension badge at top-left of selection
        drawPixelSizeHUD(for: selectionRect, in: ctx)
    }

    private func drawHandles(in ctx: CGContext) {
        let radius: CGFloat = 4.2
        ctx.saveGState()
        for handle in Handle.allCases {
            let center = point(for: handle, in: selectionRect)
            let dotRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: dotRect)

            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: dotRect)
        }
        ctx.restoreGState()
    }

    private func drawPixelSizeHUD(for targetRect: CGRect, logicalSize: CGSize? = nil, in ctx: CGContext) {
        let sizeForPixels = logicalSize ?? targetRect.size
        let pixelW = max(1, Int(round(sizeForPixels.width * displayScale)))
        let pixelH = max(1, Int(round(sizeForPixels.height * displayScale)))
        let text = "\(pixelW) × \(pixelH)"

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let pillW = ceil(textSize.width + 16)
        let pillH: CGFloat = 22.0

        let hudX = max(bounds.minX + 8, min(targetRect.minX, bounds.maxX - pillW - 8))
        let preferredY = targetRect.maxY + 8
        let hudY = (preferredY + pillH <= bounds.maxY - 6)
            ? preferredY
            : max(bounds.minY + 8, targetRect.maxY - pillH - 8)

        let pillRect = CGRect(x: floor(hudX), y: floor(hudY), width: pillW, height: pillH)
        let path = CGPath(roundedRect: pillRect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.74).cgColor)
        ctx.addPath(path)
        ctx.fillPath()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(path)
        ctx.strokePath()

        let textRect = CGRect(
            x: pillRect.minX + 8,
            y: pillRect.minY + floor((pillH - textSize.height) * 0.5) - 0.5,
            width: textSize.width + 2,
            height: textSize.height + 2
        )
        (text as NSString).draw(in: textRect, withAttributes: attrs)
        ctx.restoreGState()
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        // Ignore clicks meant for mode capsule or toolbar buttons
        if !modeBarView.isHidden && modeBarView.frame.contains(pt) {
            return
        }
        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            return
        }

        // If user clicks outside active text editor, commit the text first
        if let editor = activeTextEditor {
            if editor.frame.contains(pt) {
                return
            }
            commitTextEditorIfNeeded()
            let visualRect = activeVisualSelectionRect
            let imgPt = clampPoint(viewToImagePoint(pt), to: selectionRect)
            // If we were in text mode and clicked inside selection, immediately open a new text editor at the clicked spot
            if activeTool == .text, visualRect.contains(pt), (isFullscreenCanvasMode || hitTestHandle(at: pt) == nil) {
                if let textIndex = hitTestTextAnnotation(at: imgPt) {
                    let item = annotations[textIndex]
                    activeDrag = .moveTextAnnotation(
                        index: textIndex,
                        grabOffset: CGPoint(x: imgPt.x - item.startPoint.x, y: imgPt.y - item.startPoint.y)
                    )
                    return
                }
                beginTextEditor(atViewPoint: pt)
                return
            }
            return
        }

        switch mode {
        case .idle:
            onActivateDisplay?()
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(self)
            pendingClickWindowRect = hoveredWindowRect ?? hitTestWindow(at: pt)
            mode = .creatingSelection(anchor: pt)
            selectionRect = .zero
            toolbarView.isHidden = true
            needsDisplay = true

        case .creatingSelection:
            break

        case .editing:
            let visualRect = activeVisualSelectionRect
            let imgPt = clampPoint(viewToImagePoint(pt), to: selectionRect)

            // 1. Allow resizing via the 8 handles (normal region/window selection)
            if !isFullscreenCanvasMode, let handle = hitTestHandle(at: pt) {
                activeDrag = .resizeSelection(handle: handle)
                return
            }

            // 2. Double-click inside selection/canvas (no active annotation tool & not editing text) -> copy & exit immediately
            if event.clickCount == 2 && activeTool == nil && activeTextEditor == nil && visualRect.contains(pt) {
                activeDrag = .none
                finishWithCopyOnly()
                return
            }

            // 3. Active annotation tool inside selection/canvas
            if let tool = activeTool, visualRect.contains(pt) {
                if tool == .text {
                    if let textIndex = hitTestTextAnnotation(at: imgPt) {
                        let item = annotations[textIndex]
                        activeDrag = .moveTextAnnotation(
                            index: textIndex,
                            grabOffset: CGPoint(x: imgPt.x - item.startPoint.x, y: imgPt.y - item.startPoint.y)
                        )
                    } else {
                        beginTextEditor(atViewPoint: pt)
                    }
                    return
                }

                activeDrag = .drawingAnnotation
                inProgressAnnotation = AnnotationItem(
                    tool: tool,
                    color: selectedColor,
                    sizeTier: selectedSizeTier,
                    startPoint: imgPt,
                    endPoint: imgPt,
                    points: (tool == .freehand || tool == .mosaic) ? [imgPt] : []
                )
                dodgeFullscreenToolbarIfNeeded(forViewPoint: pt)
                needsDisplay = true
                return
            }

            // 4. No tool selected -> drag committed text if clicking directly on text, else move selection box (region/window only)
            if activeTool == nil && visualRect.contains(pt) {
                if let textIndex = hitTestTextAnnotation(at: imgPt) {
                    let item = annotations[textIndex]
                    activeDrag = .moveTextAnnotation(
                        index: textIndex,
                        grabOffset: CGPoint(x: imgPt.x - item.startPoint.x, y: imgPt.y - item.startPoint.y)
                    )
                    NSCursor.closedHand.set()
                } else if !isFullscreenCanvasMode {
                    activeDrag = .moveSelection(lastPoint: pt)
                    NSCursor.closedHand.set()
                }
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        // Never interrupt active text input
        guard activeTextEditor == nil else { return }

        let pt = convert(event.locationInWindow, from: nil)

        switch mode {
        case .idle:
            // Stage 1: No selection yet -> exit screenshot immediately
            onFinish?(.cancel)

        case .creatingSelection:
            // Mid-drag right-click -> abort drag and return to idle freeze
            mode = .idle
            selectionRect = .zero
            pendingClickWindowRect = nil
            modeBarView.isHidden = false
            updateHoveredWindow(at: pt)
            needsDisplay = true
            updateCursor(at: pt)

        case .editing:
            if annotations.isEmpty && inProgressAnnotation == nil {
                // Stage 2: Selection exists with 0 annotations -> clear selection & return to frozen screen
                stopCanvasScaleAnimation()
                isFullscreenCanvasMode = false
                fullscreenToolbarDock = .bottom
                lastToolbarDodgeTime = 0
                canvasVisualScale = 1.0
                mode = .idle
                selectionRect = .zero
                activeDrag = .none
                activeTool = nil
                toolbarView.setActiveTool(nil)
                toolbarView.updateUndoRedo(canUndo: false, canRedo: false)
                toolbarView.isHidden = true
                modeBarView.isHidden = false
                updateHoveredWindow(at: pt)
                needsDisplay = true
                updateCursor(at: pt)
            }
            // Stage 3: At least one annotation exists -> right-click intentionally does nothing (use Esc or toolbar ×)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))

        switch mode {
        case .creatingSelection(let anchor):
            if captureMode == .window {
                // In explicit Window mode, keep snapping to the window under cursor rather than dragging a custom region
                let hovered = hitTestWindow(at: pt)
                pendingClickWindowRect = hovered
                if hovered != hoveredWindowRect {
                    hoveredWindowRect = hovered
                    needsDisplay = true
                }
                return
            }

            // In default Smart Region mode: dragging >= 6pt switches from window-snap click to custom region box
            if hypot(pt.x - anchor.x, pt.y - anchor.y) >= 6.0 {
                pendingClickWindowRect = nil
                hoveredWindowRect = nil
                modeBarView.isHidden = true
                selectionRect = rectBetween(anchor, pt)
                needsDisplay = true
            }

        case .editing:
            switch activeDrag {
            case .none:
                break

            case .moveSelection(let lastPoint):
                let dx = pt.x - lastPoint.x
                let dy = pt.y - lastPoint.y
                var moved = selectionRect.offsetBy(dx: dx, dy: dy)
                moved.origin.x = max(bounds.minX, min(moved.origin.x, bounds.maxX - moved.width))
                moved.origin.y = max(bounds.minY, min(moved.origin.y, bounds.maxY - moved.height))
                selectionRect = moved
                activeDrag = .moveSelection(lastPoint: pt)
                repositionToolbar()
                needsDisplay = true

            case .resizeSelection(let handle):
                selectionRect = resizedRect(selectionRect, handle: handle, to: pt)
                repositionToolbar()
                needsDisplay = true

            case .drawingAnnotation:
                guard var item = inProgressAnnotation else { return }
                let clamped = clampPoint(viewToImagePoint(pt), to: selectionRect)
                switch item.tool {
                case .rectangle, .ellipse:
                    if event.modifierFlags.contains(.shift) {
                        let dx = clamped.x - item.startPoint.x
                        let dy = clamped.y - item.startPoint.y
                        let side = max(abs(dx), abs(dy))
                        let sx: CGFloat = dx >= 0 ? 1 : -1
                        let sy: CGFloat = dy >= 0 ? 1 : -1
                        item.endPoint = clampPoint(
                            CGPoint(x: item.startPoint.x + sx * side, y: item.startPoint.y + sy * side),
                            to: selectionRect
                        )
                    } else {
                        item.endPoint = clamped
                    }
                case .arrow:
                    item.endPoint = clamped
                case .freehand, .mosaic:
                    if let last = item.points.last {
                        if hypot(clamped.x - last.x, clamped.y - last.y) >= 1.5 {
                            item.points.append(clamped)
                        }
                    } else {
                        item.points.append(clamped)
                    }
                case .text:
                    break
                }
                inProgressAnnotation = item
                dodgeFullscreenToolbarIfNeeded(forViewPoint: pt)
                needsDisplay = true

            case .moveTextAnnotation(let index, let grabOffset):
                guard index >= 0 && index < annotations.count else { return }
                let imgPt = viewToImagePoint(pt)
                var updated = annotations[index]
                let newX = max(selectionRect.minX + 4, min(imgPt.x - grabOffset.x, selectionRect.maxX - 24))
                let newY = max(selectionRect.minY + 24, min(imgPt.y - grabOffset.y, selectionRect.maxY - 4))
                updated.startPoint = CGPoint(x: newX, y: newY)
                annotations[index] = updated
                dodgeFullscreenToolbarIfNeeded(forViewPoint: pt)
                needsDisplay = true
            }

        case .idle:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        switch mode {
        case .creatingSelection:
            if let snapWindowRect = pendingClickWindowRect {
                // Single click on a hovered window (works in both Smart Region mode and Window mode)
                enterEditingMode(with: snapWindowRect)
            } else if selectionRect.width >= 8 && selectionRect.height >= 8 {
                enterEditingMode(with: selectionRect)
            } else {
                // Accidental tiny click on empty desktop without drag -> stay idle cleanly
                mode = .idle
                selectionRect = .zero
                pendingClickWindowRect = nil
                toolbarView.isHidden = true
                modeBarView.isHidden = false
                updateHoveredWindow(at: pt)
                needsDisplay = true
                updateCursorForCurrentMouse()
            }

        case .editing:
            switch activeDrag {
            case .drawingAnnotation:
                if let item = inProgressAnnotation {
                    let isValid: Bool
                    switch item.tool {
                    case .rectangle, .ellipse:
                        isValid = item.normalizedRect.width >= 3 || item.normalizedRect.height >= 3
                    case .arrow:
                        isValid = hypot(item.endPoint.x - item.startPoint.x, item.endPoint.y - item.startPoint.y) >= 5
                    case .freehand, .mosaic:
                        isValid = !item.points.isEmpty
                    case .text:
                        isValid = false
                    }
                    if isValid {
                        pushUndoState()
                        annotations.append(item)
                    }
                }
                inProgressAnnotation = nil
                needsDisplay = true

            case .moveTextAnnotation:
                break

            case .moveSelection, .resizeSelection, .none:
                break
            }
            activeDrag = .none
            updateCursorForCurrentMouse()

        case .idle:
            break
        }
    }

    // MARK: - Inline Text Editor (Chinese IME Safe + Draggable)

    private func beginTextEditor(atViewPoint point: CGPoint) {
        commitTextEditorIfNeeded()

        let editorScale: CGFloat = isFullscreenCanvasMode ? canvasVisualScale : 1.0
        let editor = InlineAnnotationTextEditor(
            clickPoint: point,
            color: selectedColor,
            sizeTier: selectedSizeTier,
            constrainBounds: activeVisualSelectionRect,
            displayZoom: editorScale
        )
        editor.onCommit = { [weak self] in
            self?.commitTextEditorIfNeeded()
        }
        editor.onCancel = { [weak self] in
            self?.dismissTextEditor(commit: false)
        }
        editor.onFrameDidChange = { [weak self] editorFrame in
            self?.dodgeFullscreenToolbarIfNeeded(forViewRect: editorFrame)
        }
        addSubview(editor)
        activeTextEditor = editor
        dodgeFullscreenToolbarIfNeeded(forViewPoint: point, orRect: editor.frame)
        editor.focusTextView()
    }

    func commitTextEditorIfNeeded() {
        dismissTextEditor(commit: true)
    }

    private func dismissTextEditor(commit: Bool) {
        guard let editor = activeTextEditor else { return }
        activeTextEditor = nil

        let trimmed = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchorInImage = clampPoint(viewToImagePoint(editor.viewTopLeftAnchor), to: selectionRect)
        let color = editor.annotationColor
        let sizeTier = editor.sizeTier

        editor.removeFromSuperview()
        window?.makeFirstResponder(self)

        if commit && !trimmed.isEmpty {
            pushUndoState()
            let item = AnnotationItem(
                tool: .text,
                color: color,
                sizeTier: sizeTier,
                startPoint: anchorInImage,
                text: trimmed
            )
            annotations.append(item)
            needsDisplay = true
        }
    }

    // MARK: - Undo / Redo

    private func pushUndoState() {
        undoSnapshots.append(annotations)
        redoStack.removeAll()
        toolbarView.updateUndoRedo(canUndo: !undoSnapshots.isEmpty, canRedo: false)
    }

    func performUndo() {
        commitTextEditorIfNeeded()
        guard let previous = undoSnapshots.popLast() else { return }
        redoStack.append(annotations)
        annotations = previous
        toolbarView.updateUndoRedo(canUndo: !undoSnapshots.isEmpty, canRedo: !redoStack.isEmpty)
        needsDisplay = true
    }

    func performRedo() {
        commitTextEditorIfNeeded()
        guard let next = redoStack.popLast() else { return }
        undoSnapshots.append(annotations)
        annotations = next
        toolbarView.updateUndoRedo(canUndo: !undoSnapshots.isEmpty, canRedo: !redoStack.isEmpty)
        needsDisplay = true
    }

    // MARK: - Finish Actions

    func finishWithPinAndCopy() {
        commitTextEditorIfNeeded()
        guard hasActiveSelection,
              let snapshot,
              let composited = renderFinalImage(),
              let baseCrop = AnnotationRenderer.cropBaseImage(
                baseImage: snapshot.image,
                displayBounds: bounds,
                selectionRect: selectionRect,
                scale: displayScale
              ) else { return }

        let localAnnotations = annotations.map {
            $0.translated(by: -selectionRect.minX, dy: -selectionRect.minY)
        }
        let globalScreenRect = CGRect(
            x: displayFrame.minX + selectionRect.minX,
            y: displayFrame.minY + selectionRect.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        onFinish?(
            .pinAndCopy(
                baseImage: baseCrop,
                compositedImage: composited,
                localAnnotations: localAnnotations,
                screenRect: globalScreenRect,
                scale: displayScale,
                initialZoom: isFullscreenCanvasMode ? 0.90 : 1.0
            )
        )
    }

    func finishWithCopyOnly() {
        commitTextEditorIfNeeded()
        guard hasActiveSelection, let image = renderFinalImage() else { return }
        onFinish?(.copyOnly(image: image, scale: displayScale))
    }

    func finishWithSave() {
        commitTextEditorIfNeeded()
        guard hasActiveSelection, let image = renderFinalImage() else { return }
        onFinish?(.savePNG(image: image, scale: displayScale))
    }

    func finishWithOCR() {
        commitTextEditorIfNeeded()
        guard hasActiveSelection, let image = renderFinalImage() else { return }
        let globalScreenRect = CGRect(
            x: displayFrame.minX + selectionRect.minX,
            y: displayFrame.minY + selectionRect.minY,
            width: selectionRect.width,
            height: selectionRect.height
        )
        // Keep the screenshot overlay & selection alive while presenting the OCR result panel above it
        onRequestOCR?(image, globalScreenRect)
    }

    private func renderFinalImage() -> CGImage? {
        guard let snapshot, let mosaicCache else { return nil }
        return AnnotationRenderer.renderCompositeImage(
            baseImage: snapshot.image,
            displayBounds: bounds,
            selectionRect: selectionRect,
            scale: displayScale,
            annotations: annotations,
            mosaicCache: mosaicCache
        )
    }

    // MARK: - Keyboard Handling

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        handleKeyEvent(event)
    }

    func handleKeyEvent(_ event: NSEvent) {
        // When typing inside inline text box, let the text editor own Enter/Esc/IME completely
        if activeTextEditor != nil {
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 53 { // Escape
            onFinish?(.cancel)
            return
        }

        if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty { // Return / Numpad Enter
            if hasActiveSelection {
                finishWithPinAndCopy()
            }
            return
        }

        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z":
                performUndo()
                return
            case "c":
                if hasActiveSelection { finishWithCopyOnly() }
                return
            case "s":
                if hasActiveSelection { finishWithSave() }
                return
            default:
                break
            }
        }

        if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            performRedo()
            return
        }
    }

    // MARK: - Geometry Helpers

    private func repositionToolbar(animated: Bool = false) {
        guard hasActiveSelection else { return }
        if isFullscreenCanvasMode {
            toolbarView.positionForFullscreen(
                dockedAtTop: fullscreenToolbarDock == .top,
                in: bounds,
                topSafeInset: topSafeInset,
                animated: animated
            )
        } else {
            toolbarView.positionRelative(to: activeVisualSelectionRect, in: bounds)
        }
    }

    /// Smoothly glides the fullscreen toolbar between bottom-center and top-center safe area
    /// ONLY when actively drawing an annotation, dragging text, or placing/typing a text box
    /// within 24pt of the toolbar. Plain mouse hover never triggers dodging.
    private func dodgeFullscreenToolbarIfNeeded(forViewPoint point: CGPoint, orRect rect: CGRect? = nil) {
        guard isFullscreenCanvasMode, !toolbarView.isHidden else { return }
        let now = CACurrentMediaTime()
        guard now - lastToolbarDodgeTime >= Self.toolbarDodgeCooldown else { return }

        let dangerZone = toolbarView.frame.insetBy(dx: -Self.toolbarDodgePadding, dy: -Self.toolbarDodgePadding)
        let overlapsPoint = dangerZone.contains(point)
        let overlapsRect = rect.map { dangerZone.intersects($0) } ?? false
        guard overlapsPoint || overlapsRect else { return }

        lastToolbarDodgeTime = now
        fullscreenToolbarDock = (fullscreenToolbarDock == .bottom) ? .top : .bottom
        repositionToolbar(animated: true)
    }

    private func dodgeFullscreenToolbarIfNeeded(forViewRect rect: CGRect) {
        guard isFullscreenCanvasMode, !toolbarView.isHidden else { return }
        let now = CACurrentMediaTime()
        guard now - lastToolbarDodgeTime >= Self.toolbarDodgeCooldown else { return }

        let dangerZone = toolbarView.frame.insetBy(dx: -Self.toolbarDodgePadding, dy: -Self.toolbarDodgePadding)
        guard dangerZone.intersects(rect) else { return }

        lastToolbarDodgeTime = now
        fullscreenToolbarDock = (fullscreenToolbarDock == .bottom) ? .top : .bottom
        repositionToolbar(animated: true)
    }

    private func point(for handle: Handle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .top: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestHandle(at pt: CGPoint) -> Handle? {
        guard hasActiveSelection else { return nil }
        let hitRadius: CGFloat = 11.0
        for handle in Handle.allCases {
            let center = point(for: handle, in: selectionRect)
            if hypot(pt.x - center.x, pt.y - center.y) <= hitRadius {
                return handle
            }
        }
        return nil
    }

    private func hitTestTextAnnotation(at pt: CGPoint) -> Int? {
        for idx in stride(from: annotations.count - 1, through: 0, by: -1) {
            let item = annotations[idx]
            if item.tool == .text && item.textBoundingRect().insetBy(dx: -6, dy: -6).contains(pt) {
                return idx
            }
        }
        return nil
    }

    private func resizedRect(_ rect: CGRect, handle: Handle, to pt: CGPoint) -> CGRect {
        let minSize: CGFloat = 24.0
        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .left:
            minX = min(pt.x, maxX - minSize)
        case .right:
            maxX = max(pt.x, minX + minSize)
        case .top:
            maxY = max(pt.y, minY + minSize)
        case .bottom:
            minY = min(pt.y, maxY - minSize)
        case .topLeft:
            minX = min(pt.x, maxX - minSize)
            maxY = max(pt.y, minY + minSize)
        case .topRight:
            maxX = max(pt.x, minX + minSize)
            maxY = max(pt.y, minY + minSize)
        case .bottomLeft:
            minX = min(pt.x, maxX - minSize)
            minY = min(pt.y, maxY - minSize)
        case .bottomRight:
            maxX = max(pt.x, minX + minSize)
            minY = min(pt.y, maxY - minSize)
        }

        return CGRect(
            x: floor(max(bounds.minX, minX)),
            y: floor(max(bounds.minY, minY)),
            width: ceil(min(bounds.maxX, maxX) - max(bounds.minX, minX)),
            height: ceil(min(bounds.maxY, maxY) - max(bounds.minY, minY))
        )
    }

    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func clampToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: max(bounds.minX, min(pt.x, bounds.maxX)),
            y: max(bounds.minY, min(pt.y, bounds.maxY))
        )
    }

    private func clampPoint(_ pt: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: max(rect.minX, min(pt.x, rect.maxX)),
            y: max(rect.minY, min(pt.y, rect.maxY))
        )
    }
}
