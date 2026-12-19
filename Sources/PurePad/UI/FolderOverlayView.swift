import AppKit
import QuartzCore

/// Centered macOS 26/27 native Liquid Glass folder expansion overlay (`NSGlassEffectView`):
/// - Large rounded NSGlassEffectView panel with all controls embedded strictly inside `contentView`
/// - Floating capsule NSGlassEffectView editable title above the panel
/// - Fluid spring zoom-open from the folder icon rect (and reverse collapse)
/// - Pure CALayer 5x3 grid with multi-page 120Hz trackpad/arrow/dot paging, drag reorder, and seamless drag-out dissolution
@MainActor
final class FolderOverlayView: NSView, NSTextFieldDelegate {
    var onLaunchApp: ((AppItem) -> Void)?
    var onFolderUpdated: ((_ updatedFolder: FolderItem, _ dissolveIfSingle: Bool) -> Void)?
    var onRequestClose: (() -> Void)?

    var onDragOutBegan: ((_ app: AppItem, _ remainingFolder: FolderItem, _ windowPoint: CGPoint) -> Void)?
    var onDragOutMoved: ((_ windowPoint: CGPoint) -> Void)?
    var onDragOutEnded: ((_ windowPoint: CGPoint) -> Void)?

    private let iconCache: IconCache
    private(set) var folder: FolderItem?
    private var originIconRect: CGRect = .zero

    private let dimBackdropLayer = CALayer()

    // Floating Liquid Glass / Classic title host
    private let titleHostView = NSView()
    private let titleGlassView = NSGlassEffectView()
    private let titleGlassSlotView = FolderGlassSlotView()
    private let titleContentView = NSView()
    private let titleField = NSTextField()

    // Large rounded folder panel (Liquid Glass NSGlassEffectView or Classic macOS 15 frosted NSVisualEffectView)
    private let panelHostView = NSView()
    private let panelGlassView = NSGlassEffectView()
    private let panelGlassSlotView = FolderGlassSlotView()
    private let classicPanelBlurView = NSVisualEffectView()
    private let panelContentView = NSView()
    private let gridHostView = NSView()
    private let pagesContainerLayer = CALayer()
    private let pageIndicatorView = PageIndicatorView()
    private let dragOverlayView = PassthroughLayerView()
    private var isClassicStyle: Bool = false
    private var isEditingTitleText: Bool = false

    private let cols = 5
    private let rows = 3
    private var itemsPerPage: Int { cols * rows } // 15

    private var pageLayers: [CALayer] = []
    private var tileLayersByPage: [[AppIconLayer]] = []
    private var tileLookup: [String: AppIconLayer] = [:]
    private var currentPage: Int = 0
    private var pageCount: Int = 1

    // In-folder smooth paging
    private var scrollOffsetX: CGFloat = 0
    private var targetOffsetX: CGFloat = 0
    private var velocityX: CGFloat = 0
    private var isSpringAnimating: Bool = false
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var isTrackpadDragging: Bool = false
    private var rawDragOffsetX: CGFloat = 0
    private var dragTargetOffsetX: CGFloat = 0
    private var ignoreMomentum: Bool = false
    private var gestureStartPage: Int = 0
    private var recentDeltas: [(time: TimeInterval, delta: CGFloat)] = []
    private var lastWheelTime: TimeInterval = 0

    // In-folder tile drag state
    private weak var pressedTile: AppIconLayer?
    private var mouseDownPoint: CGPoint = .zero
    private var mouseDownOutsidePanel: Bool = false

    private struct FolderDrag {
        let app: AppItem
        let floatingLayer: AppIconLayer
        let grabOffset: CGPoint
        var currentIndex: Int
    }
    private var activeDrag: FolderDrag?
    private var isForwardingExternalDrag: Bool = false
    private var isDismissing: Bool = false

    private var cellWidth: CGFloat = 120
    private var cellHeight: CGFloat = 120
    private var gridOriginX: CGFloat = 32
    private var gridTopY: CGFloat = 380
    private var iconSize: CGFloat = 82

    private static let noImplicitActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull()
    ]

    init(iconCache: IconCache) {
        self.iconCache = iconCache
        super.init(frame: .zero)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        guard let rootLayer = self.layer else { return }
        rootLayer.actions = Self.noImplicitActions

        // Whisper-light backdrop dim (0.06 in Liquid Glass; 0.32 in Classic macOS 15)
        dimBackdropLayer.actions = Self.noImplicitActions
        dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
        dimBackdropLayer.opacity = 0.0
        rootLayer.addSublayer(dimBackdropLayer)

        // Floating title host (wraps Liquid Glass capsule OR Classic frameless white title)
        titleHostView.wantsLayer = true
        titleHostView.layer?.actions = Self.noImplicitActions
        addSubview(titleHostView)

        titleGlassView.style = .regular
        titleGlassView.tintColor = nil
        titleGlassView.cornerRadius = 24.0
        if #available(macOS 27.0, *) {
            titleGlassView.effectIsInteractive = true
        }
        titleGlassView.autoresizingMask = [.width, .height]
        titleHostView.addSubview(titleGlassView)

        titleGlassSlotView.wantsLayer = true
        titleGlassView.contentView = titleGlassSlotView

        titleContentView.wantsLayer = true
        titleContentView.translatesAutoresizingMaskIntoConstraints = true
        titleContentView.autoresizingMask = []
        titleContentView.layer?.cornerRadius = 24.0
        titleGlassSlotView.addSubview(titleContentView)

        titleField.wantsLayer = true
        titleField.isBordered = false
        titleField.isBezeled = false
        titleField.drawsBackground = false
        titleField.focusRingType = .none
        titleField.alignment = .center
        titleField.font = NSFont.systemFont(ofSize: 25, weight: .medium)
        titleField.textColor = .labelColor
        titleField.usesSingleLineMode = true
        titleField.lineBreakMode = .byTruncatingTail
        titleField.delegate = self
        titleContentView.addSubview(titleField)

        // Large rounded folder panel host
        panelHostView.wantsLayer = true
        panelHostView.layer?.actions = Self.noImplicitActions
        addSubview(panelHostView)

        // Native Liquid Glass panel (active in Liquid Glass modes)
        panelGlassView.style = .regular
        panelGlassView.tintColor = nil
        panelGlassView.cornerRadius = 38.0
        panelGlassView.wantsLayer = true
        panelGlassView.autoresizingMask = [.width, .height]
        panelGlassView.layer?.actions = Self.noImplicitActions
        panelHostView.addSubview(panelGlassView)

        // Classic macOS 15 frosted panel (active only in Classic macOS 15 mode)
        classicPanelBlurView.material = .hudWindow
        classicPanelBlurView.blendingMode = .withinWindow
        classicPanelBlurView.state = .active
        classicPanelBlurView.appearance = NSAppearance(named: .darkAqua)
        classicPanelBlurView.wantsLayer = true
        classicPanelBlurView.autoresizingMask = [.width, .height]
        classicPanelBlurView.layer?.cornerRadius = 34.0
        classicPanelBlurView.layer?.masksToBounds = true
        classicPanelBlurView.layer?.borderWidth = 1.0
        classicPanelBlurView.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        classicPanelBlurView.isHidden = true
        panelHostView.addSubview(classicPanelBlurView)

        // Permanent slot inside panelGlassView.contentView so reparenting panelContentView never alters its Auto Layout state
        panelGlassSlotView.wantsLayer = true
        panelGlassView.contentView = panelGlassSlotView

        // All folder panel content lives inside panelContentView
        panelContentView.wantsLayer = true
        panelContentView.translatesAutoresizingMaskIntoConstraints = true
        panelContentView.autoresizingMask = []
        panelContentView.layer?.cornerRadius = 38.0
        panelContentView.layer?.actions = Self.noImplicitActions
        panelGlassSlotView.addSubview(panelContentView)

        gridHostView.wantsLayer = true
        gridHostView.layer?.masksToBounds = true
        gridHostView.layer?.actions = Self.noImplicitActions
        gridHostView.autoresizingMask = [.width, .height]
        panelContentView.addSubview(gridHostView)

        pagesContainerLayer.actions = Self.noImplicitActions
        pagesContainerLayer.anchorPoint = CGPoint(x: 0, y: 0)
        gridHostView.layer?.addSublayer(pagesContainerLayer)

        pageIndicatorView.onSelectPage = { [weak self] page in
            self?.goToPage(page, animated: true)
        }
        panelContentView.addSubview(pageIndicatorView)

        // Top-most pass-through layer host for floating dragged icons
        dragOverlayView.autoresizingMask = [.width, .height]
        addSubview(dragOverlayView)

        applyVisualStyle()
    }

    func setClassicStyle(_ isClassic: Bool) {
        guard isClassicStyle != isClassic else { return }
        isClassicStyle = isClassic
        applyVisualStyle()
    }

    private func applyVisualStyle() {
        pageIndicatorView.setClassicStyle(isClassicStyle)

        if isClassicStyle {
            dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor

            // Classic frameless white title (subtle translucent pill only while editing)
            titleGlassView.isHidden = true
            if titleContentView.superview !== titleHostView {
                titleContentView.removeFromSuperview()
                titleContentView.translatesAutoresizingMaskIntoConstraints = true
                titleContentView.autoresizingMask = []
                titleHostView.addSubview(titleContentView)
            }
            titleContentView.frame = titleHostView.bounds
            titleContentView.layer?.cornerRadius = 12.0
            titleContentView.layer?.backgroundColor = isEditingTitleText
                ? NSColor.white.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
            titleContentView.layer?.borderWidth = isEditingTitleText ? 0.85 : 0
            titleContentView.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor

            titleField.font = NSFont.systemFont(ofSize: 27, weight: .medium)
            titleField.textColor = .white
            titleField.layer?.shadowColor = NSColor.black.cgColor
            titleField.layer?.shadowOpacity = 0.72
            titleField.layer?.shadowRadius = 4.0
            titleField.layer?.shadowOffset = CGSize(width: 0, height: -1)
            titleField.placeholderAttributedString = NSAttributedString(
                string: "文件夹名称",
                attributes: [
                    .foregroundColor: NSColor.white.withAlphaComponent(0.55),
                    .font: NSFont.systemFont(ofSize: 27, weight: .medium)
                ]
            )
            if let editor = titleField.currentEditor() as? NSTextView {
                editor.insertionPointColor = .white
            }

            // Classic Sequoia frosted panel
            panelGlassView.isHidden = true
            classicPanelBlurView.isHidden = false
            if panelContentView.superview !== classicPanelBlurView {
                panelContentView.removeFromSuperview()
                panelContentView.translatesAutoresizingMaskIntoConstraints = true
                panelContentView.autoresizingMask = []
                classicPanelBlurView.addSubview(panelContentView)
            }
            panelContentView.frame = classicPanelBlurView.bounds
            panelContentView.layer?.cornerRadius = 34.0
            panelContentView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        } else {
            dimBackdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor

            // Native macOS 26/27 Liquid Glass title capsule
            titleGlassView.isHidden = false
            titleGlassView.tintColor = nil
            if titleContentView.superview !== titleGlassSlotView {
                titleContentView.removeFromSuperview()
                titleContentView.translatesAutoresizingMaskIntoConstraints = true
                titleContentView.autoresizingMask = []
                titleGlassSlotView.addSubview(titleContentView)
            }
            titleContentView.frame = titleGlassSlotView.bounds
            titleContentView.layer?.cornerRadius = 24.0
            titleContentView.layer?.backgroundColor = NSColor.clear.cgColor
            titleContentView.layer?.borderWidth = 0

            titleField.font = NSFont.systemFont(ofSize: 25, weight: .medium)
            titleField.textColor = .labelColor
            titleField.layer?.shadowOpacity = 0
            effectiveAppearance.performAsCurrentDrawingAppearance {
                titleField.placeholderAttributedString = NSAttributedString(
                    string: "文件夹名称",
                    attributes: [
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .font: NSFont.systemFont(ofSize: 25, weight: .medium)
                    ]
                )
                if let editor = titleField.currentEditor() as? NSTextView {
                    editor.insertionPointColor = .labelColor
                }
            }

            // Native macOS 26/27 Liquid Glass panel
            classicPanelBlurView.isHidden = true
            panelGlassView.isHidden = false
            panelGlassView.tintColor = nil
            if panelContentView.superview !== panelGlassSlotView {
                panelContentView.removeFromSuperview()
                panelContentView.translatesAutoresizingMaskIntoConstraints = true
                panelContentView.autoresizingMask = []
                panelGlassSlotView.addSubview(panelContentView)
            }
            panelContentView.frame = panelGlassSlotView.bounds
            panelContentView.layer?.cornerRadius = 38.0
            panelContentView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        let appearance = effectiveAppearance
        for tile in tileLookup.values {
            tile.updateAppearance(appearance, isClassicStyle: isClassicStyle)
        }
    }

    // MARK: - Fluid Open / Close Animations

    func present(folder: FolderItem, fromIconRect iconRect: CGRect, inBounds containerBounds: CGRect) {
        self.folder = folder
        self.originIconRect = iconRect
        self.isDismissing = false
        self.isForwardingExternalDrag = false
        self.frame = containerBounds
        self.isHidden = false
        self.alphaValue = 1.0

        currentPage = 0
        titleField.stringValue = folder.name

        layoutPanelGeometry()
        rebuildFolderGridLayers()
        snapImmediately(toPage: 0)

        let panelFrame = panelHostView.frame
        let startScaleX = max(0.14, iconRect.width / max(1, panelFrame.width))
        let startScaleY = max(0.14, iconRect.height / max(1, panelFrame.height))
        let dx = iconRect.midX - panelFrame.midX
        let dy = iconRect.midY - panelFrame.midY

        var startTransform = CATransform3DIdentity
        startTransform = CATransform3DTranslate(startTransform, dx, dy, 0)
        startTransform = CATransform3DScale(startTransform, startScaleX, startScaleY, 1.0)

        centerAnchorPoint(of: panelHostView.layer, in: panelFrame)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimBackdropLayer.opacity = 0.0
        titleHostView.layer?.opacity = 0.0
        titleHostView.layer?.transform = CATransform3DMakeTranslation(0, -10, 0)
        panelHostView.layer?.opacity = 0.0
        panelHostView.layer?.transform = startTransform
        CATransaction.commit()

        let appleEaseOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        CATransaction.begin()
        let dimFade = CABasicAnimation(keyPath: "opacity")
        dimFade.fromValue = 0.0
        dimFade.toValue = 1.0
        dimFade.duration = 0.24
        dimFade.timingFunction = appleEaseOut
        dimBackdropLayer.opacity = 1.0
        dimBackdropLayer.add(dimFade, forKey: "folderDimIn")

        let titleFade = CABasicAnimation(keyPath: "opacity")
        titleFade.fromValue = 0.0
        titleFade.toValue = 1.0
        titleFade.duration = 0.24
        titleFade.timingFunction = appleEaseOut
        titleHostView.layer?.opacity = 1.0
        titleHostView.layer?.add(titleFade, forKey: "folderTitleFadeIn")

        let titleSlide = CASpringAnimation(keyPath: "transform")
        titleSlide.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, -10, 0))
        titleSlide.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        titleSlide.stiffness = 260
        titleSlide.damping = 26
        titleSlide.duration = titleSlide.settlingDuration
        titleHostView.layer?.transform = CATransform3DIdentity
        titleHostView.layer?.add(titleSlide, forKey: "folderTitleSlideIn")

        let panelFade = CABasicAnimation(keyPath: "opacity")
        panelFade.fromValue = 0.0
        panelFade.toValue = 1.0
        panelFade.duration = 0.16
        panelFade.timingFunction = appleEaseOut
        panelHostView.layer?.opacity = 1.0
        panelHostView.layer?.add(panelFade, forKey: "folderPanelFadeIn")

        let panelSpring = CASpringAnimation(keyPath: "transform")
        panelSpring.fromValue = NSValue(caTransform3D: startTransform)
        panelSpring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        panelSpring.stiffness = 265.0
        panelSpring.damping = 27.5
        panelSpring.mass = 1.0
        panelSpring.duration = panelSpring.settlingDuration
        panelHostView.layer?.transform = CATransform3DIdentity
        panelHostView.layer?.add(panelSpring, forKey: "folderPanelZoomIn")
        CATransaction.commit()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            invalidateDisplayLink()
        }
    }

    func dismiss(toIconRect iconRect: CGRect?, completion: @escaping @MainActor () -> Void) {
        guard !isDismissing else { return }
        isDismissing = true
        commitTitleEditIfNeeded()
        invalidateDisplayLink()

        let targetRect = iconRect ?? originIconRect
        let panelFrame = panelHostView.frame
        let endScaleX = max(0.14, targetRect.width / max(1, panelFrame.width))
        let endScaleY = max(0.14, targetRect.height / max(1, panelFrame.height))
        let dx = targetRect.midX - panelFrame.midX
        let dy = targetRect.midY - panelFrame.midY

        var endTransform = CATransform3DIdentity
        endTransform = CATransform3DTranslate(endTransform, dx, dy, 0)
        endTransform = CATransform3DScale(endTransform, endScaleX, endScaleY, 1.0)

        centerAnchorPoint(of: panelHostView.layer, in: panelFrame)

        let duration: CFTimeInterval = 0.21
        let timing = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                self?.clearFolderLayersAfterClose()
                self?.isHidden = true
                self?.folder = nil
                self?.isDismissing = false
                completion()
            }
        }

        let dimFade = CABasicAnimation(keyPath: "opacity")
        dimFade.fromValue = dimBackdropLayer.presentation()?.opacity ?? dimBackdropLayer.opacity
        dimFade.toValue = 0.0
        dimFade.duration = duration
        dimFade.timingFunction = timing
        dimBackdropLayer.opacity = 0.0
        dimBackdropLayer.add(dimFade, forKey: "folderDimOut")

        let titleFade = CABasicAnimation(keyPath: "opacity")
        titleFade.fromValue = titleHostView.layer?.presentation()?.opacity ?? 1.0
        titleFade.toValue = 0.0
        titleFade.duration = duration * 0.72
        titleFade.timingFunction = timing
        titleHostView.layer?.opacity = 0.0
        titleHostView.layer?.add(titleFade, forKey: "folderTitleOut")

        let panelFade = CABasicAnimation(keyPath: "opacity")
        panelFade.fromValue = panelHostView.layer?.presentation()?.opacity ?? 1.0
        panelFade.toValue = 0.0
        panelFade.duration = duration
        panelFade.timingFunction = timing
        panelHostView.layer?.opacity = 0.0
        panelHostView.layer?.add(panelFade, forKey: "folderPanelFadeOut")

        let panelZoom = CABasicAnimation(keyPath: "transform")
        panelZoom.fromValue = NSValue(caTransform3D: panelHostView.layer?.presentation()?.transform ?? CATransform3DIdentity)
        panelZoom.toValue = NSValue(caTransform3D: endTransform)
        panelZoom.duration = duration
        panelZoom.timingFunction = timing
        panelHostView.layer?.transform = endTransform
        panelHostView.layer?.add(panelZoom, forKey: "folderPanelZoomOut")

        CATransaction.commit()
    }

    private func fadeVisualsForDragOutHandoff() {
        commitTitleEditIfNeeded()
        invalidateDisplayLink()

        let duration: CFTimeInterval = 0.15
        CATransaction.begin()
        for layer in [dimBackdropLayer, titleHostView.layer, panelHostView.layer].compactMap({ $0 }) {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0.0
            fade.duration = duration
            layer.opacity = 0.0
            layer.add(fade, forKey: "dragOutFade")
        }
        CATransaction.commit()
    }

    var isEditingTitle: Bool {
        guard let window else { return false }
        return window.firstResponder === titleField.currentEditor() || window.firstResponder === titleField
    }

    func goToPreviousPage() {
        guard pageCount > 1 else { return }
        goToPage(max(0, currentPage - 1), animated: true)
    }

    func goToNextPage() {
        guard pageCount > 1 else { return }
        goToPage(min(pageCount - 1, currentPage + 1), animated: true)
    }

    // MARK: - Layout

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualStyle()
    }

    override func layout() {
        super.layout()
        guard !isHidden, !isForwardingExternalDrag else { return }
        layoutPanelGeometry()
        layoutFolderGridTiles(animated: false)
        if !isTrackpadDragging && !isSpringAnimating {
            snapImmediately(toPage: currentPage)
        }
    }

    private func layoutPanelGeometry() {
        let w = bounds.width
        let h = bounds.height
        guard w > 100, h > 100 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimBackdropLayer.frame = bounds
        panelHostView.layer?.removeAllAnimations()
        panelHostView.layer?.transform = CATransform3DIdentity
        panelHostView.layer?.anchorPoint = CGPoint(x: 0, y: 0)
        CATransaction.commit()

        let panelW = floor(min(840.0, max(540.0, w * 0.56)))
        let panelH = floor(min(540.0, max(400.0, h * 0.56)))
        let panelX = floor((w - panelW) * 0.5)
        let panelY = floor((h - panelH) * 0.5 - 20.0)
        let panelFrame = CGRect(x: panelX, y: panelY, width: panelW, height: panelH)

        panelHostView.frame = panelFrame
        panelGlassView.frame = panelHostView.bounds
        panelGlassView.cornerRadius = 38.0
        classicPanelBlurView.frame = panelHostView.bounds
        panelContentView.frame = panelHostView.bounds
        gridHostView.frame = panelContentView.bounds
        dragOverlayView.frame = bounds

        // Floating title host above the folder panel
        let titleW = min(360.0, panelW - 100.0)
        let titleH: CGFloat = 48.0
        let titleX = floor((w - titleW) * 0.5)
        let titleY = floor(panelFrame.maxY + 20.0)
        titleHostView.frame = CGRect(x: titleX, y: titleY, width: titleW, height: titleH)
        titleGlassView.frame = titleHostView.bounds
        titleGlassView.cornerRadius = titleH * 0.5
        titleContentView.frame = titleHostView.bounds
        titleField.frame = CGRect(x: 20, y: 8, width: titleW - 40, height: titleH - 14)

        pageIndicatorView.frame = CGRect(x: 0, y: 14, width: panelW, height: 28)
    }

    private func clearFolderLayersAfterClose() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in pageLayers {
            layer.removeFromSuperlayer()
        }
        pageLayers.removeAll()
        tileLayersByPage.removeAll()
        tileLookup.removeAll()
        CATransaction.commit()
    }

    private func rebuildFolderGridLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for layer in pageLayers {
            layer.removeFromSuperlayer()
        }
        pageLayers.removeAll(keepingCapacity: true)
        tileLayersByPage.removeAll(keepingCapacity: true)
        tileLookup.removeAll(keepingCapacity: true)

        guard let folder else {
            pageCount = 1
            CATransaction.commit()
            return
        }

        let apps = folder.apps
        pageCount = max(1, (apps.count + itemsPerPage - 1) / itemsPerPage)
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        for p in 0..<pageCount {
            let pageLayer = CALayer()
            pageLayer.actions = Self.noImplicitActions
            pagesContainerLayer.addSublayer(pageLayer)
            pageLayers.append(pageLayer)

            let start = p * itemsPerPage
            let end = min(start + itemsPerPage, apps.count)
            var tiles: [AppIconLayer] = []
            if start < end {
                for app in apps[start..<end] {
                    let tile = AppIconLayer(
                        entry: .app(app),
                        iconCache: iconCache,
                        backingScale: backingScale,
                        appearance: effectiveAppearance,
                        isClassicStyle: isClassicStyle
                    )
                    pageLayer.addSublayer(tile)
                    tiles.append(tile)
                    tileLookup[app.id] = tile
                }
            }
            tileLayersByPage.append(tiles)
        }

        layoutFolderGridTiles(animated: false)
        CATransaction.commit()
    }

    private func layoutFolderGridTiles(animated: Bool) {
        let panelW = gridHostView.bounds.width
        let panelH = gridHostView.bounds.height
        guard panelW > 50, panelH > 50 else { return }

        let padX: CGFloat = 34.0
        let padTop: CGFloat = 28.0
        let padBottom: CGFloat = pageCount > 1 ? 46.0 : 28.0

        let gridW = panelW - padX * 2
        let gridH = panelH - padTop - padBottom
        cellWidth = floor(gridW / CGFloat(cols))
        cellHeight = floor(gridH / CGFloat(rows))
        let actualW = cellWidth * CGFloat(cols)
        let actualH = cellHeight * CGFloat(rows)
        gridOriginX = floor((panelW - actualW) * 0.5)
        gridTopY = floor(panelH - padTop - (gridH - actualH) * 0.5)
        iconSize = floor(min(cellWidth * 0.60, cellHeight * 0.60, 88.0))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pagesContainerLayer.bounds = CGRect(x: 0, y: 0, width: panelW * CGFloat(pageCount), height: panelH)

        let draggedID = activeDrag?.app.id

        for (p, pageLayer) in pageLayers.enumerated() {
            pageLayer.frame = CGRect(x: floor(CGFloat(p) * panelW), y: 0, width: panelW, height: panelH)
            for (idx, tile) in tileLayersByPage[p].enumerated() {
                tile.layoutTile(cellSize: CGSize(width: cellWidth, height: cellHeight), iconSize: iconSize)
                tile.anchorPoint = CGPoint(x: 0, y: 0)
                tile.isHidden = (tile.entryID == draggedID)
                let col = idx % cols
                let row = idx / cols
                let pos = CGPoint(
                    x: gridOriginX + CGFloat(col) * cellWidth,
                    y: gridTopY - CGFloat(row + 1) * cellHeight
                )
                if animated && tile.entryID != draggedID {
                    tile.animatePosition(to: pos)
                } else {
                    tile.position = pos
                }
            }
        }
        CATransaction.commit()
    }

    private func centerAnchorPoint(of layer: CALayer?, in frame: CGRect) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: frame.midX, y: frame.midY)
        layer.bounds = CGRect(origin: .zero, size: frame.size)
        CATransaction.commit()
    }

    // MARK: - In-Folder Smooth Paging

    private var folderPageWidth: CGFloat {
        max(1.0, gridHostView.bounds.width)
    }

    private func goToPage(_ page: Int, animated: Bool) {
        let clamped = max(0, min(page, pageCount - 1))
        currentPage = clamped
        if animated {
            targetOffsetX = CGFloat(clamped) * folderPageWidth
            isSpringAnimating = true
            startDisplayLink()
            updatePageDots()
        } else {
            snapImmediately(toPage: clamped)
        }
    }

    private func snapImmediately(toPage page: Int) {
        stopDisplayLink()
        isSpringAnimating = false
        isTrackpadDragging = false
        velocityX = 0
        let clamped = max(0, min(page, pageCount - 1))
        currentPage = clamped
        scrollOffsetX = CGFloat(clamped) * folderPageWidth
        targetOffsetX = scrollOffsetX
        rawDragOffsetX = scrollOffsetX
        dragTargetOffsetX = scrollOffsetX
        applyScrollPosition()
        updatePageDots()
    }

    private func applyScrollPosition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pagesContainerLayer.position = CGPoint(x: -scrollOffsetX, y: 0)
        CATransaction.commit()
    }

    private func updatePageDots() {
        let progress = folderPageWidth > 0 ? (scrollOffsetX / folderPageWidth) : 0
        pageIndicatorView.update(pageCount: pageCount, progress: progress)
    }

    private func startDisplayLink() {
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(onTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if displayLink?.isPaused != false {
            lastFrameTimestamp = 0
            displayLink?.isPaused = false
        }
    }

    private func stopDisplayLink() {
        displayLink?.isPaused = true
        lastFrameTimestamp = 0
    }

    func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = 0
    }

    @objc private func onTick(_ link: CADisplayLink) {
        let now = link.targetTimestamp > 0 ? link.targetTimestamp : CACurrentMediaTime()
        let dt = lastFrameTimestamp == 0
            ? (link.duration > 0 ? min(link.duration, 1.0 / 60.0) : (1.0 / 120.0))
            : min(max(now - lastFrameTimestamp, 0.002), 1.0 / 30.0)
        lastFrameTimestamp = now

        if isTrackpadDragging {
            let alpha = 1.0 - exp(-CGFloat(dt) * 38.0)
            scrollOffsetX += (dragTargetOffsetX - scrollOffsetX) * alpha
            applyScrollPosition()
            updatePageDots()
            return
        }

        guard isSpringAnimating else {
            stopDisplayLink()
            return
        }

        let stiffness: CGFloat = 95.0
        let damping: CGFloat = 19.8
        var remaining = CGFloat(dt)
        while remaining > 0 {
            let step = min(remaining, 0.004)
            let acc = -stiffness * (scrollOffsetX - targetOffsetX) - damping * velocityX
            velocityX += acc * step
            scrollOffsetX += velocityX * step
            remaining -= step
        }

        if abs(scrollOffsetX - targetOffsetX) < 0.25 && abs(velocityX) < 3.0 {
            scrollOffsetX = round(targetOffsetX)
            velocityX = 0
            isSpringAnimating = false
            stopDisplayLink()
        }
        applyScrollPosition()
        updatePageDots()
    }

    override func scrollWheel(with event: NSEvent) {
        guard pageCount > 1, activeDrag == nil, !isForwardingExternalDrag else { return }

        if !event.hasPreciseScrollingDeltas {
            let now = event.timestamp
            guard now - lastWheelTime > 0.40 else { return }
            let d = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            guard abs(d) > 0.1 else { return }
            lastWheelTime = now
            if d < 0 { goToNextPage() } else { goToPreviousPage() }
            return
        }

        if event.momentumPhase != [] {
            if ignoreMomentum && (event.momentumPhase == .ended || event.momentumPhase == .cancelled) {
                ignoreMomentum = false
            }
            return
        }

        let maxOff = CGFloat(pageCount - 1) * folderPageWidth
        switch event.phase {
        case .began:
            isSpringAnimating = false
            isTrackpadDragging = true
            ignoreMomentum = false
            gestureStartPage = currentPage
            rawDragOffsetX = scrollOffsetX
            dragTargetOffsetX = scrollOffsetX
            recentDeltas.removeAll(keepingCapacity: true)
            startDisplayLink()
        case .changed:
            rawDragOffsetX -= event.scrollingDeltaX
            if rawDragOffsetX < 0 {
                dragTargetOffsetX = rawDragOffsetX * 0.30
            } else if rawDragOffsetX > maxOff {
                dragTargetOffsetX = maxOff + (rawDragOffsetX - maxOff) * 0.30
            } else {
                dragTargetOffsetX = rawDragOffsetX
            }
            let now = event.timestamp
            recentDeltas.append((now, -event.scrollingDeltaX))
            recentDeltas.removeAll { now - $0.time > 0.085 }
        case .ended, .cancelled:
            guard isTrackpadDragging else { return }
            isTrackpadDragging = false
            ignoreMomentum = true
            let base = CGFloat(gestureStartPage) * folderPageWidth
            let dist = dragTargetOffsetX - base
            var vel: CGFloat = 0
            if recentDeltas.count >= 2, let f = recentDeltas.first, let l = recentDeltas.last, l.time - f.time > 0.004 {
                vel = recentDeltas.reduce(0) { $0 + $1.delta } / CGFloat(l.time - f.time)
            }
            var target = gestureStartPage
            if vel > 380 || dist > folderPageWidth * 0.22 {
                target = min(pageCount - 1, gestureStartPage + 1)
            } else if vel < -380 || dist < -folderPageWidth * 0.22 {
                target = max(0, gestureStartPage - 1)
            }
            velocityX = 0
            goToPage(target, animated: true)
            recentDeltas.removeAll(keepingCapacity: true)
        default:
            break
        }
    }

    // MARK: - Title Editing (NSTextFieldDelegate)

    func commitTitleEditIfNeeded() {
        guard var currentFolder = folder else { return }
        if isEditingTitle {
            window?.makeFirstResponder(nil)
        }
        let cleaned = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleaned.isEmpty ? "新建文件夹" : cleaned
        titleField.stringValue = finalName
        if currentFolder.name != finalName {
            currentFolder.name = finalName
            self.folder = currentFolder
            onFolderUpdated?(currentFolder, false)
        }
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        isEditingTitleText = true
        applyVisualStyle()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        isEditingTitleText = false
        applyVisualStyle()
        commitTitleEditIfNeeded()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            commitTitleEditIfNeeded()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if let folder {
                titleField.stringValue = folder.name
            }
            window?.makeFirstResponder(nil)
            return true
        default:
            return false
        }
    }

    // MARK: - Pointer Click, In-Folder Drag Reorder & Drag-Out Dissolution

    override func mouseDown(with event: NSEvent) {
        guard !isDismissing, !isForwardingExternalDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        pressedTile?.setPressed(false)
        pressedTile = nil
        mouseDownOutsidePanel = false

        if titleHostView.frame.contains(point) {
            window?.makeFirstResponder(titleField)
            return
        }

        if isEditingTitle {
            commitTitleEditIfNeeded()
        }

        if !panelHostView.frame.contains(point) {
            mouseDownOutsidePanel = true
            return
        }

        if let tile = hitTestTile(atViewPoint: point) {
            pressedTile = tile
            tile.setPressed(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let windowPoint = event.locationInWindow
        if isForwardingExternalDrag {
            onDragOutMoved?(windowPoint)
            return
        }

        let point = convert(windowPoint, from: nil)

        if activeDrag != nil {
            updateFolderDrag(atViewPoint: point, windowPoint: windowPoint)
            return
        }

        let distance = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y)
        if distance > 7.0 {
            mouseDownOutsidePanel = false
            if let tile = pressedTile, let app = tile.appItem {
                beginFolderDrag(of: tile, app: app, atViewPoint: point)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        let windowPoint = event.locationInWindow
        if isForwardingExternalDrag {
            isForwardingExternalDrag = false
            onDragOutEnded?(windowPoint)
            clearFolderLayersAfterClose()
            isHidden = true
            folder = nil
            return
        }

        let point = convert(windowPoint, from: nil)

        if activeDrag != nil {
            finishFolderDrag()
            pressedTile = nil
            mouseDownOutsidePanel = false
            return
        }

        defer {
            pressedTile?.setPressed(false)
            pressedTile = nil
            mouseDownOutsidePanel = false
        }

        if let tile = pressedTile, let app = tile.appItem {
            if hitTestTile(atViewPoint: point) === tile {
                onLaunchApp?(app)
            }
            return
        }

        if mouseDownOutsidePanel {
            let dist = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y)
            if dist <= 10 {
                onRequestClose?()
            }
        }
    }

    private func beginFolderDrag(of tile: AppIconLayer, app: AppItem, atViewPoint point: CGPoint) {
        guard let dragHostLayer = dragOverlayView.layer,
              let folder,
              let startIndex = folder.apps.firstIndex(where: { $0.id == app.id }) else { return }

        tile.setPressed(false)
        pressedTile = nil

        let floating = tile.makeFloatingDragClone(iconCache: iconCache)
        let tileCenterInView = dragHostLayer.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), from: tile)
        let grabOffset = CGPoint(x: tileCenterInView.x - point.x, y: tileCenterInView.y - point.y)

        floating.position = CGPoint(x: point.x + grabOffset.x, y: point.y + grabOffset.y)
        floating.zPosition = 600
        dragHostLayer.addSublayer(floating)

        let lift = CASpringAnimation(keyPath: "transform")
        lift.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        lift.toValue = NSValue(caTransform3D: CATransform3DMakeScale(1.12, 1.12, 1.0))
        lift.stiffness = 360
        lift.damping = 26
        lift.duration = lift.settlingDuration
        floating.transform = CATransform3DMakeScale(1.12, 1.12, 1.0)
        floating.opacity = 0.94
        floating.add(lift, forKey: "folderDragLift")

        tile.isHidden = true

        activeDrag = FolderDrag(
            app: app,
            floatingLayer: floating,
            grabOffset: grabOffset,
            currentIndex: startIndex
        )
    }

    private func updateFolderDrag(atViewPoint point: CGPoint, windowPoint: CGPoint) {
        guard var drag = activeDrag, var currentFolder = folder else { return }

        let floatingCenter = CGPoint(x: point.x + drag.grabOffset.x, y: point.y + drag.grabOffset.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drag.floatingLayer.position = floatingCenter
        CATransaction.commit()

        let escapeBounds = panelHostView.frame.insetBy(dx: -12, dy: -12)
        if !escapeBounds.contains(point) {
            drag.floatingLayer.removeFromSuperlayer()
            activeDrag = nil

            currentFolder.apps.removeAll { $0.id == drag.app.id }
            self.folder = currentFolder
            isForwardingExternalDrag = true

            fadeVisualsForDragOutHandoff()
            onDragOutBegan?(drag.app, currentFolder, windowPoint)
            return
        }

        let pointInPanel = convert(floatingCenter, to: gridHostView)
        let relX = pointInPanel.x - gridOriginX
        let relY = gridTopY - pointInPanel.y
        let col = max(0, min(cols - 1, Int(floor(relX / max(1, cellWidth)))))
        let row = max(0, min(rows - 1, Int(floor(relY / max(1, cellHeight)))))
        let pageBase = currentPage * itemsPerPage
        let targetIndex = max(0, min(pageBase + row * cols + col, currentFolder.apps.count - 1))

        if targetIndex != drag.currentIndex {
            let moved = currentFolder.apps.remove(at: drag.currentIndex)
            currentFolder.apps.insert(moved, at: targetIndex)
            self.folder = currentFolder
            drag.currentIndex = targetIndex
            activeDrag = drag

            syncTilesToCurrentFolder(animated: true)
        }
    }

    private func syncTilesToCurrentFolder(animated: Bool) {
        guard let folder else { return }
        let apps = folder.apps
        pageCount = max(1, (apps.count + itemsPerPage - 1) / itemsPerPage)

        for p in 0..<pageCount {
            let start = p * itemsPerPage
            let end = min(start + itemsPerPage, apps.count)
            var tiles: [AppIconLayer] = []
            if start < end {
                for app in apps[start..<end] {
                    if let tile = tileLookup[app.id] {
                        if tile.superlayer !== pageLayers[p] {
                            tile.removeFromSuperlayer()
                            pageLayers[p].addSublayer(tile)
                        }
                        tiles.append(tile)
                    }
                }
            }
            tileLayersByPage[p] = tiles
        }
        layoutFolderGridTiles(animated: animated)
    }

    private func finishFolderDrag() {
        guard let drag = activeDrag, let currentFolder = folder else { return }
        let floating = drag.floatingLayer
        activeDrag = nil

        if let landedTile = tileLookup[drag.app.id], let dragHostLayer = dragOverlayView.layer {
            landedTile.isHidden = true
            let destCenter = dragHostLayer.convert(CGPoint(x: landedTile.bounds.midX, y: landedTile.bounds.midY), from: landedTile)

            CATransaction.begin()
            CATransaction.setCompletionBlock {
                floating.removeFromSuperlayer()
                landedTile.isHidden = false
            }

            let settlePos = CASpringAnimation(keyPath: "position")
            settlePos.fromValue = NSValue(point: floating.position)
            settlePos.toValue = NSValue(point: destCenter)
            settlePos.stiffness = 310
            settlePos.damping = 30
            settlePos.duration = min(0.22, settlePos.settlingDuration)
            floating.position = destCenter
            floating.add(settlePos, forKey: "folderDropPos")

            let settleScale = CASpringAnimation(keyPath: "transform")
            settleScale.fromValue = NSValue(caTransform3D: floating.transform)
            settleScale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            settleScale.stiffness = 310
            settleScale.damping = 30
            settleScale.duration = min(0.22, settleScale.settlingDuration)
            floating.transform = CATransform3DIdentity
            floating.opacity = 1.0
            floating.add(settleScale, forKey: "folderDropScale")
            CATransaction.commit()
        } else {
            floating.removeFromSuperlayer()
        }

        onFolderUpdated?(currentFolder, false)
    }

    private func hitTestTile(atViewPoint viewPoint: CGPoint) -> AppIconLayer? {
        guard currentPage >= 0 && currentPage < tileLayersByPage.count else { return nil }
        guard let rootLayer = self.layer else { return nil }

        for tile in tileLayersByPage[currentPage] where !tile.isHidden {
            let pointInTile = tile.convert(viewPoint, from: rootLayer)
            if tile.hitTestInteractiveArea(pointInTile: pointInTile) {
                return tile
            }
        }
        return nil
    }
}

/// Transparent layer-backed NSView that passes all pointer events through to views beneath it.
@MainActor
private final class PassthroughLayerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Slot host inside `NSGlassEffectView.contentView` that avoids double autoresizing deltas
/// on the first Auto Layout pass.
@MainActor
private final class FolderGlassSlotView: NSView {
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
