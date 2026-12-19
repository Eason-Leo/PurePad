import AppKit
import QuartzCore

/// Native macOS 26/27 Liquid Glass floating capsule toolbar + secondary style bar for screenshot annotations.
@MainActor
final class ScreenshotToolbarView: NSView {
    enum Mode {
        case capture
        case pinEdit
    }

    var onSelectTool: ((AnnotationTool?) -> Void)?
    var onSelectColor: ((AnnotationColor) -> Void)?
    var onSelectSizeTier: ((AnnotationSizeTier) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onOCR: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSave: (() -> Void)?
    var onCopyOnly: (() -> Void)?
    var onPinToTop: (() -> Void)?

    private let toolbarMode: Mode
    private(set) var activeTool: AnnotationTool?
    private(set) var selectedColor: AnnotationColor = .red
    private(set) var selectedSizeTier: AnnotationSizeTier = .medium

    // Primary capsule toolbar
    private let mainGlassView = NSGlassEffectView()
    private let mainSlotView = ToolbarSlotView()
    private let mainStack = NSStackView()

    // Secondary style capsule (size tiers + 6 colors, shown when any tool is active)
    private let styleGlassView = NSGlassEffectView()
    private let styleSlotView = ToolbarSlotView()
    private let styleStack = NSStackView()
    private let colorDivider = NSView()
    private var mainDividers: [NSView] = []

    private var toolButtons: [AnnotationTool: ToolbarIconButton] = [:]
    private var sizeButtons: [AnnotationSizeTier: ToolbarSizeButton] = [:]
    private var colorButtons: [AnnotationColor: ToolbarColorSwatchButton] = [:]

    private let undoButton = ToolbarIconButton(symbolName: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)")
    private let redoButton = ToolbarIconButton(symbolName: "arrow.uturn.forward", tooltip: "重做 (⌘⇧Z)")

    private var styleBarBelowMain: Bool = true

    static let mainBarHeight: CGFloat = 44.0
    static let styleBarHeight: CGFloat = 36.0
    static let barGap: CGFloat = 8.0

    init(mode: Mode = .capture, frame frameRect: NSRect = .zero) {
        self.toolbarMode = mode
        super.init(frame: frameRect)
        wantsLayer = true
        buildMainBar()
        buildStyleBar()
        updateToolSelectionVisuals()
        updateStyleSelectionVisuals()
        updateUndoRedo(canUndo: false, canRedo: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredMainWidth: CGFloat {
        switch toolbarMode {
        case .capture:
            // 6 tools + undo/redo + OCR + cancel/save/copy + primary pin pill
            return 562.0
        case .pinEdit:
            // 6 tools + undo/redo + OCR + cancel + primary done pill
            return 490.0
        }
    }

    var preferredStyleWidth: CGFloat {
        guard let tool = activeTool else { return 0 }
        return tool.usesColor ? 296.0 : 124.0
    }

    func requiredSize() -> CGSize {
        let w = max(preferredMainWidth, preferredStyleWidth)
        let h = activeTool == nil
            ? Self.mainBarHeight
            : Self.mainBarHeight + Self.barGap + Self.styleBarHeight
        return CGSize(width: w, height: h)
    }

    /// Positions the toolbar (and optional style capsule) smartly below, above, or inside the selection.
    func positionRelative(to selectionRect: CGRect, in containerBounds: CGRect) {
        let size = requiredSize()
        let margin: CGFloat = 10.0

        // Align right edge with selection right edge, clamped inside screen bounds
        var x = selectionRect.maxX - size.width
        x = max(containerBounds.minX + margin, min(x, containerBounds.maxX - size.width - margin))

        // Vertical placement preference:
        // 1. Below selection (style bar below main bar)
        // 2. Above selection (style bar above main bar so it expands away from selection)
        // 3. Inside bottom of selection
        let belowY = selectionRect.minY - margin - size.height
        let aboveY = selectionRect.maxY + margin
        let y: CGFloat

        if belowY >= containerBounds.minY + margin {
            y = belowY
            styleBarBelowMain = true
        } else if aboveY + size.height <= containerBounds.maxY - margin {
            y = aboveY
            styleBarBelowMain = false
        } else {
            y = max(containerBounds.minY + margin, selectionRect.minY + margin)
            styleBarBelowMain = false
        }

        frame = CGRect(x: floor(x), y: floor(y), width: ceil(size.width), height: ceil(size.height))
        layoutBars()
    }

    /// Positions the toolbar horizontally centered at the bottom edge (default) or top safe area
    /// for Fullscreen 95% Canvas Mode, supporting smooth animated dodging so all four canvas edges
    /// can be annotated without obstruction.
    func positionForFullscreen(
        dockedAtTop: Bool,
        in containerBounds: CGRect,
        topSafeInset: CGFloat,
        animated: Bool
    ) {
        let size = requiredSize()
        let horizontalMargin: CGFloat = 12.0
        let x = max(
            containerBounds.minX + horizontalMargin,
            min(floor(containerBounds.midX - size.width * 0.5), containerBounds.maxX - size.width - horizontalMargin)
        )

        let y: CGFloat
        if dockedAtTop {
            let topMargin = max(topSafeInset, 14.0) + 10.0
            y = max(containerBounds.minY + 14.0, floor(containerBounds.maxY - topMargin - size.height))
            styleBarBelowMain = true
        } else {
            y = containerBounds.minY + 14.0
            styleBarBelowMain = false
        }

        let targetFrame = CGRect(x: floor(x), y: floor(y), width: ceil(size.width), height: ceil(size.height))
        if animated {
            layoutBars()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                self.animator().frame = targetFrame
            }
        } else {
            frame = targetFrame
            layoutBars()
        }
    }

    func setStyleBarBelowMain(_ below: Bool) {
        styleBarBelowMain = below
        layoutBars()
    }

    func setActiveTool(_ tool: AnnotationTool?) {
        activeTool = tool
        updateToolSelectionVisuals()
        updateStyleBarVisibility()
    }

    func setSelectedColor(_ color: AnnotationColor) {
        selectedColor = color
        updateStyleSelectionVisuals()
    }

    func setSelectedSizeTier(_ tier: AnnotationSizeTier) {
        selectedSizeTier = tier
        updateStyleSelectionVisuals()
    }

    func updateUndoRedo(canUndo: Bool, canRedo: Bool) {
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        undoButton.alphaValue = canUndo ? 1.0 : 0.36
        redoButton.alphaValue = canRedo ? 1.0 : 0.36
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let sepColor = NSColor.separatorColor.cgColor
            colorDivider.layer?.backgroundColor = sepColor
            for divider in mainDividers {
                divider.layer?.backgroundColor = sepColor
            }
        }
    }

    override func layout() {
        super.layout()
        layoutBars()
    }

    private func layoutBars() {
        let mainW = preferredMainWidth
        let mainH = Self.mainBarHeight
        let styleW = preferredStyleWidth
        let styleH = Self.styleBarHeight

        if activeTool == nil {
            styleGlassView.isHidden = true
            mainGlassView.frame = CGRect(x: 0, y: 0, width: mainW, height: mainH)
            mainGlassView.cornerRadius = mainH * 0.5
        } else {
            styleGlassView.isHidden = false
            if styleBarBelowMain {
                mainGlassView.frame = CGRect(x: 0, y: styleH + Self.barGap, width: mainW, height: mainH)
                styleGlassView.frame = CGRect(x: 0, y: 0, width: styleW, height: styleH)
            } else {
                mainGlassView.frame = CGRect(x: 0, y: 0, width: mainW, height: mainH)
                styleGlassView.frame = CGRect(x: 0, y: mainH + Self.barGap, width: styleW, height: styleH)
            }
            mainGlassView.cornerRadius = mainH * 0.5
            styleGlassView.cornerRadius = styleH * 0.5
        }
    }

    // MARK: - Build Primary Capsule Bar

    private func buildMainBar() {
        mainGlassView.style = .regular
        mainGlassView.tintColor = nil
        mainGlassView.cornerRadius = Self.mainBarHeight * 0.5
        if #available(macOS 27.0, *) {
            mainGlassView.effectIsInteractive = true
        }
        mainGlassView.contentView = mainSlotView
        addSubview(mainGlassView)

        mainStack.orientation = .horizontal
        mainStack.alignment = .centerY
        mainStack.spacing = 4
        mainStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        mainSlotView.addSubview(mainStack)

        // 6 Annotation Tools
        for tool in AnnotationTool.allCases {
            let btn = ToolbarIconButton(image: tool.makeToolbarIconImage(), tooltip: tool.tooltip)
            btn.onClick = { [weak self] in
                guard let self else { return }
                let next: AnnotationTool? = (self.activeTool == tool) ? nil : tool
                self.setActiveTool(next)
                self.onSelectTool?(next)
            }
            toolButtons[tool] = btn
            mainStack.addArrangedSubview(btn)
        }

        mainStack.addArrangedSubview(makeDivider())

        // Undo / Redo
        undoButton.onClick = { [weak self] in self?.onUndo?() }
        redoButton.onClick = { [weak self] in self?.onRedo?() }
        mainStack.addArrangedSubview(undoButton)
        mainStack.addArrangedSubview(redoButton)

        mainStack.addArrangedSubview(makeDivider())

        // Offline Apple Vision OCR
        let ocrBtn = ToolbarIconButton(symbolName: "text.viewfinder", tooltip: "识别文字 (OCR)")
        ocrBtn.onClick = { [weak self] in self?.onOCR?() }
        mainStack.addArrangedSubview(ocrBtn)

        switch toolbarMode {
        case .capture:
            let cancelBtn = ToolbarIconButton(symbolName: "xmark", tooltip: "取消截图 (Esc)")
            cancelBtn.onClick = { [weak self] in self?.onCancel?() }
            mainStack.addArrangedSubview(cancelBtn)

            let saveBtn = ToolbarIconButton(symbolName: "square.and.arrow.down", tooltip: "保存为 PNG (⌘S)")
            saveBtn.onClick = { [weak self] in self?.onSave?() }
            mainStack.addArrangedSubview(saveBtn)

            let copyBtn = ToolbarIconButton(symbolName: "doc.on.doc", tooltip: "仅复制到剪贴板 (⌘C)")
            copyBtn.onClick = { [weak self] in self?.onCopyOnly?() }
            mainStack.addArrangedSubview(copyBtn)

            let pinBtn = ToolbarPrimaryPinButton(symbolName: "pin.fill", title: "置顶")
            pinBtn.toolTip = "完成并固定在前台，同时复制到剪贴板 (↩)"
            pinBtn.onClick = { [weak self] in self?.onPinToTop?() }
            mainStack.addArrangedSubview(pinBtn)

        case .pinEdit:
            let cancelBtn = ToolbarIconButton(symbolName: "xmark", tooltip: "放弃本次修改 (Esc)")
            cancelBtn.onClick = { [weak self] in self?.onCancel?() }
            mainStack.addArrangedSubview(cancelBtn)

            let doneBtn = ToolbarPrimaryPinButton(symbolName: "checkmark", title: "完成")
            doneBtn.toolTip = "完成标注并更新贴图与剪贴板 (↩)"
            doneBtn.onClick = { [weak self] in self?.onPinToTop?() }
            mainStack.addArrangedSubview(doneBtn)
        }
    }

    // MARK: - Build Secondary Style Bar

    private func buildStyleBar() {
        styleGlassView.style = .regular
        styleGlassView.tintColor = nil
        styleGlassView.cornerRadius = Self.styleBarHeight * 0.5
        if #available(macOS 27.0, *) {
            styleGlassView.effectIsInteractive = true
        }
        styleGlassView.isHidden = true
        styleGlassView.contentView = styleSlotView
        addSubview(styleGlassView)

        styleStack.orientation = .horizontal
        styleStack.alignment = .centerY
        styleStack.spacing = 6
        styleStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        styleSlotView.addSubview(styleStack)

        for tier in AnnotationSizeTier.allCases {
            let btn = ToolbarSizeButton(tier: tier)
            btn.onClick = { [weak self] in
                self?.selectedSizeTier = tier
                self?.updateStyleSelectionVisuals()
                self?.onSelectSizeTier?(tier)
            }
            sizeButtons[tier] = btn
            styleStack.addArrangedSubview(btn)
        }

        colorDivider.wantsLayer = true
        colorDivider.translatesAutoresizingMaskIntoConstraints = false
        colorDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        NSLayoutConstraint.activate([
            colorDivider.widthAnchor.constraint(equalToConstant: 1),
            colorDivider.heightAnchor.constraint(equalToConstant: 16)
        ])
        styleStack.addArrangedSubview(colorDivider)

        for color in AnnotationColor.allCases {
            let swatch = ToolbarColorSwatchButton(color: color)
            swatch.onClick = { [weak self] in
                self?.selectedColor = color
                self?.updateStyleSelectionVisuals()
                self?.onSelectColor?(color)
            }
            colorButtons[color] = swatch
            styleStack.addArrangedSubview(swatch)
        }
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.translatesAutoresizingMaskIntoConstraints = false
        v.layer?.backgroundColor = NSColor.separatorColor.cgColor
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 20)
        ])
        mainDividers.append(v)
        return v
    }

    private func updateToolSelectionVisuals() {
        for (tool, btn) in toolButtons {
            btn.isSelectedTool = (tool == activeTool)
        }
    }

    private func updateStyleBarVisibility() {
        let showColors = activeTool?.usesColor ?? false
        colorDivider.isHidden = !showColors
        for (_, swatch) in colorButtons {
            swatch.isHidden = !showColors
        }
        let isMosaic = (activeTool == .mosaic)
        for (tier, btn) in sizeButtons {
            btn.toolTip = isMosaic ? "马赛克颗粒：\(tier.displayLabel)" : "粗细/字号：\(tier.displayLabel)"
        }
        layoutBars()
    }

    private func updateStyleSelectionVisuals() {
        for (tier, btn) in sizeButtons {
            btn.isSelectedTier = (tier == selectedSizeTier)
        }
        for (color, swatch) in colorButtons {
            swatch.isSelectedColor = (color == selectedColor)
        }
    }
}

// MARK: - Slot View (Prevents NSGlassEffectView Double Autoresizing)

@MainActor
private final class ToolbarSlotView: NSView {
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

// MARK: - Toolbar Controls

@MainActor
private final class ToolbarIconButton: NSView {
    var onClick: (() -> Void)?
    var isEnabled: Bool = true
    var isSelectedTool: Bool = false {
        didSet { updateAppearance() }
    }

    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    convenience init(symbolName: String, tooltip: String) {
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14.0, weight: .medium))
        self.init(image: img, tooltip: tooltip)
    }

    init(image: NSImage?, tooltip: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        self.toolTip = tooltip
        wantsLayer = true
        layer?.cornerRadius = 16.0
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32)
        ])

        iconView.image = image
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
        guard isEnabled else { return }
        layer?.opacity = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        layer?.opacity = 1.0
        guard isEnabled else { return }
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
            if isSelectedTool {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.88).cgColor
                iconView.contentTintColor = .white
            } else if isHovered && isEnabled {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
                iconView.contentTintColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                iconView.contentTintColor = .labelColor
            }
        }
    }
}

@MainActor
private final class ToolbarPrimaryPinButton: NSView {
    var onClick: (() -> Void)?

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 74, height: 30))
        wantsLayer = true
        layer?.cornerRadius = 15.0
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 74),
            heightAnchor.constraint(equalToConstant: 30)
        ])

        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12.0, weight: .semibold))
        }
        iconView.contentTintColor = .white
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        layer?.opacity = 0.78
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
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 1.0 : 0.90).cgColor
        }
    }
}

@MainActor
private final class ToolbarSizeButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedTier: Bool = false {
        didSet { updateAppearance() }
    }

    private let tier: AnnotationSizeTier
    private let dotLayer = CALayer()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(tier: AnnotationSizeTier) {
        self.tier = tier
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        wantsLayer = true
        layer?.cornerRadius = 14.0
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28)
        ])

        let diameter: CGFloat = switch tier {
        case .small: 6.0
        case .medium: 10.0
        case .large: 14.0
        }
        dotLayer.frame = CGRect(
            x: (28 - diameter) * 0.5,
            y: (28 - diameter) * 0.5,
            width: diameter,
            height: diameter
        )
        dotLayer.cornerRadius = diameter * 0.5
        layer?.addSublayer(dotLayer)

        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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

    override func mouseUp(with event: NSEvent) {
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
            if isSelectedTier {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.88).cgColor
                dotLayer.backgroundColor = NSColor.white.cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
                dotLayer.backgroundColor = NSColor.labelColor.cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                dotLayer.backgroundColor = NSColor.secondaryLabelColor.cgColor
            }
        }
    }
}

@MainActor
private final class ToolbarColorSwatchButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedColor: Bool = false {
        didSet { updateAppearance() }
    }

    private let swatchColor: AnnotationColor
    private let ringLayer = CALayer()
    private let fillLayer = CALayer()

    init(color: AnnotationColor) {
        self.swatchColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.toolTip = color.accessibilityName
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22)
        ])

        ringLayer.frame = CGRect(x: 1, y: 1, width: 20, height: 20)
        ringLayer.cornerRadius = 10
        ringLayer.borderWidth = 1.8
        layer?.addSublayer(ringLayer)

        fillLayer.frame = CGRect(x: 4, y: 4, width: 14, height: 14)
        fillLayer.cornerRadius = 7
        fillLayer.backgroundColor = color.cgColor
        fillLayer.borderWidth = 0.6
        fillLayer.borderColor = NSColor.black.withAlphaComponent(0.22).cgColor
        layer?.addSublayer(fillLayer)

        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseUp(with event: NSEvent) {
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
            if isSelectedColor {
                ringLayer.borderColor = NSColor.controlAccentColor.cgColor
            } else {
                ringLayer.borderColor = NSColor.clear.cgColor
            }
        }
    }
}
