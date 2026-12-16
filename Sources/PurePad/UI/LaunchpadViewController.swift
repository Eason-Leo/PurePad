import AppKit
import QuartzCore

/// Coordinates:
/// - Fullscreen real-time `behindWindow` system blur + warm dark dimming veil (Dock stays visible below)
/// - Automatic MacBook Notch vs External Display layout adaptation (search bar position/width + Dock avoidance)
/// - 8x5 pure-CALayer grid with batched dark Liquid Glass folder tiles
/// - Left & right circular `<` / `>` dark glass page buttons + minimalist frameless page dots
/// - Dark Liquid Glass expanded folder overlay
@MainActor
final class LaunchpadViewController: NSViewController {
    var onLaunchApp: ((AppItem) -> Void)?
    var onLayoutDidChange: ((LaunchpadLayout) -> Void)?
    var onDismissRequested: (() -> Void)?

    var onRefreshAppsRequested: (() -> Void)?
    var onRevealLayoutFileRequested: (() -> Void)?
    var onResetLayoutRequested: (() -> Void)?
    var onSelectAppearanceModeRequested: ((AppearanceMode) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?
    var onQuitAppRequested: (() -> Void)?

    struct ScreenLayoutContext {
        var hasNotch: Bool
        var safeTop: CGFloat
        var menuBarTop: CGFloat
        var dockBottom: CGFloat
        var dockLeft: CGFloat
        var dockRight: CGFloat
        var notchLeftWidth: CGFloat

        static func from(screen: NSScreen) -> ScreenLayoutContext {
            let frame = screen.frame
            let visible = screen.visibleFrame
            let safeTop = screen.safeAreaInsets.top
            let auxLeft = screen.auxiliaryTopLeftArea
            let hasNotch = safeTop > 0 || auxLeft != nil

            let dockBottom = max(0, visible.minY - frame.minY)
            let dockLeft = max(0, visible.minX - frame.minX)
            let dockRight = max(0, frame.maxX - visible.maxX)
            let menuBarTop = max(safeTop, max(0, frame.maxY - visible.maxY))
            let notchLeftWidth = auxLeft?.width ?? 0

            return ScreenLayoutContext(
                hasNotch: hasNotch,
                safeTop: safeTop,
                menuBarTop: menuBarTop,
                dockBottom: dockBottom,
                dockLeft: dockLeft,
                dockRight: dockRight,
                notchLeftWidth: notchLeftWidth
            )
        }
    }

    private let iconCache: IconCache
    private var currentLayout = LaunchpadLayout(pages: [[]])
    private var currentAppearanceMode: AppearanceMode = .system
    private var openFolderID: String?
    private var screenContext: ScreenLayoutContext

    // Mode A (Follow System / Light / Dark): Fullscreen pure native Liquid Glass backdrop
    private let backgroundGlassView = NSGlassEffectView()
    private let glassContentRoot = NSView()

    // Mode B (Classic macOS 15):
    // - Static custom wallpaper -> cached Gaussian blur + 22% dark scrim (hides open windows behind)
    // - Built-in dynamic/aerial wallpaper (DefaultDesktop.heic placeholder) -> live .fullScreenUI behindWindow blur
    private let classicBackgroundView = NSView()
    private let classicLiveBlurView = NSVisualEffectView()
    private let classicWallpaperLayer = CALayer()
    private let classicDimmingLayer = CALayer()
    private var hasCustomClassicWallpaper: Bool = false

    // Foreground content host
    private let contentHostView = NSView()
    private let gridView: LaunchpadGridView
    private let searchBarView = SearchBarView()
    private let pageIndicatorView = PageIndicatorView()
    private let folderOverlayView: FolderOverlayView

    private nonisolated(unsafe) var keyMonitor: Any?

    init(iconCache: IconCache, initialScreen: NSScreen) {
        self.iconCache = iconCache
        self.screenContext = ScreenLayoutContext.from(screen: initialScreen)
        self.gridView = LaunchpadGridView(iconCache: iconCache)
        self.folderOverlayView = FolderOverlayView(iconCache: iconCache)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    override func loadView() {
        let root = NSView(frame: NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
        root.wantsLayer = true
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHierarchy()
        setupBindings()
        installKeyboardMonitor()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutSubviews()
    }

    private func setupHierarchy() {
        // 1A. Classic macOS 15 backdrop (static cached wallpaper blur OR live .fullScreenUI fallback for dynamic wallpapers)
        classicBackgroundView.wantsLayer = true
        classicBackgroundView.frame = view.bounds
        classicBackgroundView.autoresizingMask = [.width, .height]
        classicBackgroundView.isHidden = true
        view.addSubview(classicBackgroundView)

        classicLiveBlurView.material = .fullScreenUI
        classicLiveBlurView.blendingMode = .behindWindow
        classicLiveBlurView.state = .inactive
        classicLiveBlurView.appearance = NSAppearance(named: .darkAqua)
        classicLiveBlurView.frame = classicBackgroundView.bounds
        classicLiveBlurView.autoresizingMask = [.width, .height]
        classicBackgroundView.addSubview(classicLiveBlurView)

        classicWallpaperLayer.contentsGravity = .resizeAspectFill
        classicWallpaperLayer.masksToBounds = true
        classicWallpaperLayer.isHidden = true
        classicWallpaperLayer.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
        classicBackgroundView.layer?.addSublayer(classicWallpaperLayer)

        classicDimmingLayer.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        classicDimmingLayer.isHidden = true
        classicDimmingLayer.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
        classicBackgroundView.layer?.addSublayer(classicDimmingLayer)

        // 1B. Fullscreen pure native NSGlassEffectView (style = .regular, cornerRadius = 0, tintColor = nil)
        backgroundGlassView.wantsLayer = true
        backgroundGlassView.style = .regular
        backgroundGlassView.cornerRadius = 0
        backgroundGlassView.tintColor = nil
        backgroundGlassView.frame = view.bounds
        backgroundGlassView.autoresizingMask = [.width, .height]
        view.addSubview(backgroundGlassView)

        glassContentRoot.wantsLayer = true
        glassContentRoot.frame = backgroundGlassView.bounds
        glassContentRoot.autoresizingMask = [.width, .height]
        backgroundGlassView.contentView = glassContentRoot

        // 2. All foreground Launchpad UI hosted inside glassContentRoot (or view when in Classic macOS 15 mode)
        contentHostView.wantsLayer = true
        contentHostView.frame = glassContentRoot.bounds
        contentHostView.autoresizingMask = [.width, .height]
        glassContentRoot.addSubview(contentHostView)

        gridView.frame = contentHostView.bounds
        gridView.autoresizingMask = [.width, .height]
        contentHostView.addSubview(gridView)

        contentHostView.addSubview(searchBarView)
        contentHostView.addSubview(pageIndicatorView)

        // 3. Expanded folder overlay (Liquid Glass or Classic Sequoia frosted panel)
        folderOverlayView.frame = contentHostView.bounds
        folderOverlayView.autoresizingMask = [.width, .height]
        folderOverlayView.isHidden = true
        contentHostView.addSubview(folderOverlayView)

        applyAppearanceVisualHierarchy()
    }

    private func setupBindings() {
        gridView.onLaunchApp = { [weak self] app in
            self?.onLaunchApp?(app)
        }
        gridView.onOpenFolder = { [weak self] folder, iconRect in
            self?.openFolder(folder, fromIconRect: iconRect)
        }
        gridView.onLayoutDidChange = { [weak self] updatedLayout in
            guard let self else { return }
            self.currentLayout = updatedLayout
            self.onLayoutDidChange?(updatedLayout)
        }
        gridView.onDismissRequested = { [weak self] in
            self?.onDismissRequested?()
        }
        gridView.onPageStateChanged = { [weak self] _, pageCount, progress in
            guard let self else { return }
            self.pageIndicatorView.update(pageCount: pageCount, progress: progress)
        }

        folderOverlayView.onLaunchApp = { [weak self] app in
            self?.onLaunchApp?(app)
        }
        folderOverlayView.onRequestClose = { [weak self] in
            self?.closeOpenFolder(animated: true)
        }
        folderOverlayView.onFolderUpdated = { [weak self] updatedFolder, dissolveIfSingle in
            guard let self else { return }
            self.currentLayout.updateFolder(updatedFolder, dissolveIfSingle: dissolveIfSingle)
            self.currentLayout.pruneEmptyPages()
            if dissolveIfSingle && updatedFolder.apps.count <= 1 {
                self.gridView.setLayout(self.currentLayout)
            } else {
                self.gridView.updateFolderVisual(updatedFolder)
            }
            self.onLayoutDidChange?(self.currentLayout)
        }
        folderOverlayView.onDragOutBegan = { [weak self] app, remainingFolder, windowPoint in
            guard let self else { return }
            if let openID = self.openFolderID {
                self.gridView.setFolderTileHidden(false, forFolderID: openID)
            }
            self.openFolderID = nil
            self.setChromeDimmedForFolder(false, animated: true)

            self.currentLayout.updateFolder(remainingFolder, dissolveIfSingle: true)
            self.currentLayout.pruneEmptyPages()
            self.gridView.setLayout(self.currentLayout)

            self.gridView.beginExternalAppDrag(app: app, atWindowPoint: windowPoint)
        }
        folderOverlayView.onDragOutMoved = { [weak self] windowPoint in
            self?.gridView.updateExternalAppDrag(atWindowPoint: windowPoint)
        }
        folderOverlayView.onDragOutEnded = { [weak self] windowPoint in
            self?.gridView.endExternalAppDrag(atWindowPoint: windowPoint)
        }

        searchBarView.onQueryChanged = { [weak self] query in
            self?.gridView.applySearchQuery(query)
        }
        searchBarView.onSubmitReturn = { [weak self] in
            guard let self, let app = self.gridView.firstVisibleApp() else { return }
            self.onLaunchApp?(app)
        }
        searchBarView.onEscapePressed = { [weak self] in
            self?.onDismissRequested?()
        }
        searchBarView.onNavigateLeft = { [weak self] in
            self?.gridView.goToPreviousPage()
        }
        searchBarView.onNavigateRight = { [weak self] in
            self?.gridView.goToNextPage()
        }
        searchBarView.onRefreshApps = { [weak self] in
            self?.onRefreshAppsRequested?()
        }
        searchBarView.onRevealLayoutFile = { [weak self] in
            self?.onRevealLayoutFileRequested?()
        }
        searchBarView.onResetLayout = { [weak self] in
            self?.onResetLayoutRequested?()
        }
        searchBarView.onSelectAppearanceMode = { [weak self] mode in
            self?.onSelectAppearanceModeRequested?(mode)
        }
        searchBarView.onOpenSettings = { [weak self] in
            self?.onOpenSettingsRequested?()
        }
        searchBarView.onQuitApp = { [weak self] in
            self?.onQuitAppRequested?()
        }

        pageIndicatorView.onSelectPage = { [weak self] page in
            self?.gridView.goToPage(page, animated: true)
        }
    }

    func setAppearanceMode(_ mode: AppearanceMode) {
        currentAppearanceMode = mode
        searchBarView.currentAppearanceMode = mode
        applyAppearanceVisualHierarchy()
    }

    func setClassicWallpaperImage(_ image: CGImage?) {
        hasCustomClassicWallpaper = (image != nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            classicWallpaperLayer.contents = image
            classicWallpaperLayer.isHidden = false
            classicDimmingLayer.isHidden = false
            classicLiveBlurView.isHidden = true
            classicLiveBlurView.state = .inactive
        } else {
            classicWallpaperLayer.contents = nil
            classicWallpaperLayer.isHidden = true
            classicDimmingLayer.isHidden = true
            classicLiveBlurView.isHidden = false
            classicLiveBlurView.state = currentAppearanceMode.isClassicSequoia ? .active : .inactive
        }
        CATransaction.commit()
    }

    private func applyAppearanceVisualHierarchy() {
        guard isViewLoaded else { return }
        let isClassic = currentAppearanceMode.isClassicSequoia

        if isClassic {
            classicBackgroundView.isHidden = false
            classicLiveBlurView.state = hasCustomClassicWallpaper ? .inactive : .active
            backgroundGlassView.isHidden = true
            if contentHostView.superview !== view {
                contentHostView.removeFromSuperview()
                view.addSubview(contentHostView, positioned: .above, relativeTo: classicBackgroundView)
            }
            centerAnchorPoint(of: contentHostView.layer, in: view.bounds)
            classicBackgroundView.layer?.opacity = 1.0
        } else {
            classicBackgroundView.isHidden = true
            classicLiveBlurView.state = .inactive
            backgroundGlassView.isHidden = false
            if contentHostView.superview !== glassContentRoot {
                contentHostView.removeFromSuperview()
                glassContentRoot.addSubview(contentHostView)
            }
            centerAnchorPoint(of: contentHostView.layer, in: glassContentRoot.bounds)
            backgroundGlassView.layer?.opacity = 1.0
        }

        gridView.setClassicStyle(isClassic)
        pageIndicatorView.setClassicStyle(isClassic)
        folderOverlayView.setClassicStyle(isClassic)
    }

    private var activeBackgroundLayer: CALayer? {
        currentAppearanceMode.isClassicSequoia ? classicBackgroundView.layer : backgroundGlassView.layer
    }

    /// Recomputes notch vs external display layout whenever Launchpad opens or moves between displays.
    func updateForScreen(_ screen: NSScreen) {
        screenContext = ScreenLayoutContext.from(screen: screen)
        layoutSubviews()
    }

    private func layoutSubviews() {
        let bounds = view.bounds
        let w = bounds.width
        let h = bounds.height
        guard w > 200, h > 200 else { return }

        classicBackgroundView.frame = bounds
        classicLiveBlurView.frame = classicBackgroundView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        classicWallpaperLayer.frame = bounds
        classicDimmingLayer.frame = bounds
        CATransaction.commit()

        backgroundGlassView.frame = bounds
        glassContentRoot.frame = backgroundGlassView.bounds
        centerAnchorPoint(of: contentHostView.layer, in: currentAppearanceMode.isClassicSequoia ? bounds : glassContentRoot.bounds)

        let ctx = screenContext

        // 1. ~11.5% left & right margins (also respecting left/right Dock if any)
        let baseSideMargin = floor(max(92.0, w * 0.115))
        let leftInset = baseSideMargin + ctx.dockLeft
        let rightInset = baseSideMargin + ctx.dockRight

        // 2. Bottom Dock avoidance via screen.visibleFrame:
        // Minimalist page dots sit comfortably right above the Dock; grid sits cleanly above the dots
        let effectiveDockBottom = max(ctx.dockBottom, 16.0)
        let dotsHeight: CGFloat = 18.0
        let dotsY = floor(effectiveDockBottom + 14.0)
        pageIndicatorView.frame = CGRect(x: 0, y: dotsY, width: w, height: dotsHeight)

        let gridBottomInset = floor(dotsY + dotsHeight + 16.0)

        // 3. Top Search Bar & Grid Top Margin — Automatic MacBook Notch vs External Display Adaptation
        let searchHeight: CGFloat = 36.0
        let gridTopInset: CGFloat

        if ctx.hasNotch {
            // [MacBook Notch Display]
            // Shift search bar to top-left aligned with the grid's left edge (width 240~276pt),
            // strictly avoiding both the notch & menu bar so the upper-center opens up for the 8x5 grid.
            let topBase = max(ctx.menuBarTop + 6.0, ctx.safeTop + 8.0)
            let searchX = leftInset
            var searchW: CGFloat = 264.0
            if ctx.notchLeftWidth > 0 {
                // Guarantee the search bar never crosses horizontally into the notch zone
                let maxSafeWidth = ctx.notchLeftWidth - searchX - 18.0
                if maxSafeWidth >= 200 {
                    searchW = floor(min(276.0, max(240.0, maxSafeWidth)))
                } else {
                    // Fallback: place snugly near top-left edge inside the notch-left safe area
                    searchW = floor(min(260.0, max(220.0, ctx.notchLeftWidth - 36.0)))
                }
            }
            let clampedX = (ctx.notchLeftWidth > 0 && searchX + searchW > ctx.notchLeftWidth - 12.0)
                ? max(24.0, ctx.dockLeft + 24.0)
                : searchX

            let searchY = floor(h - topBase - searchHeight)
            searchBarView.frame = CGRect(x: floor(clampedX), y: searchY, width: searchW, height: searchHeight)

            // Freed upper-center space lets the 8x5 grid breathe comfortably higher
            gridTopInset = floor(topBase + searchHeight + 14.0)
        } else {
            // [External / Non-Notch Display]
            // Search bar centered horizontally at top (width 410~460pt)
            let searchW = floor(min(460.0, max(410.0, w * 0.30)))
            let topOffset = max(ctx.menuBarTop + 10.0, 26.0)
            let searchY = floor(h - topOffset - searchHeight)
            searchBarView.frame = CGRect(
                x: floor((w - searchW) * 0.5),
                y: searchY,
                width: searchW,
                height: searchHeight
            )
            gridTopInset = floor(topOffset + searchHeight + 22.0)
        }

        // 4. Update 8x5 Grid safe insets
        gridView.setGridInsets(top: gridTopInset, bottom: gridBottomInset, left: leftInset, right: rightInset)

        if openFolderID == nil {
            centerAnchorPoint(of: gridView.layer, in: contentHostView.bounds)
        }
        if !folderOverlayView.isHidden {
            folderOverlayView.frame = contentHostView.bounds
        }
    }

    // MARK: - Folder Presentation

    private func openFolder(_ folder: FolderItem, fromIconRect iconRect: CGRect) {
        searchBarView.blur()
        openFolderID = folder.id
        gridView.setFolderTileHidden(true, forFolderID: folder.id)
        setChromeDimmedForFolder(true, animated: true)
        folderOverlayView.present(folder: folder, fromIconRect: iconRect, inBounds: contentHostView.bounds)
    }

    private func closeOpenFolder(animated: Bool) {
        guard let folderID = openFolderID else { return }
        openFolderID = nil
        setChromeDimmedForFolder(false, animated: animated)

        let targetRect = gridView.folderIconRectInView(forFolderID: folderID)
        if animated {
            folderOverlayView.dismiss(toIconRect: targetRect) { [weak self] in
                self?.gridView.setFolderTileHidden(false, forFolderID: folderID)
            }
        } else {
            folderOverlayView.commitTitleEditIfNeeded()
            folderOverlayView.isHidden = true
            gridView.setFolderTileHidden(false, forFolderID: folderID)
        }
    }

    private func setChromeDimmedForFolder(_ dimmed: Bool, animated: Bool) {
        let targetChromeAlpha: CGFloat = dimmed ? 0.14 : 1.0
        // Fade main grid down to 0.15 so the expanded clear-glass folder stands out cleanly without needing a dark screen veil
        let targetGridOpacity: Float = dimmed ? 0.15 : 1.0
        let targetGridTransform = dimmed
            ? CATransform3DMakeScale(0.965, 0.965, 1.0)
            : CATransform3DIdentity

        centerAnchorPoint(of: gridView.layer, in: contentHostView.bounds)

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                searchBarView.animator().alphaValue = targetChromeAlpha
                pageIndicatorView.animator().alphaValue = targetChromeAlpha
            }

            if let gridLayer = gridView.layer {
                let opacityAnim = CABasicAnimation(keyPath: "opacity")
                opacityAnim.fromValue = gridLayer.presentation()?.opacity ?? gridLayer.opacity
                opacityAnim.toValue = targetGridOpacity
                opacityAnim.duration = 0.22
                opacityAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                gridLayer.opacity = targetGridOpacity
                gridLayer.add(opacityAnim, forKey: "folderBackdropGridOpacity")

                let scaleSpring = CASpringAnimation(keyPath: "transform")
                scaleSpring.fromValue = NSValue(caTransform3D: gridLayer.presentation()?.transform ?? gridLayer.transform)
                scaleSpring.toValue = NSValue(caTransform3D: targetGridTransform)
                scaleSpring.stiffness = 280.0
                scaleSpring.damping = 30.0
                scaleSpring.duration = scaleSpring.settlingDuration
                gridLayer.transform = targetGridTransform
                gridLayer.add(scaleSpring, forKey: "folderBackdropGridScale")
            }
        } else {
            searchBarView.alphaValue = targetChromeAlpha
            pageIndicatorView.alphaValue = targetChromeAlpha
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gridView.layer?.removeAnimation(forKey: "folderBackdropGridOpacity")
            gridView.layer?.removeAnimation(forKey: "folderBackdropGridScale")
            gridView.layer?.opacity = targetGridOpacity
            gridView.layer?.transform = targetGridTransform
            CATransaction.commit()
        }
    }

    // MARK: - Public Updates

    func setLayout(_ layout: LaunchpadLayout) {
        currentLayout = layout
        gridView.setLayout(layout)
        if let openID = openFolderID, layout.folder(withID: openID) == nil {
            closeOpenFolder(animated: false)
        }
    }

    func refreshIcons() {
        gridView.refreshCachedIcons()
    }

    func resetTransientStateAfterHide() {
        if openFolderID != nil {
            closeOpenFolder(animated: false)
        }
        folderOverlayView.invalidateDisplayLink()
        gridView.stopAnimations()
        classicLiveBlurView.state = .inactive
        searchBarView.blur()
        if !searchBarView.query.isEmpty {
            searchBarView.clearSearch(notify: true)
        }
    }

    // MARK: - Fluid Open / Close Animations

    func prepareForInstantShow() {
        if currentAppearanceMode.isClassicSequoia && !hasCustomClassicWallpaper {
            classicLiveBlurView.state = .active
        }
        view.layoutSubtreeIfNeeded()
        centerAnchorPoint(of: contentHostView.layer, in: contentHostView.bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundGlassView.layer?.removeAllAnimations()
        classicBackgroundView.layer?.removeAllAnimations()
        contentHostView.layer?.removeAllAnimations()
        activeBackgroundLayer?.opacity = 0.0
        contentHostView.layer?.opacity = 0.0
        contentHostView.layer?.transform = CATransform3DMakeScale(1.08, 1.08, 1.0)
        CATransaction.commit()
    }

    func animateIn(completion: @escaping @MainActor () -> Void) {
        guard let bgLayer = activeBackgroundLayer,
              let contentLayer = contentHostView.layer else {
            completion()
            return
        }

        centerAnchorPoint(of: contentLayer, in: contentHostView.bounds)

        let appleEaseOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in
                completion()
            }
        }

        let bgFade = CABasicAnimation(keyPath: "opacity")
        bgFade.fromValue = bgLayer.presentation()?.opacity ?? 0.0
        bgFade.toValue = 1.0
        bgFade.duration = 0.22
        bgFade.timingFunction = appleEaseOut
        bgLayer.opacity = 1.0
        bgLayer.add(bgFade, forKey: "launchpadBgFadeIn")

        let contentFade = CABasicAnimation(keyPath: "opacity")
        contentFade.fromValue = contentLayer.presentation()?.opacity ?? 0.0
        contentFade.toValue = 1.0
        contentFade.duration = 0.20
        contentFade.timingFunction = appleEaseOut
        contentLayer.opacity = 1.0
        contentLayer.add(contentFade, forKey: "launchpadContentFadeIn")

        let zoomSpring = CASpringAnimation(keyPath: "transform")
        zoomSpring.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(1.08, 1.08, 1.0))
        zoomSpring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        zoomSpring.stiffness = 295.0
        zoomSpring.damping = 32.0
        zoomSpring.mass = 1.0
        zoomSpring.duration = zoomSpring.settlingDuration
        contentLayer.transform = CATransform3DIdentity
        contentLayer.add(zoomSpring, forKey: "launchpadZoomIn")

        CATransaction.commit()
    }

    func animateOut(completion: @escaping @MainActor () -> Void) {
        guard let bgLayer = activeBackgroundLayer,
              let contentLayer = contentHostView.layer else {
            completion()
            return
        }

        centerAnchorPoint(of: contentLayer, in: contentHostView.bounds)

        let duration: CFTimeInterval = 0.17
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 0.0, 0.36, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in
                completion()
            }
        }

        let bgFade = CABasicAnimation(keyPath: "opacity")
        bgFade.fromValue = bgLayer.presentation()?.opacity ?? bgLayer.opacity
        bgFade.toValue = 0.0
        bgFade.duration = duration
        bgFade.timingFunction = timing
        bgLayer.opacity = 0.0
        bgLayer.add(bgFade, forKey: "launchpadBgFadeOut")

        let contentFade = CABasicAnimation(keyPath: "opacity")
        contentFade.fromValue = contentLayer.presentation()?.opacity ?? contentLayer.opacity
        contentFade.toValue = 0.0
        contentFade.duration = duration * 0.88
        contentFade.timingFunction = timing
        contentLayer.opacity = 0.0
        contentLayer.add(contentFade, forKey: "launchpadContentFadeOut")

        let targetTransform = CATransform3DMakeScale(1.06, 1.06, 1.0)
        let zoomOut = CABasicAnimation(keyPath: "transform")
        zoomOut.fromValue = NSValue(caTransform3D: contentLayer.presentation()?.transform ?? contentLayer.transform)
        zoomOut.toValue = NSValue(caTransform3D: targetTransform)
        zoomOut.duration = duration
        zoomOut.timingFunction = timing
        contentLayer.transform = targetTransform
        contentLayer.add(zoomOut, forKey: "launchpadZoomOut")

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

    // MARK: - Keyboard Handling

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let window = view.window, window.isVisible else { return event }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.control) {
            return event
        }

        if openFolderID != nil {
            if folderOverlayView.isEditingTitle {
                return event
            }
            switch event.keyCode {
            case 53:
                closeOpenFolder(animated: true)
                return nil
            case 123:
                folderOverlayView.goToPreviousPage()
                return nil
            case 124:
                folderOverlayView.goToNextPage()
                return nil
            default:
                return nil
            }
        }

        let isEditingSearch = (window.firstResponder is NSTextView)

        switch event.keyCode {
        case 53:
            if !searchBarView.query.isEmpty {
                searchBarView.clearSearch(notify: true)
            } else {
                onDismissRequested?()
            }
            return nil

        case 123:
            if !isEditingSearch || searchBarView.query.isEmpty {
                gridView.goToPreviousPage()
                return nil
            }
            return event

        case 124:
            if !isEditingSearch || searchBarView.query.isEmpty {
                gridView.goToNextPage()
                return nil
            }
            return event

        case 116:
            gridView.goToPreviousPage()
            return nil

        case 121:
            gridView.goToNextPage()
            return nil

        case 36, 76:
            if !searchBarView.query.isEmpty, let app = gridView.firstVisibleApp() {
                onLaunchApp?(app)
                return nil
            }
            return event

        default:
            if !isEditingSearch,
               let chars = event.characters,
               !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) }),
               chars != " " {
                searchBarView.focus(appending: chars)
                return nil
            }
            return event
        }
    }
}
