import AppKit
import QuartzCore
import UniformTypeIdentifiers

/// Always-on-top borderless floating screenshot pin window with:
/// - Smooth mouse drag & scroll-wheel / trackpad-pinch zoom
/// - Clean borderless appearance when idle; hover-revealed Liquid Glass mini bar (Edit / OCR / Copy / Save / Close)
/// - In-place re-editing (via hover Edit button, right-click menu, or double-click) with full 6 tools + Undo/Redo
/// - Right-click context menu & Esc-to-close (no double-click close)
/// - Complete memory release upon close
@MainActor
final class PinnedImageWindow: NSWindow {
    var onDidClose: ((PinnedImageWindow) -> Void)?
    var onRequestOCR: ((CGImage, CGRect) -> Void)?

    private let pinContentView: PinnedImageContentView
    private let originalSize: CGSize
    private var currentZoom: CGFloat = 1.0

    // Transient edit-mode floating toolbar child window (created only while editing, freed immediately on exit)
    private var editToolbarWindow: PinnedEditToolbarWindow?
    private var hasReleasedResources = false

    init(
        baseImage: CGImage,
        compositedImage: CGImage,
        annotations: [AnnotationItem],
        screenRect: CGRect,
        scale: CGFloat,
        initialZoom: CGFloat = 1.0
    ) {
        self.originalSize = screenRect.size
        let clampedInitialZoom = max(0.25, min(1.0, initialZoom))
        self.currentZoom = clampedInitialZoom
        let initialWidth = round(screenRect.width * clampedInitialZoom)
        let initialHeight = round(screenRect.height * clampedInitialZoom)
        let initialWindowRect = CGRect(
            x: round(screenRect.midX - initialWidth * 0.5),
            y: round(screenRect.midY - initialHeight * 0.5),
            width: initialWidth,
            height: initialHeight
        )
        self.pinContentView = PinnedImageContentView(
            baseImage: baseImage,
            compositedImage: compositedImage,
            annotations: annotations,
            logicalSize: screenRect.size,
            scale: scale
        )

        super.init(
            contentRect: initialWindowRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        isMovableByWindowBackground = false

        contentView = pinContentView

        pinContentView.onBeginEdit = { [weak self] in
            self?.enterEditMode()
        }
        pinContentView.onRequestOCR = { [weak self] in
            self?.triggerOCR()
        }
        pinContentView.onCopy = { [weak self] in
            self?.copyImageToPasteboard()
        }
        pinContentView.onSave = { [weak self] in
            self?.saveImageAsPNG()
        }
        pinContentView.onResetZoom = { [weak self] in
            self?.resetToOriginalSize()
        }
        pinContentView.onClose = { [weak self] in
            self?.closeAndRelease()
        }
        pinContentView.onZoomByFactor = { [weak self] factor in
            self?.zoom(byFactor: factor)
        }
        pinContentView.onDragByDelta = { [weak self] dx, dy in
            guard let self else { return }
            var origin = self.frame.origin
            origin.x += dx
            origin.y += dy
            self.setFrameOrigin(origin)
            self.repositionEditToolbarIfVisible()
        }
        pinContentView.onUndoRedoStateChanged = { [weak self] canUndo, canRedo in
            self?.editToolbarWindow?.toolbarView.updateUndoRedo(canUndo: canUndo, canRedo: canRedo)
        }

        setFrame(initialWindowRect, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func close() {
        releaseWindowResourcesIfNeeded()
        super.close()
    }

    override func keyDown(with event: NSEvent) {
        if pinContentView.isEditing {
            if pinContentView.isEditingText {
                super.keyDown(with: event)
                return
            }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53 { // Esc cancels edit session (stays pinned!)
                exitEditMode(commit: false)
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty { // Enter commits edits & copies
                exitEditMode(commit: true)
                return
            }
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
                pinContentView.performUndo()
                return
            }
            if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
                pinContentView.performRedo()
                return
            }
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { // Escape closes focused pinned image when not editing
            closeAndRelease()
            return
        }
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                copyImageToPasteboard()
                return
            case "s":
                saveImageAsPNG()
                return
            case "0":
                resetToOriginalSize()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    // MARK: - In-Place Re-Editing

    func enterEditMode() {
        guard !pinContentView.isEditing else { return }
        makeKeyAndOrderFront(nil)
        pinContentView.beginEditing(zoom: currentZoom)

        let tbWindow = PinnedEditToolbarWindow()
        let tb = tbWindow.toolbarView
        tb.onSelectTool = { [weak self] tool in
            guard let self else { return }
            self.pinContentView.setActiveTool(tool)
            self.repositionEditToolbarIfVisible()
        }
        tb.onSelectColor = { [weak self] color in
            self?.pinContentView.setSelectedColor(color)
        }
        tb.onSelectSizeTier = { [weak self] tier in
            self?.pinContentView.setSelectedSizeTier(tier)
        }
        tb.onUndo = { [weak self] in
            self?.pinContentView.performUndo()
        }
        tb.onRedo = { [weak self] in
            self?.pinContentView.performRedo()
        }
        tb.onOCR = { [weak self] in
            self?.triggerOCR()
        }
        tb.onCancel = { [weak self] in
            self?.exitEditMode(commit: false)
        }
        tb.onPinToTop = { [weak self] in
            self?.exitEditMode(commit: true)
        }
        tb.updateUndoRedo(canUndo: pinContentView.canUndo, canRedo: pinContentView.canRedo)

        editToolbarWindow = tbWindow
        addChildWindow(tbWindow, ordered: .above)
        repositionEditToolbarIfVisible()
        tbWindow.orderFront(nil)
    }

    func exitEditMode(commit: Bool) {
        guard pinContentView.isEditing else { return }

        if let tbWindow = editToolbarWindow {
            removeChildWindow(tbWindow)
            tbWindow.orderOut(nil)
            tbWindow.close()
            editToolbarWindow = nil
        }

        if let updatedImage = pinContentView.endEditing(commit: commit) {
            ScreenshotImageIO.copyToPasteboard(cgImage: updatedImage, scale: pinContentView.backingScale)
        }
        makeFirstResponder(pinContentView)
        NSCursor.arrow.set()
    }

    private func repositionEditToolbarIfVisible() {
        guard let tbWindow = editToolbarWindow else { return }
        let screenFrame = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        tbWindow.positionRelative(to: self.frame, inScreenVisibleFrame: screenFrame)
    }

    // MARK: - Actions

    func triggerOCR() {
        guard let img = pinContentView.currentRenderedImageForExport() else { return }
        onRequestOCR?(img, frame)
    }

    func copyImageToPasteboard() {
        guard let cgImage = pinContentView.currentRenderedImageForExport() else { return }
        ScreenshotImageIO.copyToPasteboard(cgImage: cgImage, scale: pinContentView.backingScale)
        pinContentView.flashCopyFeedback()
    }

    func saveImageAsPNG() {
        guard let cgImage = pinContentView.currentRenderedImageForExport() else { return }
        ScreenshotImageIO.saveAsPNGWithPanel(cgImage: cgImage, scale: pinContentView.backingScale)
    }

    func resetToOriginalSize() {
        applyZoom(1.0)
    }

    func zoom(byFactor factor: CGFloat) {
        applyZoom(currentZoom * factor)
    }

    private func applyZoom(_ proposedZoom: CGFloat) {
        // Avoid zooming while inline text box is open so cursor stays steady
        guard !pinContentView.isEditingText else { return }
        let minByDimension = max(60.0 / max(1.0, originalSize.width), 60.0 / max(1.0, originalSize.height))
        let minZoom = min(1.0, max(0.25, minByDimension))
        let clampedZoom = max(minZoom, min(4.0, proposedZoom))
        guard abs(clampedZoom - currentZoom) > 0.001 else { return }

        currentZoom = clampedZoom
        let newW = round(originalSize.width * currentZoom)
        let newH = round(originalSize.height * currentZoom)

        let oldCenter = CGPoint(x: frame.midX, y: frame.midY)
        let newFrame = CGRect(
            x: round(oldCenter.x - newW * 0.5),
            y: round(oldCenter.y - newH * 0.5),
            width: newW,
            height: newH
        )
        setFrame(newFrame, display: true)
        pinContentView.updateZoom(currentZoom)
        repositionEditToolbarIfVisible()
    }

    func closeAndRelease() {
        releaseWindowResourcesIfNeeded()
        orderOut(nil)
        close()
    }

    private func releaseWindowResourcesIfNeeded() {
        guard !hasReleasedResources else { return }
        hasReleasedResources = true

        if let tbWindow = editToolbarWindow {
            removeChildWindow(tbWindow)
            tbWindow.orderOut(nil)
            tbWindow.close()
            editToolbarWindow = nil
        }
        pinContentView.releaseResources()
        onRequestOCR = nil
        let callback = onDidClose
        onDidClose = nil
        callback?(self)
    }
}

// MARK: - Child Floating Toolbar Window for In-Place Pin Editing

@MainActor
private final class PinnedEditToolbarWindow: NSPanel {
    let toolbarView = ScreenshotToolbarView(mode: .pinEdit)

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        contentView = toolbarView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func positionRelative(to pinFrame: CGRect, inScreenVisibleFrame visible: CGRect) {
        let size = toolbarView.requiredSize()
        let gap: CGFloat = 10.0

        var x = pinFrame.midX - size.width * 0.5
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))

        let belowY = pinFrame.minY - gap - size.height
        let aboveY = pinFrame.maxY + gap
        let y: CGFloat
        if belowY >= visible.minY + 8 {
            y = belowY
            toolbarView.setStyleBarBelowMain(true)
        } else if aboveY + size.height <= visible.maxY - 8 {
            y = aboveY
            toolbarView.setStyleBarBelowMain(false)
        } else {
            y = max(visible.minY + 8, pinFrame.minY + 8)
            toolbarView.setStyleBarBelowMain(false)
        }

        let targetFrame = CGRect(x: floor(x), y: floor(y), width: ceil(size.width), height: ceil(size.height))
        setFrame(targetFrame, display: true)
        toolbarView.frame = CGRect(origin: .zero, size: targetFrame.size)
        toolbarView.needsLayout = true
    }
}

// MARK: - Pinned Image Content View (Normal + In-Place Annotation Canvas)

@MainActor
private final class PinnedImageContentView: NSView {
    var onBeginEdit: (() -> Void)?
    var onRequestOCR: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onResetZoom: (() -> Void)?
    var onClose: (() -> Void)?
    var onZoomByFactor: ((CGFloat) -> Void)?
    var onDragByDelta: ((CGFloat, CGFloat) -> Void)?
    var onUndoRedoStateChanged: ((Bool, Bool) -> Void)?

    private var baseImage: CGImage?
    private var compositedImage: CGImage?
    private let logicalSize: CGSize
    let backingScale: CGFloat

    private(set) var isEditing: Bool = false
    private var currentZoom: CGFloat = 1.0

    // Annotation state in logical unzoomed coordinates (0, 0, logicalSize.width, logicalSize.height)
    private var annotations: [AnnotationItem]
    private var savedAnnotationsBeforeEdit: [AnnotationItem] = []
    private var undoSnapshots: [[AnnotationItem]] = []
    private var redoStack: [[AnnotationItem]] = []
    private var activeTool: AnnotationTool?
    private var selectedColor: AnnotationColor = .red
    private var selectedSizeTier: AnnotationSizeTier = .medium
    private var inProgressAnnotation: AnnotationItem?
    private var mosaicCache: MosaicImageCache?
    private var activeTextEditor: InlineAnnotationTextEditor?

    private enum EditDrag {
        case none
        case moveWindow(lastScreenPoint: CGPoint)
        case drawing
        case moveText(index: Int, grabOffsetLogical: CGPoint)
    }
    private var editDrag: EditDrag = .none
    private var lastNormalDragScreenPoint: CGPoint?

    // Idle hover Liquid Glass mini action capsule
    private let hoverBarGlass = NSGlassEffectView()
    private let hoverBarSlot = PinHoverSlotView()
    private let editBtn = PinMiniButton(symbolName: "pencil", tooltip: "重新标注（也可双击贴图）")
    private let ocrBtn = PinMiniButton(symbolName: "text.viewfinder", tooltip: "识别文字 (OCR)")
    private let copyBtn = PinMiniButton(symbolName: "doc.on.doc", tooltip: "复制图片 (⌘C)")
    private let saveBtn = PinMiniButton(symbolName: "square.and.arrow.down", tooltip: "保存为 PNG (⌘S)")
    private let closeBtn = PinMiniButton(symbolName: "xmark", tooltip: "关闭贴图 (Esc)")

    private var trackingArea: NSTrackingArea?

    var isEditingText: Bool { activeTextEditor != nil }
    var canUndo: Bool { !undoSnapshots.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(
        baseImage: CGImage,
        compositedImage: CGImage,
        annotations: [AnnotationItem],
        logicalSize: CGSize,
        scale: CGFloat
    ) {
        self.baseImage = baseImage
        self.compositedImage = compositedImage
        self.annotations = annotations
        self.logicalSize = logicalSize
        self.backingScale = max(1.0, scale)
        super.init(frame: CGRect(origin: .zero, size: logicalSize))
        wantsLayer = true
        layer?.cornerRadius = 8.0
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        setupHoverBar()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func releaseResources() {
        dismissTextEditor(commit: false)
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        mosaicCache?.clear()
        mosaicCache = nil
        baseImage = nil
        compositedImage = nil
        annotations.removeAll()
        savedAnnotationsBeforeEdit.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        inProgressAnnotation = nil
        onBeginEdit = nil
        onRequestOCR = nil
        onCopy = nil
        onSave = nil
        onResetZoom = nil
        onClose = nil
        onZoomByFactor = nil
        onDragByDelta = nil
        onUndoRedoStateChanged = nil
    }

    func updateZoom(_ zoom: CGFloat) {
        currentZoom = zoom
        needsDisplay = true
    }

    func flashCopyFeedback() {
        copyBtn.showTemporaryCheckmark()
    }

    func currentRenderedImageForExport() -> CGImage? {
        if isEditing {
            commitTextEditorIfNeeded()
            if let baseImage, let cache = mosaicCache {
                let logicalBounds = CGRect(origin: .zero, size: logicalSize)
                return AnnotationRenderer.renderCompositeImage(
                    baseImage: baseImage,
                    displayBounds: logicalBounds,
                    selectionRect: logicalBounds,
                    scale: backingScale,
                    annotations: annotations,
                    mosaicCache: cache
                )
            }
        }
        return compositedImage
    }

    // MARK: - Edit Session Lifecycle

    func beginEditing(zoom: CGFloat) {
        guard !isEditing, let baseImage else { return }
        isEditing = true
        currentZoom = zoom
        savedAnnotationsBeforeEdit = annotations
        undoSnapshots.removeAll()
        redoStack.removeAll()
        // Allow undoing back through existing annotations one-by-one if any exist
        if !annotations.isEmpty {
            for count in 0..<annotations.count {
                undoSnapshots.append(Array(annotations.prefix(count)))
            }
        }
        activeTool = nil
        inProgressAnnotation = nil
        mosaicCache = MosaicImageCache(baseImage: baseImage, scale: backingScale)

        hoverBarGlass.alphaValue = 0.0
        hoverBarGlass.isHidden = true
        layer?.borderWidth = 2.0
        layer?.borderColor = NSColor.controlAccentColor.cgColor

        onUndoRedoStateChanged?(canUndo, canRedo)
        needsDisplay = true
    }

    /// Exits edit mode. When `commit == true`, re-composites full-resolution Retina image and returns it.
    func endEditing(commit: Bool) -> CGImage? {
        guard isEditing else { return nil }
        dismissTextEditor(commit: commit)
        inProgressAnnotation = nil
        activeTool = nil
        editDrag = .none

        var resultImage: CGImage?
        if commit, let baseImage {
            let cache = mosaicCache ?? MosaicImageCache(baseImage: baseImage, scale: backingScale)
            let logicalBounds = CGRect(origin: .zero, size: logicalSize)
            if let rendered = AnnotationRenderer.renderCompositeImage(
                baseImage: baseImage,
                displayBounds: logicalBounds,
                selectionRect: logicalBounds,
                scale: backingScale,
                annotations: annotations,
                mosaicCache: cache
            ) {
                compositedImage = rendered
                resultImage = rendered
            }
        } else {
            annotations = savedAnnotationsBeforeEdit
        }

        isEditing = false
        savedAnnotationsBeforeEdit.removeAll()
        undoSnapshots.removeAll()
        redoStack.removeAll()
        mosaicCache?.clear()
        mosaicCache = nil

        hoverBarGlass.isHidden = false
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        needsDisplay = true
        return resultImage
    }

    func setActiveTool(_ tool: AnnotationTool?) {
        commitTextEditorIfNeeded()
        activeTool = tool
        updateCursorForCurrentMouse()
    }

    func setSelectedColor(_ color: AnnotationColor) {
        selectedColor = color
        activeTextEditor?.updateStyle(color: color, sizeTier: selectedSizeTier)
    }

    func setSelectedSizeTier(_ tier: AnnotationSizeTier) {
        selectedSizeTier = tier
        activeTextEditor?.updateStyle(color: selectedColor, sizeTier: tier)
    }

    func performUndo() {
        commitTextEditorIfNeeded()
        guard let previous = undoSnapshots.popLast() else { return }
        redoStack.append(annotations)
        annotations = previous
        onUndoRedoStateChanged?(canUndo, canRedo)
        needsDisplay = true
    }

    func performRedo() {
        commitTextEditorIfNeeded()
        guard let next = redoStack.popLast() else { return }
        undoSnapshots.append(annotations)
        annotations = next
        onUndoRedoStateChanged?(canUndo, canRedo)
        needsDisplay = true
    }

    private func pushUndoState() {
        undoSnapshots.append(annotations)
        redoStack.removeAll()
        onUndoRedoStateChanged?(canUndo, canRedo)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.interpolationQuality = .high

        if isEditing, let baseImage, let cache = mosaicCache {
            // Render live base + annotations scaled cleanly by currentZoom
            ctx.scaleBy(x: currentZoom, y: currentZoom)
            let logicalBounds = CGRect(origin: .zero, size: logicalSize)
            ctx.draw(baseImage, in: logicalBounds)
            AnnotationRenderer.draw(
                items: annotations,
                in: ctx,
                displayBounds: logicalBounds,
                mosaicCache: cache
            )
            if let current = inProgressAnnotation {
                AnnotationRenderer.draw(
                    item: current,
                    in: ctx,
                    displayBounds: logicalBounds,
                    mosaicCache: cache
                )
            }
        } else if let compositedImage {
            ctx.draw(compositedImage, in: bounds)
        }

        ctx.restoreGState()
    }

    // MARK: - Hover Bar Setup

    private func setupHoverBar() {
        hoverBarGlass.style = .regular
        hoverBarGlass.tintColor = nil
        hoverBarGlass.cornerRadius = 15.0
        if #available(macOS 27.0, *) {
            hoverBarGlass.effectIsInteractive = true
        }
        hoverBarGlass.alphaValue = 0.0
        hoverBarGlass.contentView = hoverBarSlot
        addSubview(hoverBarGlass)

        let stack = NSStackView(views: [editBtn, ocrBtn, copyBtn, saveBtn, closeBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        hoverBarSlot.addSubview(stack)

        editBtn.onClick = { [weak self] in self?.onBeginEdit?() }
        ocrBtn.onClick = { [weak self] in self?.onRequestOCR?() }
        copyBtn.onClick = { [weak self] in self?.onCopy?() }
        saveBtn.onClick = { [weak self] in self?.onSave?() }
        closeBtn.onClick = { [weak self] in self?.onClose?() }
    }

    override func layout() {
        super.layout()
        let barW: CGFloat = 152.0
        let barH: CGFloat = 30.0
        let pad: CGFloat = 8.0
        let actualW = min(barW, max(0, bounds.width - pad * 2))
        let barX = max(pad, bounds.width - actualW - pad)
        let barY = max(pad, bounds.height - barH - pad)
        hoverBarGlass.frame = CGRect(x: floor(barX), y: floor(barY), width: actualW, height: barH)
        hoverBarGlass.cornerRadius = barH * 0.5
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !isEditing {
            setHoverBarVisible(true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if !isEditing {
            setHoverBarVisible(false)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if isEditing {
            let pt = convert(event.locationInWindow, from: nil)
            updateEditCursor(at: pt)
        }
    }

    private func updateCursorForCurrentMouse() {
        guard isEditing, let window else { return }
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateEditCursor(at: pt)
    }

    private func updateEditCursor(at viewPt: CGPoint) {
        if let editor = activeTextEditor, editor.frame.contains(viewPt) {
            return
        }
        guard let tool = activeTool else {
            NSCursor.openHand.set()
            return
        }
        if tool == .text {
            let logicalPt = toLogical(viewPt)
            if hitTestTextAnnotation(atLogical: logicalPt) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.iBeam.set()
            }
        } else {
            NSCursor.crosshair.set()
        }
    }

    private func setHoverBarVisible(_ visible: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hoverBarGlass.animator().alphaValue = visible ? 1.0 : 0.0
        }
    }

    // MARK: - Mouse Events (Normal Mode & In-Place Edit Mode)

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        let viewPt = convert(event.locationInWindow, from: nil)

        if !isEditing {
            if hoverBarGlass.alphaValue > 0.1 && hoverBarGlass.frame.contains(viewPt) {
                return
            }
            // Double-click enters in-place re-editing (zero risk of accidental close!)
            if event.clickCount == 2 {
                lastNormalDragScreenPoint = nil
                onBeginEdit?()
                return
            }
            lastNormalDragScreenPoint = NSEvent.mouseLocation
            return
        }

        // --- In-Place Edit Mode ---
        if let editor = activeTextEditor {
            if editor.frame.contains(viewPt) {
                return
            }
            commitTextEditorIfNeeded()
            if activeTool == .text {
                let logicalPt = toLogical(viewPt)
                if let idx = hitTestTextAnnotation(atLogical: logicalPt) {
                    let item = annotations[idx]
                    editDrag = .moveText(
                        index: idx,
                        grabOffsetLogical: CGPoint(x: logicalPt.x - item.startPoint.x, y: logicalPt.y - item.startPoint.y)
                    )
                } else {
                    beginTextEditor(atViewPoint: viewPt)
                }
            }
            return
        }

        guard let tool = activeTool else {
            let logicalPt = toLogical(viewPt)
            if let idx = hitTestTextAnnotation(atLogical: logicalPt) {
                let item = annotations[idx]
                editDrag = .moveText(
                    index: idx,
                    grabOffsetLogical: CGPoint(x: logicalPt.x - item.startPoint.x, y: logicalPt.y - item.startPoint.y)
                )
            } else {
                editDrag = .moveWindow(lastScreenPoint: NSEvent.mouseLocation)
            }
            NSCursor.closedHand.set()
            return
        }

        let logicalPt = clampLogical(toLogical(viewPt))
        if tool == .text {
            if let idx = hitTestTextAnnotation(atLogical: logicalPt) {
                let item = annotations[idx]
                editDrag = .moveText(
                    index: idx,
                    grabOffsetLogical: CGPoint(x: logicalPt.x - item.startPoint.x, y: logicalPt.y - item.startPoint.y)
                )
            } else {
                beginTextEditor(atViewPoint: viewPt)
            }
            return
        }

        editDrag = .drawing
        inProgressAnnotation = AnnotationItem(
            tool: tool,
            color: selectedColor,
            sizeTier: selectedSizeTier,
            startPoint: logicalPt,
            endPoint: logicalPt,
            points: (tool == .freehand || tool == .mosaic) ? [logicalPt] : []
        )
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if !isEditing {
            guard let prev = lastNormalDragScreenPoint else { return }
            let now = NSEvent.mouseLocation
            lastNormalDragScreenPoint = now
            onDragByDelta?(now.x - prev.x, now.y - prev.y)
            return
        }

        let viewPt = convert(event.locationInWindow, from: nil)
        let logicalPt = clampLogical(toLogical(viewPt))

        switch editDrag {
        case .none:
            break

        case .moveWindow(let prev):
            let now = NSEvent.mouseLocation
            editDrag = .moveWindow(lastScreenPoint: now)
            onDragByDelta?(now.x - prev.x, now.y - prev.y)

        case .drawing:
            guard var item = inProgressAnnotation else { return }
            switch item.tool {
            case .rectangle, .ellipse:
                if event.modifierFlags.contains(.shift) {
                    let dx = logicalPt.x - item.startPoint.x
                    let dy = logicalPt.y - item.startPoint.y
                    let side = max(abs(dx), abs(dy))
                    let sx: CGFloat = dx >= 0 ? 1 : -1
                    let sy: CGFloat = dy >= 0 ? 1 : -1
                    item.endPoint = clampLogical(
                        CGPoint(x: item.startPoint.x + sx * side, y: item.startPoint.y + sy * side)
                    )
                } else {
                    item.endPoint = logicalPt
                }
            case .arrow:
                item.endPoint = logicalPt
            case .freehand, .mosaic:
                if let last = item.points.last {
                    if hypot(logicalPt.x - last.x, logicalPt.y - last.y) >= 1.5 {
                        item.points.append(logicalPt)
                    }
                } else {
                    item.points.append(logicalPt)
                }
            case .text:
                break
            }
            inProgressAnnotation = item
            needsDisplay = true

        case .moveText(let index, let grabOffset):
            guard index >= 0 && index < annotations.count else { return }
            var updated = annotations[index]
            let newX = max(2, min(logicalPt.x - grabOffset.x, logicalSize.width - 20))
            let newY = max(20, min(logicalPt.y - grabOffset.y, logicalSize.height - 2))
            updated.startPoint = CGPoint(x: newX, y: newY)
            annotations[index] = updated
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        if !isEditing {
            lastNormalDragScreenPoint = nil
            return
        }

        switch editDrag {
        case .drawing:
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

        case .moveWindow, .moveText, .none:
            break
        }
        editDrag = .none
        updateCursorForCurrentMouse()
    }

    // MARK: - Inline Text Editor

    private func beginTextEditor(atViewPoint pt: CGPoint) {
        commitTextEditorIfNeeded()

        let editor = InlineAnnotationTextEditor(
            clickPoint: pt,
            color: selectedColor,
            sizeTier: selectedSizeTier,
            constrainBounds: bounds,
            displayZoom: currentZoom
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

    private func commitTextEditorIfNeeded() {
        dismissTextEditor(commit: true)
    }

    private func dismissTextEditor(commit: Bool) {
        guard let editor = activeTextEditor else { return }
        activeTextEditor = nil

        let trimmed = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let logicalAnchor = editor.logicalTopLeftAnchor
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
                startPoint: logicalAnchor,
                text: trimmed
            )
            annotations.append(item)
            needsDisplay = true
        }
    }

    private func hitTestTextAnnotation(atLogical pt: CGPoint) -> Int? {
        for idx in stride(from: annotations.count - 1, through: 0, by: -1) {
            let item = annotations[idx]
            if item.tool == .text && item.textBoundingRect().insetBy(dx: -6, dy: -6).contains(pt) {
                return idx
            }
        }
        return nil
    }

    private func toLogical(_ viewPt: CGPoint) -> CGPoint {
        CGPoint(x: viewPt.x / currentZoom, y: viewPt.y / currentZoom)
    }

    private func clampLogical(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: max(0, min(pt.x, logicalSize.width)),
            y: max(0, min(pt.y, logicalSize.height))
        )
    }

    // MARK: - Zoom & Right-Click Context Menu

    override func scrollWheel(with event: NSEvent) {
        guard !isEditingText else { return }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.0045 : 0.045
        let factor = exp(delta * sensitivity)
        onZoomByFactor?(factor)
    }

    override func magnify(with event: NSEvent) {
        guard !isEditingText else { return }
        let factor = max(0.5, 1.0 + event.magnification)
        onZoomByFactor?(factor)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()

        if !isEditing {
            let editItem = NSMenuItem(title: "重新标注 / 编辑", action: #selector(handleMenuEdit), keyEquivalent: "")
            editItem.target = self
            menu.addItem(editItem)
        }

        let ocrItem = NSMenuItem(title: "识别文字 (OCR)", action: #selector(handleMenuOCR), keyEquivalent: "")
        ocrItem.target = self
        menu.addItem(ocrItem)

        menu.addItem(NSMenuItem.separator())

        let copyItem = NSMenuItem(title: "复制图片", action: #selector(handleMenuCopy), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: "保存为 PNG…", action: #selector(handleMenuSave), keyEquivalent: "s")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(NSMenuItem.separator())

        let resetItem = NSMenuItem(title: "重置为 100% 大小", action: #selector(handleMenuReset), keyEquivalent: "0")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(NSMenuItem.separator())

        let closeItem = NSMenuItem(title: "关闭贴图", action: #selector(handleMenuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    @objc private func handleMenuEdit() { onBeginEdit?() }
    @objc private func handleMenuOCR() { onRequestOCR?() }
    @objc private func handleMenuCopy() { onCopy?() }
    @objc private func handleMenuSave() { onSave?() }
    @objc private func handleMenuReset() { onResetZoom?() }
    @objc private func handleMenuClose() { onClose?() }
}

@MainActor
private final class PinHoverSlotView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizesSubviews = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        for subview in subviews {
            subview.frame = bounds
        }
    }
}

@MainActor
private final class PinMiniButton: NSView {
    var onClick: (() -> Void)?

    private let baseSymbolName: String
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, tooltip: String) {
        self.baseSymbolName = symbolName
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 24))
        self.toolTip = tooltip
        wantsLayer = true
        layer?.cornerRadius = 12.0
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 24)
        ])

        setSymbol(symbolName)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showTemporaryCheckmark() {
        setSymbol("checkmark")
        iconView.contentTintColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            self.setSymbol(self.baseSymbolName)
            self.updateAppearance()
        }
    }

    private func setSymbol(_ name: String) {
        if let sym = NSImage(systemSymbolName: name, accessibilityDescription: toolTip) {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12.0, weight: .semibold))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        layer?.opacity = 0.7
    }

    override func mouseUp(with event: NSEvent) {
        layer?.opacity = 1.0
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.14).cgColor
                : NSColor.clear.cgColor
            iconView.contentTintColor = .labelColor
        }
    }
}

// MARK: - Clipboard & PNG Export Helpers

@MainActor
enum ScreenshotImageIO {
    static func copyToPasteboard(cgImage: CGImage, scale: CGFloat) {
        let safeScale = max(1.0, scale)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = NSSize(
            width: CGFloat(cgImage.width) / safeScale,
            height: CGFloat(cgImage.height) / safeScale
        )

        let pb = NSPasteboard.general
        pb.clearContents()

        let item = NSPasteboardItem()
        if let pngData = rep.representation(using: .png, properties: [:]) {
            item.setData(pngData, forType: .png)
        }
        if let tiffData = rep.tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        pb.writeObjects([item])
    }

    static func saveAsPNGWithPanel(cgImage: CGImage, scale: CGFloat) {
        let safeScale = max(1.0, scale)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = NSSize(
            width: CGFloat(cgImage.width) / safeScale,
            height: CGFloat(cgImage.height) / safeScale
        )
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let defaultName = "Screenshot \(formatter.string(from: Date())).png"

        let panel = NSSavePanel()
        panel.title = "保存截图"
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true

        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            try? pngData.write(to: url, options: .atomic)
        }
    }
}
