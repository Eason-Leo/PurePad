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
            scale: CGFloat
        )
        case copyOnly(image: CGImage, scale: CGFloat)
        case savePNG(image: CGImage, scale: CGFloat)
        case cancel
    }

    var onActivateDisplay: (() -> Void)?
    var onRequestOCR: ((CGImage, CGRect) -> Void)?
    var onFinish: ((FinishAction) -> Void)?

    private var snapshot: CapturedDisplaySnapshot?
    private let displayFrame: CGRect
    private let displayScale: CGFloat
    private var mosaicCache: MosaicImageCache?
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
    private var selectionRect: CGRect = .zero
    private var activeDrag: ActiveDrag = .none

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
        self.displayScale = snapshot.scale
        self.mosaicCache = MosaicImageCache(baseImage: snapshot.image, scale: snapshot.scale)
        super.init(frame: CGRect(origin: .zero, size: snapshot.frame.size))
        wantsLayer = true
        setupToolbar()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func cleanupResources() {
        dismissTextEditor(commit: false)
        mosaicCache?.clear()
        mosaicCache = nil
        snapshot = nil
        annotations.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        inProgressAnnotation = nil
    }

    /// Resets this display back to clean idle veil when the user starts selecting on another monitor.
    func clearSelectionFromOtherDisplay() {
        dismissTextEditor(commit: false)
        mode = .idle
        selectionRect = .zero
        activeDrag = .none
        inProgressAnnotation = nil
        annotations.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        toolbarView.isHidden = true
        needsDisplay = true
    }

    var hasActiveSelection: Bool {
        selectionRect.width >= 4 && selectionRect.height >= 4
    }

    var isEditingText: Bool {
        activeTextEditor != nil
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
        updateCursor(at: pt)
    }

    private func updateCursorForCurrentMouse() {
        guard let window else { return }
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateCursor(at: pt)
    }

    private func updateCursor(at pt: CGPoint) {
        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if let editor = activeTextEditor, editor.frame.contains(pt) {
            return
        }

        switch mode {
        case .idle, .creatingSelection:
            NSCursor.crosshair.set()

        case .editing:
            if let handle = hitTestHandle(at: pt) {
                cursor(for: handle).set()
            } else if activeTool == nil {
                if selectionRect.contains(pt) {
                    NSCursor.openHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            } else if selectionRect.contains(pt) {
                if activeTool == .text {
                    if hitTestTextAnnotation(at: pt) != nil {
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

        // 3. 42% dark dimming veil with 100%-bright even-odd cutout for selectionRect
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addRect(bounds)
        if hasActiveSelection {
            ctx.addRect(selectionRect)
        }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 4. Selection crisp 1.5px luminous border, 8 handles, and top-left Retina pixel size pill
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
        drawPixelSizeHUD(in: ctx)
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

    private func drawPixelSizeHUD(in ctx: CGContext) {
        let pixelW = max(1, Int(round(selectionRect.width * displayScale)))
        let pixelH = max(1, Int(round(selectionRect.height * displayScale)))
        let text = "\(pixelW) × \(pixelH)"

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let pillW = ceil(textSize.width + 16)
        let pillH: CGFloat = 22.0

        let hudX = max(bounds.minX + 8, min(selectionRect.minX, bounds.maxX - pillW - 8))
        let preferredY = selectionRect.maxY + 8
        let hudY = (preferredY + pillH <= bounds.maxY - 6)
            ? preferredY
            : max(bounds.minY + 8, selectionRect.maxY - pillH - 8)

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

        // Ignore clicks meant for toolbar buttons
        if !toolbarView.isHidden && toolbarView.frame.contains(pt) {
            return
        }

        // If user clicks outside active text editor, commit the text first
        if let editor = activeTextEditor {
            if editor.frame.contains(pt) {
                return
            }
            commitTextEditorIfNeeded()
            // If we were in text mode and clicked inside selection, immediately open a new text editor at the clicked spot
            if activeTool == .text, selectionRect.contains(pt), hitTestHandle(at: pt) == nil {
                if let textIndex = hitTestTextAnnotation(at: pt) {
                    let item = annotations[textIndex]
                    activeDrag = .moveTextAnnotation(
                        index: textIndex,
                        grabOffset: CGPoint(x: pt.x - item.startPoint.x, y: pt.y - item.startPoint.y)
                    )
                    return
                }
                beginTextEditor(at: pt)
                return
            }
            return
        }

        switch mode {
        case .idle:
            onActivateDisplay?()
            window?.makeKeyAndOrderFront(nil)
            mode = .creatingSelection(anchor: pt)
            selectionRect = CGRect(origin: pt, size: .zero)
            toolbarView.isHidden = true
            needsDisplay = true

        case .creatingSelection:
            break

        case .editing:
            // 1. Always allow resizing via the 8 handles
            if let handle = hitTestHandle(at: pt) {
                activeDrag = .resizeSelection(handle: handle)
                return
            }

            // 2. Active annotation tool inside selection
            if let tool = activeTool, selectionRect.contains(pt) {
                if tool == .text {
                    if let textIndex = hitTestTextAnnotation(at: pt) {
                        let item = annotations[textIndex]
                        activeDrag = .moveTextAnnotation(
                            index: textIndex,
                            grabOffset: CGPoint(x: pt.x - item.startPoint.x, y: pt.y - item.startPoint.y)
                        )
                    } else {
                        beginTextEditor(at: pt)
                    }
                    return
                }

                activeDrag = .drawingAnnotation
                inProgressAnnotation = AnnotationItem(
                    tool: tool,
                    color: selectedColor,
                    sizeTier: selectedSizeTier,
                    startPoint: pt,
                    endPoint: pt,
                    points: (tool == .freehand || tool == .mosaic) ? [pt] : []
                )
                needsDisplay = true
                return
            }

            // 3. No tool selected -> drag committed text if clicking directly on text, else move selection box
            if activeTool == nil && selectionRect.contains(pt) {
                if let textIndex = hitTestTextAnnotation(at: pt) {
                    let item = annotations[textIndex]
                    activeDrag = .moveTextAnnotation(
                        index: textIndex,
                        grabOffset: CGPoint(x: pt.x - item.startPoint.x, y: pt.y - item.startPoint.y)
                    )
                    NSCursor.closedHand.set()
                } else {
                    activeDrag = .moveSelection(lastPoint: pt)
                    NSCursor.closedHand.set()
                }
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))

        switch mode {
        case .creatingSelection(let anchor):
            selectionRect = rectBetween(anchor, pt)
            needsDisplay = true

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
                let clamped = clampPoint(pt, to: selectionRect)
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
                needsDisplay = true

            case .moveTextAnnotation(let index, let grabOffset):
                guard index >= 0 && index < annotations.count else { return }
                var updated = annotations[index]
                let newX = max(selectionRect.minX + 4, min(pt.x - grabOffset.x, selectionRect.maxX - 24))
                let newY = max(selectionRect.minY + 24, min(pt.y - grabOffset.y, selectionRect.maxY - 4))
                updated.startPoint = CGPoint(x: newX, y: newY)
                annotations[index] = updated
                needsDisplay = true
            }

        case .idle:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch mode {
        case .creatingSelection:
            if selectionRect.width < 8 || selectionRect.height < 8 {
                // Accidental tiny click without drag -> stay idle cleanly
                mode = .idle
                selectionRect = .zero
                toolbarView.isHidden = true
            } else {
                selectionRect = CGRect(
                    x: floor(selectionRect.minX),
                    y: floor(selectionRect.minY),
                    width: ceil(selectionRect.width),
                    height: ceil(selectionRect.height)
                )
                mode = .editing
                toolbarView.isHidden = false
                repositionToolbar()
            }
            needsDisplay = true
            updateCursorForCurrentMouse()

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

    private func beginTextEditor(at point: CGPoint) {
        commitTextEditorIfNeeded()

        let editor = InlineAnnotationTextEditor(
            clickPoint: point,
            color: selectedColor,
            sizeTier: selectedSizeTier,
            constrainBounds: selectionRect
        )
        editor.onCommit = { [weak self] in
            self?.commitTextEditorIfNeeded()
        }
        editor.onCancel = { [weak self] in
            self?.dismissTextEditor(commit: false)
        }
        addSubview(editor)
        activeTextEditor = editor
        editor.focusTextView()
    }

    func commitTextEditorIfNeeded() {
        dismissTextEditor(commit: true)
    }

    private func dismissTextEditor(commit: Bool) {
        guard let editor = activeTextEditor else { return }
        activeTextEditor = nil

        let trimmed = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = editor.logicalTopLeftAnchor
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
                startPoint: anchor,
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
                scale: displayScale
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

    private func repositionToolbar() {
        guard hasActiveSelection else { return }
        toolbarView.positionRelative(to: selectionRect, in: bounds)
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
