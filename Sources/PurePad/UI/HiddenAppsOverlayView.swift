import AppKit
import QuartzCore

/// Centered, scrollable macOS 26/27 native Liquid Glass overlay matching `FolderOverlayView`
/// for managing and restoring hidden apps without leaving Launchpad.
/// Allocated lazily on open and completely removed & deallocated on close.
@MainActor
final class HiddenAppsOverlayView: NSView {
    var onRestoreApp: ((AppItem) -> Void)?
    var onRestoreAllApps: (() -> Void)?
    var onRequestClose: (() -> Void)?

    private let iconCache: IconCache
    private var hiddenApps: [AppItem] = []
    private var isClassicStyle: Bool = false
    private var isDismissing: Bool = false

    private let dimBackdropLayer = CALayer()
    private let panelHostView = NSView()
    private let panelGlassView = NSGlassEffectView()
    private let panelSlotView = HiddenAppsGlassSlotView()
    private let classicPanelBlurView = NSVisualEffectView()
    private let panelContentView = NSView()

    private let titleLabel = NSTextField(labelWithString: "已隐藏的应用")
    private let restoreAllButton = NSButton()
    private let closeButton = NSButton()
    private let headerDivider = NSView()

    private let scrollView = NSScrollView()
    private let gridDocumentView = HiddenAppsFlippedGridView()
    private let emptyStateStack = NSStackView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "暂无已隐藏的应用")
    private let emptySubtitleLabel = NSTextField(labelWithString: "在网格中右键任意应用图标即可将其隐藏")

    private var mouseDownOutsidePanel = false

    init(iconCache: IconCache, apps: [AppItem], isClassicStyle: Bool, frame: CGRect) {
        self.iconCache = iconCache
        self.hiddenApps = apps
        self.isClassicStyle = isClassicStyle
        super.init(frame: frame)
        setupUI()
        applyVisualStyle()
        layoutOverlay(in: frame)
        rebuildAppGrid()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateApps(_ apps: [AppItem]) {
        self.hiddenApps = apps
        rebuildAppGrid()
    }

    func setClassicStyle(_ isClassic: Bool) {
        isClassicStyle = isClassic
        applyVisualStyle()
        rebuildAppGrid()
    }

    func releaseResources() {
        onRestoreApp = nil
        onRestoreAllApps = nil
        onRequestClose = nil
        hiddenApps.removeAll()
        for sub in gridDocumentView.subviews {
            if let tile = sub as? HiddenAppTileView {
                tile.releaseTrackingArea()
            }
            sub.removeFromSuperview()
        }
    }

    override func layout() {
        super.layout()
        layoutOverlay(in: bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualStyle()
    }

    // MARK: - UI Setup

    private func setupUI() {
        wantsLayer = true
        guard let rootLayer = self.layer else { return }
        rootLayer.actions = ["opacity": NSNull(), "bounds": NSNull(), "frame": NSNull()]

        dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
        dimBackdropLayer.opacity = 0.0
        dimBackdropLayer.actions = ["opacity": NSNull(), "frame": NSNull()]
        rootLayer.addSublayer(dimBackdropLayer)

        panelHostView.wantsLayer = true
        addSubview(panelHostView)

        panelGlassView.style = .regular
        panelGlassView.tintColor = nil
        panelGlassView.cornerRadius = 34.0
        panelGlassView.wantsLayer = true
        panelGlassView.autoresizingMask = [.width, .height]
        panelHostView.addSubview(panelGlassView)

        panelSlotView.wantsLayer = true
        panelGlassView.contentView = panelSlotView

        classicPanelBlurView.material = .hudWindow
        classicPanelBlurView.blendingMode = .withinWindow
        classicPanelBlurView.state = .active
        classicPanelBlurView.appearance = NSAppearance(named: .darkAqua)
        classicPanelBlurView.wantsLayer = true
        classicPanelBlurView.autoresizingMask = [.width, .height]
        classicPanelBlurView.layer?.cornerRadius = 32.0
        classicPanelBlurView.layer?.masksToBounds = true
        classicPanelBlurView.layer?.borderWidth = 1.0
        classicPanelBlurView.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        classicPanelBlurView.isHidden = true
        panelHostView.addSubview(classicPanelBlurView)

        panelContentView.wantsLayer = true
        panelContentView.translatesAutoresizingMaskIntoConstraints = true
        panelContentView.autoresizingMask = []
        panelSlotView.addSubview(panelContentView)

        // Header
        titleLabel.font = NSFont.systemFont(ofSize: 18.0, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.addSubview(titleLabel)

        restoreAllButton.title = "全部恢复"
        restoreAllButton.isBordered = false
        restoreAllButton.wantsLayer = true
        restoreAllButton.layer?.cornerRadius = 13.0
        restoreAllButton.target = self
        restoreAllButton.action = #selector(handleRestoreAllClicked)
        restoreAllButton.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.addSubview(restoreAllButton)

        if let closeSym = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭") {
            closeButton.image = closeSym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        }
        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.target = self
        closeButton.action = #selector(handleCloseClicked)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.addSubview(closeButton)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.addSubview(headerDivider)

        // Scrollable app grid
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = gridDocumentView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        panelContentView.addSubview(scrollView)

        // Empty state
        if let sym = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "无隐藏应用") {
            emptyIconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 34, weight: .light))
        }
        emptyTitleLabel.font = NSFont.systemFont(ofSize: 15.5, weight: .medium)
        emptySubtitleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)

        emptyStateStack.orientation = .vertical
        emptyStateStack.alignment = .centerX
        emptyStateStack.spacing = 8
        emptyStateStack.addArrangedSubview(emptyIconView)
        emptyStateStack.addArrangedSubview(emptyTitleLabel)
        emptyStateStack.addArrangedSubview(emptySubtitleLabel)
        emptyStateStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateStack.isHidden = true
        panelContentView.addSubview(emptyStateStack)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor, constant: 26),
            titleLabel.topAnchor.constraint(equalTo: panelContentView.topAnchor, constant: 20),

            closeButton.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor, constant: -20),
            closeButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),

            restoreAllButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -10),
            restoreAllButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            restoreAllButton.widthAnchor.constraint(equalToConstant: 78),
            restoreAllButton.heightAnchor.constraint(equalToConstant: 26),

            headerDivider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 14),
            headerDivider.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor, constant: 22),
            headerDivider.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor, constant: -22),
            headerDivider.heightAnchor.constraint(equalToConstant: 0.75),

            scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: panelContentView.bottomAnchor, constant: -16),

            emptyStateStack.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStateStack.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor, constant: -8)
        ])
    }

    private func applyVisualStyle() {
        if isClassicStyle {
            dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
            panelGlassView.isHidden = true
            classicPanelBlurView.isHidden = false
            if panelContentView.superview !== classicPanelBlurView {
                panelContentView.removeFromSuperview()
                panelContentView.translatesAutoresizingMaskIntoConstraints = true
                panelContentView.autoresizingMask = []
                classicPanelBlurView.addSubview(panelContentView)
            }
            panelContentView.frame = classicPanelBlurView.bounds
            titleLabel.textColor = NSColor.white.withAlphaComponent(0.96)
            closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.65)
            headerDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            emptyIconView.contentTintColor = NSColor.white.withAlphaComponent(0.42)
            emptyTitleLabel.textColor = NSColor.white.withAlphaComponent(0.88)
            emptySubtitleLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        } else {
            dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
            classicPanelBlurView.isHidden = true
            panelGlassView.isHidden = false
            if panelContentView.superview !== panelSlotView {
                panelContentView.removeFromSuperview()
                panelContentView.translatesAutoresizingMaskIntoConstraints = true
                panelContentView.autoresizingMask = []
                panelSlotView.addSubview(panelContentView)
            }
            panelContentView.frame = panelSlotView.bounds
            titleLabel.textColor = .labelColor
            closeButton.contentTintColor = .secondaryLabelColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                headerDivider.layer?.backgroundColor = NSColor.separatorColor.cgColor
            }
            emptyIconView.contentTintColor = .tertiaryLabelColor
            emptyTitleLabel.textColor = .labelColor
            emptySubtitleLabel.textColor = .secondaryLabelColor
        }

        restoreAllButton.layer?.backgroundColor = NSColor.systemBlue.cgColor
        restoreAllButton.attributedTitle = NSAttributedString(
            string: "全部恢复",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )
    }

    private func layoutOverlay(in bounds: CGRect) {
        guard bounds.width > 100, bounds.height > 100 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimBackdropLayer.frame = bounds
        CATransaction.commit()

        let panelW = floor(min(680.0, max(440.0, bounds.width * 0.56)))
        let panelH = floor(min(480.0, max(340.0, bounds.height * 0.62)))
        let panelRect = CGRect(
            x: floor((bounds.width - panelW) * 0.5),
            y: floor((bounds.height - panelH) * 0.5),
            width: panelW,
            height: panelH
        )
        panelHostView.frame = panelRect
        panelGlassView.frame = panelHostView.bounds
        classicPanelBlurView.frame = panelHostView.bounds
        panelContentView.frame = panelHostView.bounds

        layoutGridDocumentView()
    }

    // MARK: - Grid Construction

    private func rebuildAppGrid() {
        for sub in gridDocumentView.subviews {
            sub.removeFromSuperview()
        }

        let count = hiddenApps.count
        titleLabel.stringValue = count > 0 ? "已隐藏的应用 · \(count)" : "已隐藏的应用"
        restoreAllButton.isHidden = (count == 0)
        emptyStateStack.isHidden = (count > 0)
        scrollView.isHidden = (count == 0)

        guard count > 0 else { return }

        for app in hiddenApps {
            let icon: NSImage
            if let cgImg = iconCache.icon(for: app) {
                icon = NSImage(cgImage: cgImg, size: NSSize(width: 60, height: 60))
            } else {
                let fallback = NSWorkspace.shared.icon(forFile: app.path)
                fallback.size = NSSize(width: 60, height: 60)
                icon = fallback
            }
            let card = HiddenAppTileView(app: app, icon: icon, isClassicStyle: isClassicStyle)
            card.onRestore = { [weak self] restoredApp in
                self?.onRestoreApp?(restoredApp)
            }
            gridDocumentView.addSubview(card)
        }

        layoutGridDocumentView()
    }

    private func layoutGridDocumentView() {
        let contentWidth = max(360.0, scrollView.contentSize.width > 10 ? scrollView.contentSize.width : (panelHostView.bounds.width - 32))
        let cols = 4
        let padX: CGFloat = 10.0
        let padY: CGFloat = 12.0
        let gapX: CGFloat = 10.0
        let gapY: CGFloat = 14.0
        let tileW = floor((contentWidth - padX * 2 - gapX * CGFloat(cols - 1)) / CGFloat(cols))
        let tileH: CGFloat = 124.0

        let items = gridDocumentView.subviews
        let rows = max(1, (items.count + cols - 1) / cols)
        let totalHeight = max(scrollView.contentSize.height, padY * 2 + CGFloat(rows) * tileH + CGFloat(max(0, rows - 1)) * gapY)

        gridDocumentView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: totalHeight)

        for (index, tile) in items.enumerated() {
            let col = index % cols
            let row = index / cols
            let x = padX + CGFloat(col) * (tileW + gapX)
            let y = padY + CGFloat(row) * (tileH + gapY)
            tile.frame = CGRect(x: x, y: y, width: tileW, height: tileH)
        }
    }

    // MARK: - Present / Dismiss Animations

    func animateIn() {
        guard let panelLayer = panelHostView.layer else { return }
        let frame = panelHostView.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panelLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        panelLayer.position = CGPoint(x: frame.midX, y: frame.midY)
        panelLayer.bounds = CGRect(origin: .zero, size: frame.size)
        panelLayer.opacity = 0.0
        panelLayer.transform = CATransform3DMakeScale(0.92, 0.92, 1.0)
        dimBackdropLayer.opacity = 0.0
        CATransaction.commit()

        let dimAnim = CABasicAnimation(keyPath: "opacity")
        dimAnim.fromValue = 0.0
        dimAnim.toValue = 1.0
        dimAnim.duration = 0.20
        dimBackdropLayer.opacity = 1.0
        dimBackdropLayer.add(dimAnim, forKey: "hiddenDimIn")

        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.0
        fadeAnim.toValue = 1.0
        fadeAnim.duration = 0.18
        panelLayer.opacity = 1.0
        panelLayer.add(fadeAnim, forKey: "hiddenPanelFadeIn")

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(0.92, 0.92, 1.0))
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = 320
        spring.damping = 28
        spring.duration = spring.settlingDuration
        panelLayer.transform = CATransform3DIdentity
        panelLayer.add(spring, forKey: "hiddenPanelScaleIn")
    }

    func animateOut(completion: @escaping @MainActor () -> Void) {
        guard !isDismissing else { return }
        isDismissing = true

        guard let panelLayer = panelHostView.layer else {
            completion()
            return
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in
                completion()
            }
        }

        let dimAnim = CABasicAnimation(keyPath: "opacity")
        dimAnim.fromValue = dimBackdropLayer.presentation()?.opacity ?? dimBackdropLayer.opacity
        dimAnim.toValue = 0.0
        dimAnim.duration = 0.16
        dimBackdropLayer.opacity = 0.0
        dimBackdropLayer.add(dimAnim, forKey: "hiddenDimOut")

        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = panelLayer.presentation()?.opacity ?? panelLayer.opacity
        fadeAnim.toValue = 0.0
        fadeAnim.duration = 0.15
        panelLayer.opacity = 0.0
        panelLayer.add(fadeAnim, forKey: "hiddenPanelFadeOut")

        let scaleOut = CABasicAnimation(keyPath: "transform")
        let targetT = CATransform3DMakeScale(0.93, 0.93, 1.0)
        scaleOut.fromValue = NSValue(caTransform3D: panelLayer.presentation()?.transform ?? panelLayer.transform)
        scaleOut.toValue = NSValue(caTransform3D: targetT)
        scaleOut.duration = 0.16
        panelLayer.transform = targetT
        panelLayer.add(scaleOut, forKey: "hiddenPanelScaleOut")

        CATransaction.commit()
    }

    // MARK: - Pointer & Actions

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseDownOutsidePanel = !panelHostView.frame.contains(pt)
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if mouseDownOutsidePanel && !panelHostView.frame.contains(pt) {
            mouseDownOutsidePanel = false
            onRequestClose?()
        }
        mouseDownOutsidePanel = false
    }

    @objc private func handleRestoreAllClicked() {
        onRestoreAllApps?()
    }

    @objc private func handleCloseClicked() {
        onRequestClose?()
    }
}

// MARK: - Supporting Views

@MainActor
private final class HiddenAppsGlassSlotView: NSView {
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

private final class HiddenAppsFlippedGridView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class HiddenAppTileView: NSView {
    var onRestore: ((AppItem) -> Void)?

    private let app: AppItem
    private let isClassicStyle: Bool
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let restoreButton = NSButton()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(app: AppItem, icon: NSImage, isClassicStyle: Bool) {
        self.app = app
        self.isClassicStyle = isClassicStyle
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14.0

        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        nameLabel.stringValue = app.displayName
        nameLabel.alignment = .center
        nameLabel.font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        restoreButton.isBordered = false
        restoreButton.wantsLayer = true
        restoreButton.layer?.cornerRadius = 10.5
        restoreButton.target = self
        restoreButton.action = #selector(handleRestoreClicked)
        restoreButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(restoreButton)

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 58),
            iconView.heightAnchor.constraint(equalToConstant: 58),

            nameLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 5),
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            restoreButton.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 6),
            restoreButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            restoreButton.widthAnchor.constraint(equalToConstant: 54),
            restoreButton.heightAnchor.constraint(equalToConstant: 21)
        ])

        applyColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func releaseTrackingArea() {
        onRestore = nil
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        if isClassicStyle {
            nameLabel.textColor = NSColor.white.withAlphaComponent(0.94)
            layer?.backgroundColor = isHovered ? NSColor.white.withAlphaComponent(0.10).cgColor : NSColor.clear.cgColor
            restoreButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.24 : 0.16).cgColor
            restoreButton.attributedTitle = NSAttributedString(
                string: "恢复",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.0, weight: .medium),
                    .foregroundColor: NSColor.white
                ]
            )
        } else {
            nameLabel.textColor = .labelColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = isHovered ? NSColor.labelColor.withAlphaComponent(0.07).cgColor : NSColor.clear.cgColor
                restoreButton.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 0.22 : 0.14).cgColor
                restoreButton.attributedTitle = NSAttributedString(
                    string: "恢复",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11.0, weight: .semibold),
                        .foregroundColor: NSColor.controlAccentColor
                    ]
                )
            }
        }
    }

    @objc private func handleRestoreClicked() {
        onRestore?(app)
    }
}
