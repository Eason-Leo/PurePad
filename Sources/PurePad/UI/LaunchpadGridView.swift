import AppKit
import QuartzCore

/// Pure CALayer 8x5 Launchpad icon grid with:
/// - Locked 120Hz ProMotion CADisplayLink spring paging & VSync-paced trackpad swiping
/// - Free drag-and-drop reordering, cross-page edge turning, folder merging & Dock pinning handoff
/// - Right-click hide app, folder dissolve, Command+Click & marquee batch multi-selection
@MainActor
final class LaunchpadGridView: NSView, NSDraggingSource {
    var onLaunchApp: ((AppItem) -> Void)?
    var onOpenFolder: ((FolderItem, CGRect) -> Void)?
    var onLayoutDidChange: ((LaunchpadLayout) -> Void)?
    var onDismissRequested: (() -> Void)?
    var onPageStateChanged: ((_ currentPage: Int, _ pageCount: Int, _ continuousProgress: CGFloat) -> Void)?
    var onHideAppsRequested: (([AppItem]) -> Void)?
    var onMultiSelectStateChanged: ((_ isBatchMode: Bool, _ selectedCount: Int) -> Void)?
    var onDockDragStateChanged: ((Bool) -> Void)?

    private let pagesContainerLayer = CALayer()
    private let emptyStateLayer = CATextLayer()
    private let edgeGlowLayer = CAGradientLayer()
    private let marqueeLayer = CALayer()

    // Single shared NSGlassEffectContainerView batches all folder NSGlassEffectView tiles into one GPU pass.
    // Regular App icons remain 100% pure CALayer textures (zero glass views) for locked 120Hz ProMotion performance.
    private let folderGlassContainer = PassthroughGlassContainerView()
    private let folderGlassCanvas = PassthroughGlassCanvasView()
    private let dragOverlayView = PassthroughGlassCanvasView()
    private var folderGlassViews: [String: FolderGlassTileView] = [:]
    private var hiddenFolderIDs = Set<String>()
    private var isClassicStyle: Bool = false

    private var layoutModel = LaunchpadLayout(pages: [[]])
    private var allSearchableApps: [AppItem]?
    private var activeSearchQuery: String = ""
    private var displayedPages: [[LaunchpadEntry]] = [[]]
    private var pageLayers: [CALayer] = []
    private var tileLayersByPage: [[AppIconLayer]] = []
    private var tileLookup: [String: AppIconLayer] = [:]

    private let iconCache: IconCache

    // Paging & 120Hz spring physics state
    private(set) var currentPage: Int = 0
    private var savedNormalPage: Int = 0
    private var isSearchActive: Bool = false

    private var scrollOffsetX: CGFloat = 0
    private var rawDragOffsetX: CGFloat = 0
    private var dragTargetOffsetX: CGFloat = 0
    private var targetOffsetX: CGFloat = 0
    private var velocityX: CGFloat = 0
    private var isSpringAnimating: Bool = false

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0

    // Trackpad gesture state
    private var isTrackpadDragging: Bool = false
    private var gestureAxisLocked: Bool = false
    private var gestureIsHorizontal: Bool = true
    private var gestureAccumX: CGFloat = 0
    private var gestureAccumY: CGFloat = 0
    private var ignoreMomentumForGesture: Bool = false
    private var gestureStartPage: Int = 0
    private var recentDeltas: [(time: TimeInterval, delta: CGFloat)] = []
    private var lastDiscreteWheelTime: TimeInterval = 0

    // Pointer, Multi-Select & Drag-and-drop state
    private weak var pressedTile: AppIconLayer?
    private var mouseDownPoint: CGPoint = .zero
    private var mouseDownOnEmptySpace: Bool = false
    private var toggleSelectOnMouseUp: Bool = false

    private(set) var isBatchSelectionMode: Bool = false
    private var selectedAppIDs = Set<String>()
    private var isMarqueeSelecting: Bool = false
    private var marqueeStartPoint: CGPoint = .zero
    private var marqueePreExistingSelection = Set<String>()

    var isMultiSelecting: Bool {
        isBatchSelectionMode || !selectedAppIDs.isEmpty
    }

    private var bottomDockHeight: CGFloat = 0
    private var isSystemDockDragActive: Bool = false

    private struct ActiveDrag {
        let entry: LaunchpadEntry
        let batchApps: [AppItem]? // Non-nil when batch-dragging multiple selected apps
        let floatingLayer: CALayer
        let grabOffset: CGPoint
        var placeholderPage: Int
        var placeholderIndex: Int
        var isExternal: Bool
        var originalLayoutBackup: LaunchpadLayout

        var isBatchDrag: Bool {
            (batchApps?.count ?? 0) > 1
        }
    }

    private var activeDrag: ActiveDrag?
    private var mergeCandidateID: String?
    private var activeMergeTargetID: String?
    private var mergeDwellTimer: Timer?
    private var edgeHoverDirection: Int = 0 // -1 left, +1 right, 0 none
    private var edgeFlipTimer: Timer?

    // Dynamic screen-aware safe insets (updated whenever switching between MacBook notch display & external monitors)
    struct GridInsets {
        var top: CGFloat
        var bottom: CGFloat
        var left: CGFloat
        var right: CGFloat
    }
    private var gridInsets = GridInsets(top: 90, bottom: 112, left: 168, right: 168)

    // Cached current grid metrics
    private struct GridMetrics {
        let cellWidth: CGFloat
        let cellHeight: CGFloat
        let gridOriginX: CGFloat
        let gridTopY: CGFloat
        let iconSize: CGFloat
    }
    private var metrics = GridMetrics(cellWidth: 140, cellHeight: 130, gridOriginX: 168, gridTopY: 760, iconSize: 84)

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
        setupLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        guard let rootLayer = self.layer else { return }
        rootLayer.masksToBounds = false
        rootLayer.actions = Self.noImplicitActions

        pagesContainerLayer.actions = Self.noImplicitActions
        pagesContainerLayer.anchorPoint = CGPoint(x: 0, y: 0)
        rootLayer.addSublayer(pagesContainerLayer)

        emptyStateLayer.actions = Self.noImplicitActions
        emptyStateLayer.string = "没有找到匹配的应用"
        emptyStateLayer.font = NSFont.systemFont(ofSize: 22, weight: .regular)
        emptyStateLayer.fontSize = 22
        emptyStateLayer.alignmentMode = .center
        emptyStateLayer.isHidden = true
        rootLayer.addSublayer(emptyStateLayer)
        updateSemanticEmptyStateColor()

        // Subtle translucent edge glow during cross-page drag hover
        edgeGlowLayer.actions = Self.noImplicitActions
        edgeGlowLayer.opacity = 0.0
        edgeGlowLayer.zPosition = 420
        rootLayer.addSublayer(edgeGlowLayer)

        // Batched Liquid Glass container for folder icon outer frames
        folderGlassContainer.autoresizingMask = [.width, .height]
        folderGlassContainer.contentView = folderGlassCanvas
        addSubview(folderGlassContainer)

        // Top-most pass-through layer host so dragged floating icons & rubber-band box render ABOVE folder glass views
        dragOverlayView.autoresizingMask = [.width, .height]
        addSubview(dragOverlayView)

        marqueeLayer.actions = Self.noImplicitActions
        marqueeLayer.cornerRadius = 6.0
        marqueeLayer.borderWidth = 1.25
        marqueeLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        marqueeLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.72).cgColor
        marqueeLayer.zPosition = 460
        marqueeLayer.isHidden = true
        dragOverlayView.layer?.addSublayer(marqueeLayer)
    }

    // MARK: - Public Data & Search API

    func setBottomDockHeight(_ height: CGFloat) {
        bottomDockHeight = max(0, height)
    }

    func setSearchableApps(_ apps: [AppItem]) {
        allSearchableApps = apps
        if isSearchActive && !activeSearchQuery.isEmpty {
            applySearchQuery(activeSearchQuery)
        }
    }

    func enterBatchSelectionMode(initialAppID: String? = nil) {
        guard !isSearchActive else { return }
        isBatchSelectionMode = true
        if let id = initialAppID, let tile = tileLookup[id], !tile.entry.isFolder {
            selectedAppIDs.insert(id)
            tile.setMultiSelected(true, animated: true)
        }
        applyBatchModeStateToAllTiles(active: true)
        onMultiSelectStateChanged?(isMultiSelecting, selectedAppIDs.count)
    }

    func exitMultiSelectMode(animated: Bool = true) {
        cancelMarqueeSelection()
        guard isBatchSelectionMode || !selectedAppIDs.isEmpty else { return }
        isBatchSelectionMode = false
        for id in selectedAppIDs {
            if animated {
                tileLookup[id]?.setMultiSelected(false, animated: true)
            } else {
                tileLookup[id]?.stopMultiSelectAnimation()
            }
        }
        selectedAppIDs.removeAll()
        applyBatchModeStateToAllTiles(active: false)
        onMultiSelectStateChanged?(false, 0)
    }

    private func applyBatchModeStateToAllTiles(active: Bool) {
        for tile in tileLookup.values where !tile.entry.isFolder {
            tile.setBatchModeActive(active)
        }
    }

    func setLayout(_ layout: LaunchpadLayout) {
        guard activeDrag == nil else { return }
        layoutModel = layout
        if !isSearchActive {
            displayedPages = layoutModel.pages
            currentPage = min(currentPage, max(0, displayedPages.count - 1))
            rebuildGridLayers()
            snapImmediately(toPage: currentPage)
        }
    }

    func updateFolderVisual(_ folder: FolderItem) {
        if let tile = tileLookup[folder.id] {
            tile.updateEntry(.folder(folder), iconCache: iconCache)
        }
        folderGlassViews[folder.id]?.update(folder: folder, iconCache: iconCache)
    }

    func refreshCachedIcons() {
        for (_, tile) in tileLookup {
            tile.refreshIcons(using: iconCache)
            if case .folder(let folder) = tile.entry {
                folderGlassViews[folder.id]?.update(folder: folder, iconCache: iconCache)
            }
        }
    }

    func folderIconRectInView(forFolderID id: String) -> CGRect? {
        guard let tile = tileLookup[id], let rootLayer = self.layer else { return nil }
        return rootLayer.convert(tile.iconFrameInTile, from: tile)
    }

    func setFolderTileHidden(_ hidden: Bool, forFolderID id: String) {
        if hidden {
            hiddenFolderIDs.insert(id)
        } else {
            hiddenFolderIDs.remove(id)
        }
        tileLookup[id]?.opacity = hidden ? 0.0 : 1.0
        folderGlassViews[id]?.isHidden = hidden
    }

    func applySearchQuery(_ query: String) {
        cancelActiveDragIfNeeded()
        activeSearchQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard isSearchActive else { return }
            isSearchActive = false
            displayedPages = layoutModel.pages
            currentPage = min(savedNormalPage, max(0, displayedPages.count - 1))
            rebuildGridLayers()
            snapImmediately(toPage: currentPage)
            return
        }

        if isMultiSelecting {
            exitMultiSelectMode(animated: false)
        }

        if !isSearchActive {
            savedNormalPage = currentPage
            isSearchActive = true
        }

        let searchPool = allSearchableApps ?? layoutModel.allApps
        let matched = searchPool
            .filter { $0.matches(query: trimmed) }
            .sorted { lhs, rhs in
                let s1 = lhs.matchScore(for: trimmed)
                let s2 = rhs.matchScore(for: trimmed)
                if s1 != s2 { return s1 > s2 }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }

        displayedPages = LaunchpadLayout.paginate(matched.map { .app($0) })
        currentPage = 0
        rebuildGridLayers()
        snapImmediately(toPage: 0)

        if let firstTile = tileLayersByPage.first?.first {
            firstTile.setHighlighted(true)
        }
    }

    func firstVisibleApp() -> AppItem? {
        guard let firstPage = displayedPages.first, let firstEntry = firstPage.first else {
            return nil
        }
        if case .app(let app) = firstEntry {
            return app
        }
        return nil
    }

    func goToPage(_ page: Int, animated: Bool = true) {
        let clamped = max(0, min(page, displayedPages.count - 1))
        currentPage = clamped
        if !isSearchActive {
            savedNormalPage = clamped
        }
        if animated {
            animateSpring(toPage: clamped, initialVelocity: 0)
        } else {
            snapImmediately(toPage: clamped)
        }
    }

    func goToPreviousPage() {
        guard currentPage > 0 else {
            animateSpring(toPage: 0, initialVelocity: -240)
            return
        }
        goToPage(currentPage - 1, animated: true)
    }

    func goToNextPage() {
        let last = max(0, displayedPages.count - 1)
        guard currentPage < last else {
            animateSpring(toPage: last, initialVelocity: 240)
            return
        }
        goToPage(currentPage + 1, animated: true)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAnimations()
        }
    }

    func stopAnimations() {
        cancelActiveDragIfNeeded()
        cancelMarqueeSelection()
        for tile in tileLookup.values {
            tile.stopMultiSelectAnimation()
        }
        if isBatchSelectionMode || !selectedAppIDs.isEmpty {
            selectedAppIDs.removeAll()
            isBatchSelectionMode = false
            onMultiSelectStateChanged?(false, 0)
        }
        invalidateDisplayLink()
        isSpringAnimating = false
        isTrackpadDragging = false
        pressedTile?.setPressed(false)
        pressedTile = nil
    }

    // MARK: - Grid Construction & Layout

    override func layout() {
        super.layout()
        layoutAllPages(animated: false)
        if !isTrackpadDragging && !isSpringAnimating {
            snapImmediately(toPage: currentPage)
        }
    }

    func setClassicStyle(_ isClassic: Bool) {
        guard isClassicStyle != isClassic else { return }
        isClassicStyle = isClassic
        folderGlassContainer.isHidden = isClassic
        let appearance = effectiveAppearance
        updateSemanticEmptyStateColor()
        for tile in tileLookup.values {
            tile.usesExternalFolderGlass = tile.entry.isFolder && !isClassic
            tile.updateAppearance(appearance, isClassicStyle: isClassic)
            if tile.entry.isFolder {
                tile.refreshIcons(using: iconCache)
            }
        }
        if !isClassic {
            updateFolderGlassFrames()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let appearance = effectiveAppearance
        updateSemanticEmptyStateColor()
        for tile in tileLookup.values {
            tile.updateAppearance(appearance, isClassicStyle: isClassicStyle)
        }
    }

    private func updateSemanticEmptyStateColor() {
        if isClassicStyle {
            emptyStateLayer.foregroundColor = NSColor.white.withAlphaComponent(0.65).cgColor
        } else {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                emptyStateLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        emptyStateLayer.contentsScale = scale
        for tile in tileLookup.values {
            tile.updateBackingScale(scale)
        }
        for glassView in folderGlassViews.values {
            glassView.updateBackingScale(scale)
        }
    }

    func setGridInsets(top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat) {
        gridInsets = GridInsets(top: top, bottom: bottom, left: left, right: right)
        layoutAllPages(animated: false)
        if !isTrackpadDragging && !isSpringAnimating {
            snapImmediately(toPage: currentPage)
        }
    }

    private func computeMetrics() -> GridMetrics {
        let width = bounds.width
        let height = bounds.height

        let topMargin = gridInsets.top
        let bottomMargin = gridInsets.bottom
        let leftMargin = gridInsets.left
        let rightMargin = gridInsets.right

        let gridWidth = max(200, width - leftMargin - rightMargin)
        let gridHeight = max(200, height - topMargin - bottomMargin)

        let cols = LaunchpadGridConfig.columns // 8
        let rows = LaunchpadGridConfig.rows    // 5
        let cellWidth = floor(gridWidth / CGFloat(cols))
        let cellHeight = floor(gridHeight / CGFloat(rows))
        let actualGridWidth = cellWidth * CGFloat(cols)
        let actualGridHeight = cellHeight * CGFloat(rows)
        let gridOriginX = floor(leftMargin + (gridWidth - actualGridWidth) * 0.5)
        let gridTopY = floor(height - topMargin - (gridHeight - actualGridHeight) * 0.5)
        let iconSize = floor(min(cellWidth * 0.58, cellHeight * 0.62, 92.0))

        return GridMetrics(
            cellWidth: cellWidth,
            cellHeight: cellHeight,
            gridOriginX: gridOriginX,
            gridTopY: gridTopY,
            iconSize: iconSize
        )
    }

    private func slotOriginInPage(for index: Int) -> CGPoint {
        let cols = LaunchpadGridConfig.columns
        let col = index % cols
        let row = index / cols
        let x = metrics.gridOriginX + CGFloat(col) * metrics.cellWidth
        let y = metrics.gridTopY - CGFloat(row + 1) * metrics.cellHeight
        return CGPoint(x: x, y: y)
    }

    private func rebuildGridLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for layer in pageLayers {
            layer.removeFromSuperlayer()
        }
        pageLayers.removeAll(keepingCapacity: true)
        tileLayersByPage.removeAll(keepingCapacity: true)
        tileLookup.removeAll(keepingCapacity: true)

        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let totalItems = displayedPages.reduce(0) { $0 + $1.count }
        emptyStateLayer.isHidden = !(isSearchActive && totalItems == 0)
        emptyStateLayer.contentsScale = backingScale

        for pageEntries in displayedPages {
            let pageLayer = CALayer()
            pageLayer.actions = Self.noImplicitActions
            pagesContainerLayer.addSublayer(pageLayer)
            pageLayers.append(pageLayer)

            var pageTiles: [AppIconLayer] = []
            pageTiles.reserveCapacity(pageEntries.count)

            for entry in pageEntries {
                let tile = AppIconLayer(
                    entry: entry,
                    iconCache: iconCache,
                    backingScale: backingScale,
                    appearance: effectiveAppearance,
                    isClassicStyle: isClassicStyle
                )
                tile.usesExternalFolderGlass = entry.isFolder && !isClassicStyle
                pageLayer.addSublayer(tile)
                pageTiles.append(tile)
                tileLookup[entry.id] = tile
            }
            tileLayersByPage.append(pageTiles)
        }

        rebuildFolderGlassViews(backingScale: backingScale)
        layoutAllPages(animated: false)
        reapplyMultiSelectionVisuals()
        CATransaction.commit()
    }

    private func rebuildFolderGlassViews(backingScale: CGFloat) {
        for view in folderGlassViews.values {
            view.removeFromSuperview()
        }
        folderGlassViews.removeAll(keepingCapacity: true)

        for pageEntries in displayedPages {
            for entry in pageEntries {
                if case .folder(let folder) = entry {
                    let glassTile = FolderGlassTileView(folder: folder, iconCache: iconCache, backingScale: backingScale)
                    glassTile.isHidden = hiddenFolderIDs.contains(folder.id)
                    folderGlassCanvas.addSubview(glassTile)
                    folderGlassViews[folder.id] = glassTile
                }
            }
        }
    }

    private func syncFolderGlassViewsToDisplayedPages(backingScale: CGFloat) {
        let draggedID = activeDrag?.entry.id
        var activeFolderIDs = Set<String>()
        var didModifyHierarchy = false

        for pageEntries in displayedPages {
            for entry in pageEntries {
                if case .folder(let folder) = entry {
                    activeFolderIDs.insert(folder.id)
                    if let existing = folderGlassViews[folder.id] {
                        existing.update(folder: folder, iconCache: iconCache)
                        existing.isHidden = hiddenFolderIDs.contains(folder.id) || (folder.id == draggedID)
                    } else {
                        let glassTile = FolderGlassTileView(folder: folder, iconCache: iconCache, backingScale: backingScale)
                        glassTile.isHidden = hiddenFolderIDs.contains(folder.id) || (folder.id == draggedID)
                        folderGlassCanvas.addSubview(glassTile)
                        folderGlassViews[folder.id] = glassTile
                        didModifyHierarchy = true
                    }
                }
            }
        }

        for (id, view) in folderGlassViews where !activeFolderIDs.contains(id) {
            view.removeFromSuperview()
            folderGlassViews.removeValue(forKey: id)
            didModifyHierarchy = true
        }

        if didModifyHierarchy {
            folderGlassContainer.needsLayout = true
            folderGlassContainer.layoutSubtreeIfNeeded()
        }
    }

    private func updateFolderGlassFrames() {
        guard !folderGlassViews.isEmpty else { return }
        let width = bounds.width
        let draggedID = activeDrag?.entry.id

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        folderGlassContainer.frame = bounds
        folderGlassCanvas.frame = bounds

        for (pageIndex, tiles) in tileLayersByPage.enumerated() {
            let pageOriginX = floor(CGFloat(pageIndex) * width) - scrollOffsetX
            for (slotIndex, tile) in tiles.enumerated() {
                guard tile.entry.isFolder, let glassView = folderGlassViews[tile.entryID] else { continue }
                let slotOrigin = slotOriginInPage(for: slotIndex)
                let iconRect = tile.iconFrameInTile
                let frame = CGRect(
                    x: pageOriginX + slotOrigin.x + iconRect.origin.x,
                    y: slotOrigin.y + iconRect.origin.y,
                    width: iconRect.width,
                    height: iconRect.height
                )
                glassView.frame = frame
                glassView.layoutMiniIcons(in: CGRect(origin: .zero, size: frame.size))
                glassView.isHidden = hiddenFolderIDs.contains(tile.entryID) || (tile.entryID == draggedID)
            }
        }
        CATransaction.commit()
    }

    private func ensurePageLayersMatchDisplayedPages() {
        while pageLayers.count < displayedPages.count {
            let pageLayer = CALayer()
            pageLayer.actions = Self.noImplicitActions
            pagesContainerLayer.addSublayer(pageLayer)
            pageLayers.append(pageLayer)
            tileLayersByPage.append([])
        }
        while pageLayers.count > displayedPages.count {
            pageLayers.removeLast().removeFromSuperlayer()
            tileLayersByPage.removeLast()
        }
    }

    /// Synchronizes CALayer hierarchy with `displayedPages`, smoothly spring-animating any repositioned tiles.
    private func syncLayersToDisplayedPages(animated: Bool) {
        let width = bounds.width
        let height = bounds.height
        guard width > 10, height > 10 else { return }

        metrics = computeMetrics()
        ensurePageLayersMatchDisplayedPages()

        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let draggedID = activeDrag?.entry.id

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pagesContainerLayer.bounds = CGRect(x: 0, y: 0, width: width * CGFloat(max(1, pageLayers.count)), height: height)
        for (p, pageLayer) in pageLayers.enumerated() {
            pageLayer.frame = CGRect(x: floor(CGFloat(p) * width), y: 0, width: width, height: height)
        }

        var nextTileLookup: [String: AppIconLayer] = [:]
        var nextTilesByPage: [[AppIconLayer]] = Array(repeating: [], count: displayedPages.count)

        for (pageIndex, entries) in displayedPages.enumerated() {
            let pageLayer = pageLayers[pageIndex]
            nextTilesByPage[pageIndex].reserveCapacity(entries.count)

            for (index, entry) in entries.enumerated() {
                let tile: AppIconLayer
                let isNewlyCreated: Bool
                if let existing = tileLookup[entry.id] {
                    tile = existing
                    isNewlyCreated = false
                    existing.usesExternalFolderGlass = entry.isFolder && !isClassicStyle
                    if existing.entry != entry {
                        existing.updateEntry(entry, iconCache: iconCache)
                    }
                } else {
                    tile = AppIconLayer(
                        entry: entry,
                        iconCache: iconCache,
                        backingScale: backingScale,
                        appearance: effectiveAppearance,
                        isClassicStyle: isClassicStyle
                    )
                    tile.usesExternalFolderGlass = entry.isFolder && !isClassicStyle
                    isNewlyCreated = true
                }

                let movedAcrossPages = tile.superlayer !== pageLayer
                if movedAcrossPages {
                    tile.removeFromSuperlayer()
                    pageLayer.addSublayer(tile)
                }

                tile.layoutTile(cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight), iconSize: metrics.iconSize)
                tile.anchorPoint = CGPoint(x: 0, y: 0)
                tile.isHidden = (entry.id == draggedID)

                let targetPos = slotOriginInPage(for: index)
                if animated && !isNewlyCreated && !movedAcrossPages && entry.id != draggedID {
                    tile.animatePosition(to: targetPos)
                } else {
                    tile.removeAnimation(forKey: "slotReorderSpring")
                    tile.position = targetPos
                }

                nextTilesByPage[pageIndex].append(tile)
                nextTileLookup[entry.id] = tile
            }
        }

        // Remove any obsolete tiles that no longer exist (e.g. merged into a folder)
        for (oldID, oldTile) in tileLookup where nextTileLookup[oldID] == nil {
            oldTile.removeFromSuperlayer()
        }

        tileLayersByPage = nextTilesByPage
        tileLookup = nextTileLookup
        syncFolderGlassViewsToDisplayedPages(backingScale: backingScale)
        updateFolderGlassFrames()
        reapplyMultiSelectionVisuals()
        CATransaction.commit()

        notifyPageState()
    }

    private func reapplyMultiSelectionVisuals() {
        guard activeDrag?.isBatchDrag != true else { return }
        let batchActive = isMultiSelecting
        if !selectedAppIDs.isEmpty {
            selectedAppIDs = selectedAppIDs.filter { id in
                guard let tile = tileLookup[id] else { return false }
                return !tile.entry.isFolder
            }
        }
        for tile in tileLookup.values where !tile.entry.isFolder {
            tile.setBatchModeActive(batchActive)
            if selectedAppIDs.contains(tile.entryID) {
                tile.setMultiSelected(true, animated: false)
            }
        }
    }

    private func layoutAllPages(animated: Bool) {
        let width = bounds.width
        let height = bounds.height
        guard width > 10, height > 10 else { return }

        metrics = computeMetrics()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let pageCount = max(1, pageLayers.count)
        pagesContainerLayer.bounds = CGRect(x: 0, y: 0, width: width * CGFloat(pageCount), height: height)

        for (pageIndex, pageLayer) in pageLayers.enumerated() {
            pageLayer.frame = CGRect(x: floor(CGFloat(pageIndex) * width), y: 0, width: width, height: height)
            let tiles = tileLayersByPage[pageIndex]

            for (index, tile) in tiles.enumerated() {
                tile.layoutTile(cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight), iconSize: metrics.iconSize)
                tile.anchorPoint = CGPoint(x: 0, y: 0)
                let targetPos = slotOriginInPage(for: index)
                if animated {
                    tile.animatePosition(to: targetPos)
                } else {
                    tile.position = targetPos
                }
            }
        }

        emptyStateLayer.frame = CGRect(x: 0, y: floor(height * 0.52), width: width, height: 34)
        applyContainerScrollPosition()
        CATransaction.commit()
    }

    // MARK: - 120Hz Spring Physics & Paging

    private var pageWidth: CGFloat {
        max(1.0, bounds.width)
    }

    private var maxScrollOffset: CGFloat {
        CGFloat(max(0, displayedPages.count - 1)) * pageWidth
    }

    private func snapImmediately(toPage page: Int) {
        stopDisplayLink()
        isSpringAnimating = false
        isTrackpadDragging = false
        velocityX = 0
        let clamped = max(0, min(page, displayedPages.count - 1))
        currentPage = clamped
        scrollOffsetX = CGFloat(clamped) * pageWidth
        targetOffsetX = scrollOffsetX
        rawDragOffsetX = scrollOffsetX
        dragTargetOffsetX = scrollOffsetX
        applyContainerScrollPosition()
        notifyPageState()
    }

    private func animateSpring(toPage page: Int, initialVelocity: CGFloat) {
        let clamped = max(0, min(page, displayedPages.count - 1))
        currentPage = clamped
        if !isSearchActive {
            savedNormalPage = clamped
        }
        targetOffsetX = CGFloat(clamped) * pageWidth
        velocityX = initialVelocity
        isSpringAnimating = true
        startDisplayLink()
        notifyPageState()
    }

    private func applyContainerScrollPosition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pagesContainerLayer.position = CGPoint(x: -scrollOffsetX, y: 0)
        CATransaction.commit()
        updateFolderGlassFrames()
    }

    private func notifyPageState() {
        let progress = pageWidth > 0 ? (scrollOffsetX / pageWidth) : 0
        onPageStateChanged?(currentPage, max(1, displayedPages.count), progress)
    }

    private func startDisplayLink() {
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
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

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = 0
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let now = link.targetTimestamp > 0 ? link.targetTimestamp : CACurrentMediaTime()
        let dt: CFTimeInterval
        if lastFrameTimestamp == 0 {
            dt = link.duration > 0 ? min(link.duration, 1.0 / 60.0) : (1.0 / 120.0)
        } else {
            dt = min(max(now - lastFrameTimestamp, 0.002), 1.0 / 30.0)
        }
        lastFrameTimestamp = now

        if isTrackpadDragging {
            let alpha = 1.0 - exp(-CGFloat(dt) * 38.0)
            let diff = dragTargetOffsetX - scrollOffsetX
            if abs(diff) > 0.05 {
                scrollOffsetX += diff * alpha
            } else {
                scrollOffsetX = dragTargetOffsetX
            }
            applyContainerScrollPosition()
            notifyPageState()
            return
        }

        guard isSpringAnimating else {
            stopDisplayLink()
            return
        }

        let stiffness: CGFloat = 86.0
        let damping: CGFloat = 18.8

        var remaining = CGFloat(dt)
        let maxStep: CGFloat = 0.004
        while remaining > 0 {
            let step = min(remaining, maxStep)
            let displacement = scrollOffsetX - targetOffsetX
            let springForce = -stiffness * displacement
            let dampingForce = -damping * velocityX
            let acceleration = springForce + dampingForce
            velocityX += acceleration * step
            scrollOffsetX += velocityX * step
            remaining -= step
        }

        if abs(scrollOffsetX - targetOffsetX) < 0.25 && abs(velocityX) < 3.0 {
            scrollOffsetX = round(targetOffsetX)
            velocityX = 0
            isSpringAnimating = false
            stopDisplayLink()
        }

        applyContainerScrollPosition()
        notifyPageState()
    }

    private func applyRubberBand(to rawOffset: CGFloat) -> CGFloat {
        let maxOff = maxScrollOffset
        if rawOffset >= 0 && rawOffset <= maxOff {
            return rawOffset
        }
        let overscroll = rawOffset < 0 ? rawOffset : (rawOffset - maxOff)
        let d = abs(overscroll)
        let dim = pageWidth
        let c: CGFloat = 0.55
        let dampened = (1.0 - (1.0 / ((d * c / dim) + 1.0))) * dim * 0.42
        return rawOffset < 0 ? -dampened : (maxOff + dampened)
    }

    // MARK: - Trackpad Two-Finger Swipe & Mouse Wheel Input

    override func scrollWheel(with event: NSEvent) {
        guard activeDrag == nil else { return }
        if event.hasPreciseScrollingDeltas {
            handleTrackpadScroll(event)
        } else {
            handleMouseWheelScroll(event)
        }
    }

    private func handleTrackpadScroll(_ event: NSEvent) {
        if event.momentumPhase != [] {
            if ignoreMomentumForGesture {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    ignoreMomentumForGesture = false
                }
                return
            }
            return
        }

        let phase = event.phase
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if phase == .began {
            isSpringAnimating = false
            isTrackpadDragging = true
            gestureAxisLocked = false
            gestureIsHorizontal = true
            gestureAccumX = 0
            gestureAccumY = 0
            ignoreMomentumForGesture = false
            gestureStartPage = currentPage
            rawDragOffsetX = scrollOffsetX
            dragTargetOffsetX = scrollOffsetX
            recentDeltas.removeAll(keepingCapacity: true)
            pressedTile?.setPressed(false)
            pressedTile = nil
            startDisplayLink()
            return
        }

        if phase == .changed {
            if !isTrackpadDragging {
                isSpringAnimating = false
                isTrackpadDragging = true
                gestureAxisLocked = false
                gestureIsHorizontal = true
                gestureAccumX = 0
                gestureAccumY = 0
                gestureStartPage = currentPage
                rawDragOffsetX = scrollOffsetX
                dragTargetOffsetX = scrollOffsetX
                recentDeltas.removeAll(keepingCapacity: true)
                startDisplayLink()
            }

            if !gestureAxisLocked {
                gestureAccumX += abs(dx)
                gestureAccumY += abs(dy)
                if gestureAccumX + gestureAccumY >= 4.0 {
                    gestureAxisLocked = true
                    gestureIsHorizontal = gestureAccumX >= gestureAccumY * 0.45
                }
            }

            if gestureIsHorizontal && dx != 0 {
                rawDragOffsetX -= dx
                dragTargetOffsetX = applyRubberBand(to: rawDragOffsetX)

                let now = event.timestamp
                recentDeltas.append((time: now, delta: -dx))
                recentDeltas.removeAll { now - $0.time > 0.085 }
            }
            return
        }

        if phase == .ended || phase == .cancelled {
            guard isTrackpadDragging else { return }
            isTrackpadDragging = false
            ignoreMomentumForGesture = true

            let flickVelocity = computeRecentVelocity()
            let baseOffset = CGFloat(gestureStartPage) * pageWidth
            let draggedDistance = dragTargetOffsetX - baseOffset
            let pageThreshold = pageWidth * 0.22
            let velocityThreshold: CGFloat = 380.0

            var targetPage = gestureStartPage
            if flickVelocity > velocityThreshold || draggedDistance > pageThreshold {
                targetPage = gestureStartPage + 1
            } else if flickVelocity < -velocityThreshold || draggedDistance < -pageThreshold {
                targetPage = gestureStartPage - 1
            }

            let clampedTarget = max(0, min(targetPage, displayedPages.count - 1))
            let desiredDirection = CGFloat(clampedTarget) * pageWidth - scrollOffsetX

            var carriedVelocity = flickVelocity * 0.35
            if desiredDirection > 0 && carriedVelocity < 0 {
                carriedVelocity = 0
            } else if desiredDirection < 0 && carriedVelocity > 0 {
                carriedVelocity = 0
            }
            carriedVelocity = max(-750, min(750, carriedVelocity))

            animateSpring(toPage: clampedTarget, initialVelocity: carriedVelocity)
            recentDeltas.removeAll(keepingCapacity: true)
        }
    }

    private func computeRecentVelocity() -> CGFloat {
        guard recentDeltas.count >= 2,
              let first = recentDeltas.first,
              let last = recentDeltas.last else {
            return 0
        }
        let dt = last.time - first.time
        guard dt > 0.004 else { return 0 }
        let totalDelta = recentDeltas.reduce(CGFloat(0)) { $0 + $1.delta }
        return totalDelta / CGFloat(dt)
    }

    private func handleMouseWheelScroll(_ event: NSEvent) {
        let now = event.timestamp
        guard now - lastDiscreteWheelTime > 0.42 else { return }

        let primaryDelta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        guard abs(primaryDelta) > 0.1 else { return }

        lastDiscreteWheelTime = now
        if primaryDelta < 0 {
            goToNextPage()
        } else {
            goToPreviousPage()
        }
    }

    // MARK: - Pointer Click, Multi-Selection, Context Menu & Drag-and-Drop

    override func mouseDown(with event: NSEvent) {
        guard activeDrag == nil && !isSystemDockDragActive else { return }
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        pressedTile?.setPressed(false)
        pressedTile = nil
        mouseDownOnEmptySpace = false
        toggleSelectOnMouseUp = false
        cancelMarqueeSelection()

        let isCommandHeld = event.modifierFlags.contains(.command)

        if let tile = hitTestTile(at: point) {
            pressedTile = tile
            if !isSearchActive && !tile.entry.isFolder && (isMultiSelecting || isCommandHeld) {
                toggleSelectOnMouseUp = true
            }
            tile.setPressed(true)
            folderGlassViews[tile.entryID]?.setPressed(true)
        } else {
            mouseDownOnEmptySpace = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isSystemDockDragActive else { return }
        let point = convert(event.locationInWindow, from: nil)

        if activeDrag != nil {
            updateActiveDrag(at: point, event: event)
            return
        }

        if isMarqueeSelecting {
            updateMarqueeSelection(to: point)
            return
        }

        let distance = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y)
        if distance > 7.0 {
            // Rubber-band marquee multi-selection on empty space in multi-select / batch mode
            if !isSearchActive && isMultiSelecting && mouseDownOnEmptySpace {
                mouseDownOnEmptySpace = false
                beginMarqueeSelection(from: mouseDownPoint, currentPoint: point, additive: event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift))
                return
            }

            mouseDownOnEmptySpace = false
            if toggleSelectOnMouseUp {
                // Dragging an already-selected app in multi-select mode starts a Batch Drag (or single drag if 1 selected)
                if !isSearchActive,
                   let tile = pressedTile,
                   case .app = tile.entry,
                   selectedAppIDs.contains(tile.entryID) {
                    toggleSelectOnMouseUp = false
                    folderGlassViews[tile.entryID]?.setPressed(false)
                    if selectedAppIDs.count >= 2 {
                        beginBatchDrag(primaryTile: tile, at: point)
                    } else {
                        exitMultiSelectMode(animated: false)
                        beginDrag(of: tile, at: point)
                    }
                    return
                }
                // Unselected tile in batch mode: keep taps clean without accidental reorder drag
                if let tile = pressedTile {
                    let stillInside = hitTestTile(at: point) === tile
                    tile.setPressed(stillInside)
                }
                return
            }

            if !isSearchActive && !isMultiSelecting, let tile = pressedTile {
                folderGlassViews[tile.entryID]?.setPressed(false)
                beginDrag(of: tile, at: point)
            } else if let tile = pressedTile {
                let stillInside = hitTestTile(at: point) === tile
                tile.setPressed(stillInside)
                folderGlassViews[tile.entryID]?.setPressed(stillInside)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !isSystemDockDragActive else { return }
        let point = convert(event.locationInWindow, from: nil)

        if isMarqueeSelecting {
            finishMarqueeSelection()
            pressedTile = nil
            mouseDownOnEmptySpace = false
            toggleSelectOnMouseUp = false
            return
        }

        if activeDrag != nil {
            finishActiveDrag(at: point)
            pressedTile = nil
            mouseDownOnEmptySpace = false
            toggleSelectOnMouseUp = false
            return
        }

        let shouldToggleSelect = toggleSelectOnMouseUp
        defer {
            if let tile = pressedTile {
                tile.setPressed(false)
                folderGlassViews[tile.entryID]?.setPressed(false)
            }
            pressedTile = nil
            mouseDownOnEmptySpace = false
            toggleSelectOnMouseUp = false
        }

        if let tile = pressedTile {
            if hitTestTile(at: point) === tile {
                if shouldToggleSelect, case .app(let app) = tile.entry {
                    toggleAppSelection(appID: app.id)
                    return
                }
                switch tile.entry {
                case .app(let app):
                    if isMultiSelecting {
                        toggleAppSelection(appID: app.id)
                    } else {
                        onLaunchApp?(app)
                    }
                case .folder(let folder):
                    if isMultiSelecting {
                        exitMultiSelectMode(animated: true)
                    }
                    let rectInView = folderIconRectInView(forFolderID: folder.id) ?? CGRect(x: point.x - 44, y: point.y - 44, width: 88, height: 88)
                    onOpenFolder?(folder, rectInView)
                }
            }
            return
        }

        if mouseDownOnEmptySpace {
            let distance = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y)
            if distance <= 8 {
                if isMultiSelecting {
                    if !isBatchSelectionMode {
                        // Exiting quick Command+Click selection on empty click without dismissing Launchpad
                        exitMultiSelectMode(animated: true)
                    }
                } else {
                    onDismissRequested?()
                }
            }
        }
    }

    // MARK: - Multi-Selection & Rubber-Band Marquee

    private func toggleAppSelection(appID: String) {
        guard let tile = tileLookup[appID], !tile.entry.isFolder else { return }
        if selectedAppIDs.contains(appID) {
            selectedAppIDs.remove(appID)
            tile.setMultiSelected(false, animated: true)
        } else {
            selectedAppIDs.insert(appID)
            tile.setMultiSelected(true, animated: true)
        }
        applyBatchModeStateToAllTiles(active: isMultiSelecting)
        onMultiSelectStateChanged?(isMultiSelecting, selectedAppIDs.count)
    }

    private func beginMarqueeSelection(from start: CGPoint, currentPoint: CGPoint, additive: Bool) {
        isMarqueeSelecting = true
        marqueeStartPoint = start
        marqueePreExistingSelection = additive ? selectedAppIDs : []
        effectiveAppearance.performAsCurrentDrawingAppearance {
            marqueeLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            marqueeLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.72).cgColor
        }
        marqueeLayer.isHidden = false
        updateMarqueeSelection(to: currentPoint)
    }

    private func updateMarqueeSelection(to currentPoint: CGPoint) {
        let minX = min(marqueeStartPoint.x, currentPoint.x)
        let minY = min(marqueeStartPoint.y, currentPoint.y)
        let width = abs(currentPoint.x - marqueeStartPoint.x)
        let height = abs(currentPoint.y - marqueeStartPoint.y)
        let selectionRect = CGRect(x: minX, y: minY, width: width, height: height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.frame = selectionRect
        CATransaction.commit()

        guard currentPage >= 0 && currentPage < tileLayersByPage.count,
              let rootLayer = self.layer else { return }

        var nextSelection = marqueePreExistingSelection
        for tile in tileLayersByPage[currentPage] where !tile.isHidden && !tile.entry.isFolder {
            let iconRectInView = rootLayer.convert(tile.iconFrameInTile, from: tile)
            if selectionRect.intersects(iconRectInView) {
                nextSelection.insert(tile.entryID)
            }
        }

        let newlySelected = nextSelection.subtracting(selectedAppIDs)
        let newlyDeselected = selectedAppIDs.subtracting(nextSelection)
        selectedAppIDs = nextSelection

        for id in newlySelected {
            tileLookup[id]?.setMultiSelected(true, animated: true)
        }
        for id in newlyDeselected {
            tileLookup[id]?.setMultiSelected(false, animated: false)
        }
        if !newlySelected.isEmpty || !newlyDeselected.isEmpty {
            applyBatchModeStateToAllTiles(active: isMultiSelecting)
            onMultiSelectStateChanged?(isMultiSelecting, selectedAppIDs.count)
        }
    }

    private func finishMarqueeSelection() {
        cancelMarqueeSelection()
        onMultiSelectStateChanged?(isMultiSelecting, selectedAppIDs.count)
    }

    private func cancelMarqueeSelection() {
        guard isMarqueeSelecting || !marqueeLayer.isHidden else { return }
        isMarqueeSelecting = false
        marqueePreExistingSelection.removeAll()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = true
        marqueeLayer.frame = .zero
        CATransaction.commit()
    }

    // MARK: - Right-Click Context Menus

    override func menu(for event: NSEvent) -> NSMenu? {
        guard activeDrag == nil && !isSystemDockDragActive && !isSearchActive else { return nil }

        let point = convert(event.locationInWindow, from: nil)
        let hitTile = hitTestTile(at: point)

        // 1. Right-click on a Folder -> Dissolve Folder
        if let tile = hitTile, case .folder(let folder) = tile.entry {
            let menu = NSMenu()
            let dissolveItem = NSMenuItem(
                title: "解散文件夹（提出全部应用）",
                action: #selector(handleMenuDissolveFolder(_:)),
                keyEquivalent: ""
            )
            dissolveItem.target = self
            dissolveItem.representedObject = folder.id
            dissolveItem.image = NSImage(systemSymbolName: "folder.badge.minus", accessibilityDescription: nil)
            menu.addItem(dissolveItem)

            menu.addItem(NSMenuItem.separator())
            if isBatchSelectionMode {
                let exitItem = NSMenuItem(title: "退出批量选择模式", action: #selector(handleMenuCancelSelection), keyEquivalent: "")
                exitItem.target = self
                menu.addItem(exitItem)
            } else {
                let batchItem = NSMenuItem(title: "进入批量选择模式", action: #selector(handleMenuEnterBatchMode(_:)), keyEquivalent: "")
                batchItem.target = self
                menu.addItem(batchItem)
            }
            return menu
        }

        // 2. Active multi-selection (either Command+Click selections or Batch Selection Mode)
        if isMultiSelecting {
            if selectedAppIDs.isEmpty, let tile = hitTile, case .app(let app) = tile.entry {
                toggleAppSelection(appID: app.id)
            }

            let menu = NSMenu()
            let count = selectedAppIDs.count
            if count > 0 {
                let groupTitle = count > 1 ? "收进新建文件夹（\(count) 个应用）" : "收进新建文件夹"
                let groupItem = NSMenuItem(title: groupTitle, action: #selector(handleMenuGroupSelectedIntoFolder), keyEquivalent: "")
                groupItem.target = self
                groupItem.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
                menu.addItem(groupItem)

                let hideTitle = count > 1 ? "批量隐藏所选应用（\(count) 个）" : "批量隐藏所选应用"
                let hideItem = NSMenuItem(title: hideTitle, action: #selector(handleMenuBatchHideSelected), keyEquivalent: "")
                hideItem.target = self
                hideItem.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
                menu.addItem(hideItem)

                menu.addItem(NSMenuItem.separator())
            }

            let cancelItem = NSMenuItem(title: "取消选择", action: #selector(handleMenuCancelSelection), keyEquivalent: "")
            cancelItem.target = self
            cancelItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
            menu.addItem(cancelItem)
            return menu
        }

        // 3. Single App right-click
        if let tile = hitTile, case .app(let app) = tile.entry {
            let menu = NSMenu()
            let hideItem = NSMenuItem(title: "隐藏此应用", action: #selector(handleMenuHideSingleApp(_:)), keyEquivalent: "")
            hideItem.target = self
            hideItem.representedObject = app.id
            hideItem.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
            menu.addItem(hideItem)

            menu.addItem(NSMenuItem.separator())

            let batchItem = NSMenuItem(title: "进入批量选择模式", action: #selector(handleMenuEnterBatchMode(_:)), keyEquivalent: "")
            batchItem.target = self
            batchItem.representedObject = app.id
            batchItem.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
            menu.addItem(batchItem)
            return menu
        }

        // 4. Empty space right-click
        let menu = NSMenu()
        let batchItem = NSMenuItem(title: "批量选择模式", action: #selector(handleMenuEnterBatchMode(_:)), keyEquivalent: "")
        batchItem.target = self
        batchItem.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
        menu.addItem(batchItem)
        return menu
    }

    @objc private func handleMenuHideSingleApp(_ sender: NSMenuItem) {
        guard let appID = sender.representedObject as? String,
              let tile = tileLookup[appID],
              case .app(let app) = tile.entry else { return }
        onHideAppsRequested?([app])
    }

    @objc private func handleMenuDissolveFolder(_ sender: NSMenuItem) {
        guard let folderID = sender.representedObject as? String else { return }
        guard layoutModel.dissolveFolder(withID: folderID) else { return }
        displayedPages = layoutModel.pages
        currentPage = min(currentPage, max(0, displayedPages.count - 1))
        savedNormalPage = currentPage
        syncLayersToDisplayedPages(animated: true)
        if scrollOffsetX > maxScrollOffset {
            animateSpring(toPage: currentPage, initialVelocity: 0)
        }
        onLayoutDidChange?(layoutModel)
    }

    @objc private func handleMenuEnterBatchMode(_ sender: NSMenuItem) {
        let initialAppID = sender.representedObject as? String
        enterBatchSelectionMode(initialAppID: initialAppID)
    }

    @objc private func handleMenuGroupSelectedIntoFolder() {
        let ids = selectedAppIDs
        guard !ids.isEmpty else { return }
        exitMultiSelectMode(animated: false)

        guard layoutModel.groupAppsIntoNewFolder(appIDs: ids) != nil else { return }
        displayedPages = layoutModel.pages
        currentPage = min(currentPage, max(0, displayedPages.count - 1))
        savedNormalPage = currentPage
        syncLayersToDisplayedPages(animated: true)
        if scrollOffsetX > maxScrollOffset {
            animateSpring(toPage: currentPage, initialVelocity: 0)
        }
        onLayoutDidChange?(layoutModel)
    }

    @objc private func handleMenuBatchHideSelected() {
        let ids = selectedAppIDs
        guard !ids.isEmpty else { return }
        let appsToHide: [AppItem] = ids.compactMap { id in
            if let tile = tileLookup[id], case .app(let app) = tile.entry {
                return app
            }
            return nil
        }
        exitMultiSelectMode(animated: false)
        guard !appsToHide.isEmpty else { return }
        onHideAppsRequested?(appsToHide)
    }

    @objc private func handleMenuCancelSelection() {
        exitMultiSelectMode(animated: true)
    }

    // MARK: - External Drag Handoff (From Expanded Folder)

    func beginExternalAppDrag(app: AppItem, atWindowPoint windowPoint: CGPoint) {
        guard !isSearchActive else { return }
        let viewPoint = convert(windowPoint, from: nil)

        let entry = LaunchpadEntry.app(app)
        let backup = layoutModel
        let targetSlot = slotIndexOnCurrentPage(for: viewPoint)

        layoutModel.insertEntry(entry, atPage: currentPage, index: targetSlot)
        displayedPages = layoutModel.pages

        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let floating = AppIconLayer(
            entry: entry,
            iconCache: iconCache,
            backingScale: backingScale,
            appearance: effectiveAppearance,
            isClassicStyle: isClassicStyle
        )
        floating.layoutTile(cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight), iconSize: metrics.iconSize)
        floating.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        floating.position = viewPoint
        floating.zPosition = 500
        floating.transform = CATransform3DMakeScale(1.12, 1.12, 1.0)
        floating.opacity = 0.94
        dragOverlayView.layer?.addSublayer(floating)

        let loc = layoutModel.location(ofEntryID: entry.id) ?? (currentPage, targetSlot)
        activeDrag = ActiveDrag(
            entry: entry,
            batchApps: nil,
            floatingLayer: floating,
            grabOffset: .zero,
            placeholderPage: loc.page,
            placeholderIndex: loc.index,
            isExternal: true,
            originalLayoutBackup: backup
        )

        syncLayersToDisplayedPages(animated: true)
    }

    func updateExternalAppDrag(atWindowPoint windowPoint: CGPoint) {
        guard activeDrag != nil else { return }
        let viewPoint = convert(windowPoint, from: nil)
        updateActiveDrag(at: viewPoint, event: NSApp.currentEvent)
    }

    func endExternalAppDrag(atWindowPoint windowPoint: CGPoint) {
        guard activeDrag != nil else { return }
        let viewPoint = convert(windowPoint, from: nil)
        finishActiveDrag(at: viewPoint)
    }

    // MARK: - Internal Drag Engine

    private func beginDrag(of tile: AppIconLayer, at point: CGPoint) {
        guard let rootLayer = self.layer,
              let loc = layoutModel.location(ofEntryID: tile.entryID) else { return }

        tile.setPressed(false)
        pressedTile = nil

        let floating = tile.makeFloatingDragClone(iconCache: iconCache)
        let tileCenterInView = rootLayer.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), from: tile)
        let grabOffset = CGPoint(x: tileCenterInView.x - point.x, y: tileCenterInView.y - point.y)

        floating.position = CGPoint(x: point.x + grabOffset.x, y: point.y + grabOffset.y)
        floating.zPosition = 500
        dragOverlayView.layer?.addSublayer(floating)

        // Smooth lift spring scale
        let liftSpring = CASpringAnimation(keyPath: "transform")
        liftSpring.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        liftSpring.toValue = NSValue(caTransform3D: CATransform3DMakeScale(1.12, 1.12, 1.0))
        liftSpring.stiffness = 380
        liftSpring.damping = 26
        liftSpring.duration = liftSpring.settlingDuration
        floating.transform = CATransform3DMakeScale(1.12, 1.12, 1.0)
        floating.opacity = 0.94
        floating.add(liftSpring, forKey: "dragLift")

        tile.isHidden = true
        folderGlassViews[tile.entryID]?.isHidden = true

        activeDrag = ActiveDrag(
            entry: tile.entry,
            batchApps: nil,
            floatingLayer: floating,
            grabOffset: grabOffset,
            placeholderPage: loc.page,
            placeholderIndex: loc.index,
            isExternal: false,
            originalLayoutBackup: layoutModel
        )
    }

    private func beginBatchDrag(primaryTile: AppIconLayer, at point: CGPoint) {
        guard let rootLayer = self.layer,
              case .app(let primaryApp) = primaryTile.entry,
              let primaryLoc = layoutModel.location(ofEntryID: primaryApp.id) else { return }

        // Collect all selected top-level apps in their exact relative grid order
        var orderedApps: [AppItem] = []
        for page in layoutModel.pages {
            for entry in page {
                if case .app(let item) = entry, selectedAppIDs.contains(item.id) {
                    orderedApps.append(item)
                }
            }
        }
        guard orderedApps.count >= 2 else {
            exitMultiSelectMode(animated: false)
            beginDrag(of: primaryTile, at: point)
            return
        }

        primaryTile.setPressed(false)
        pressedTile = nil

        let backup = layoutModel
        let selectedIDSet = Set(orderedApps.map(\.id))

        // Pause wiggle/hollow rings while dragging the consolidated stack
        for tile in tileLookup.values {
            tile.stopMultiSelectAnimation()
        }

        // Compute primary tile center before mutating layout
        let tileCenterInView = rootLayer.convert(CGPoint(x: primaryTile.bounds.midX, y: primaryTile.bounds.midY), from: primaryTile)
        let grabOffset = CGPoint(x: tileCenterInView.x - point.x, y: tileCenterInView.y - point.y)

        // Build stacked floating preview (primary icon on top + up to 3 fanned icons behind + numeric count pill)
        let stackLayer = makeBatchFloatingStackLayer(orderedApps: orderedApps, primaryApp: primaryApp)
        stackLayer.position = CGPoint(x: point.x + grabOffset.x, y: point.y + grabOffset.y)
        stackLayer.zPosition = 500
        dragOverlayView.layer?.addSublayer(stackLayer)

        let liftSpring = CASpringAnimation(keyPath: "transform")
        liftSpring.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(0.92, 0.92, 1.0))
        liftSpring.toValue = NSValue(caTransform3D: CATransform3DMakeScale(1.06, 1.06, 1.0))
        liftSpring.stiffness = 380
        liftSpring.damping = 25
        liftSpring.duration = liftSpring.settlingDuration
        stackLayer.transform = CATransform3DMakeScale(1.06, 1.06, 1.0)
        stackLayer.add(liftSpring, forKey: "batchDragLift")

        // Remove all selected apps OTHER than primaryApp so primaryApp acts as a single invisible placeholder
        // that smoothly parts neighbor icons and supports cross-page edge turning & folder merging.
        let otherIDs = selectedIDSet.subtracting([primaryApp.id])
        for p in layoutModel.pages.indices {
            layoutModel.pages[p].removeAll { entry in
                if case .app(let item) = entry {
                    return otherIDs.contains(item.id)
                }
                return false
            }
        }
        // Keep currentPage valid even if all other items on earlier pages were removed
        let placeholderLoc = layoutModel.location(ofEntryID: primaryApp.id) ?? primaryLoc

        activeDrag = ActiveDrag(
            entry: .app(primaryApp),
            batchApps: orderedApps,
            floatingLayer: stackLayer,
            grabOffset: grabOffset,
            placeholderPage: placeholderLoc.page,
            placeholderIndex: placeholderLoc.index,
            isExternal: false,
            originalLayoutBackup: backup
        )

        displayedPages = layoutModel.pages
        syncLayersToDisplayedPages(animated: true)
    }

    private func makeBatchFloatingStackLayer(orderedApps: [AppItem], primaryApp: AppItem) -> CALayer {
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let iconSize = max(56.0, metrics.iconSize)
        let containerSize = CGSize(width: iconSize + 28.0, height: iconSize + 28.0)

        let container = CALayer()
        container.actions = Self.noImplicitActions
        container.bounds = CGRect(origin: .zero, size: containerSize)
        container.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        container.contentsScale = backingScale

        // Put primaryApp on top and up to 3 other selected apps fanned behind it
        var previewApps: [AppItem] = [primaryApp]
        for app in orderedApps where app.id != primaryApp.id && previewApps.count < 4 {
            previewApps.append(app)
        }

        let center = CGPoint(x: containerSize.width * 0.5, y: containerSize.height * 0.5)
        let fanConfigs: [(dx: CGFloat, dy: CGFloat, angleDeg: CGFloat, scale: CGFloat, opacity: Float)] = [
            (0, 0, 0, 1.0, 0.98),
            (-7.0, -4.0, -6.5, 0.94, 0.90),
            (7.5, -5.0, 6.0, 0.90, 0.84),
            (-2.0, -9.0, -2.5, 0.86, 0.76)
        ]

        // Add back-to-front so index 0 (primaryApp) renders on top
        for i in stride(from: previewApps.count - 1, through: 0, by: -1) {
            let app = previewApps[i]
            let cfg = fanConfigs[min(i, fanConfigs.count - 1)]
            let layer = CALayer()
            layer.actions = Self.noImplicitActions
            layer.bounds = CGRect(x: 0, y: 0, width: iconSize, height: iconSize)
            layer.position = CGPoint(x: center.x + cfg.dx, y: center.y + cfg.dy)
            layer.contentsGravity = .resizeAspect
            layer.contentsScale = backingScale
            layer.minificationFilter = .trilinear
            layer.magnificationFilter = .trilinear
            layer.contents = iconCache.icon(for: app)
            layer.opacity = cfg.opacity

            var t = CATransform3DIdentity
            t = CATransform3DRotate(t, cfg.angleDeg * .pi / 180.0, 0, 0, 1)
            t = CATransform3DScale(t, cfg.scale, cfg.scale, 1.0)
            layer.transform = t
            container.addSublayer(layer)
        }

        // Crisp numeric count badge at top-right corner of the stack
        let countText = "\(orderedApps.count)"
        let badgeHeight: CGFloat = 24.0
        let badgeWidth: CGFloat = max(24.0, CGFloat(countText.count) * 10.0 + 14.0)
        if let badgeImg = renderBatchCountBadge(text: countText, size: CGSize(width: badgeWidth, height: badgeHeight), scale: backingScale) {
            let badgeLayer = CALayer()
            badgeLayer.actions = Self.noImplicitActions
            badgeLayer.contents = badgeImg
            badgeLayer.contentsScale = backingScale
            badgeLayer.frame = CGRect(
                x: center.x + iconSize * 0.5 - badgeWidth * 0.62,
                y: center.y + iconSize * 0.5 - badgeHeight * 0.55,
                width: badgeWidth,
                height: badgeHeight
            )
            badgeLayer.zPosition = 20
            container.addSublayer(badgeLayer)
        }

        return container
    }

    private func renderBatchCountBadge(text: String, size: CGSize, scale: CGFloat) -> CGImage? {
        let pxW = max(24, Int(ceil(size.width * scale)))
        let pxH = max(24, Int(ceil(size.height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.scaleBy(x: CGFloat(pxW) / size.width, y: CGFloat(pxH) / size.height)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let pillRect = CGRect(x: 1.5, y: 1.5, width: size.width - 3.0, height: size.height - 3.0)
        let radius = pillRect.height * 0.5
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.setFillColor(CGColor(red: 0.0, green: 0.478, blue: 1.0, alpha: 1.0))
        ctx.addPath(pillPath)
        ctx.fillPath()

        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
        ctx.setLineWidth(1.5)
        ctx.addPath(pillPath)
        ctx.strokePath()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13.0, weight: .bold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let textRect = CGRect(
            x: 0,
            y: floor((size.height - textSize.height) * 0.5),
            width: size.width,
            height: textSize.height
        )
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        attrStr.draw(in: textRect)
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }

    private func updateActiveDrag(at viewPoint: CGPoint, event: NSEvent?) {
        guard let drag = activeDrag else { return }

        // Hand off to a native system file NSDraggingSession when dragging a single .app into the bottom Dock band
        if !drag.isBatchDrag,
           case .app(let appItem) = drag.entry,
           let dragEvent = event,
           dragEvent.type == .leftMouseDragged,
           isPointInBottomDockZone(viewPoint) {
            handoffDragToSystemDock(app: appItem, drag: drag, at: viewPoint, event: dragEvent)
            return
        }

        let floatingCenter = CGPoint(x: viewPoint.x + drag.grabOffset.x, y: viewPoint.y + drag.grabOffset.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drag.floatingLayer.position = floatingCenter
        CATransaction.commit()

        // 1. Check left/right screen edges for cross-page auto-turning
        updateEdgeHover(at: viewPoint)

        // 2. If dragging an App (not a Folder), check whether overlapping another tile's icon body (merge zone)
        if !drag.entry.isFolder, let targetTile = hitTestMergeTarget(at: floatingCenter, excludingID: drag.entry.id) {
            let targetID = targetTile.entryID
            if mergeCandidateID != targetID {
                clearMergeHighlight()
                mergeCandidateID = targetID
                mergeDwellTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.activateMergeTarget(id: targetID)
                    }
                }
            }
            // Keep target tile stationary while cursor overlaps its icon body so it never runs away!
            return
        } else {
            clearMergeHighlight()
        }

        // 3. Reorder placeholder into nearest slot using directional center-pass hysteresis
        // (prevents target icons from fleeing before the cursor passes over them, and eliminates ping-pong swapping)
        guard !isSpringAnimating else { return }
        if let desiredIndex = reorderSlotIndexOnCurrentPage(for: floatingCenter, drag: drag) {
            movePlaceholder(toPage: currentPage, index: desiredIndex)
        }
    }

    private func isPointInBottomDockZone(_ viewPoint: CGPoint) -> Bool {
        // Strictly bounded by screen.visibleFrame's bottom Dock height (or a narrow bottom edge strip when Dock is auto-hidden)
        let triggerHeight: CGFloat = bottomDockHeight > 4.0 ? bottomDockHeight : 24.0
        return viewPoint.y <= triggerHeight
    }

    private func handoffDragToSystemDock(app: AppItem, drag: ActiveDrag, at viewPoint: CGPoint, event: NSEvent) {
        clearMergeHighlight()
        edgeFlipTimer?.invalidate()
        edgeFlipTimer = nil
        edgeHoverDirection = 0
        updateEdgeGlowVisual(direction: 0)
        drag.floatingLayer.removeFromSuperlayer()
        activeDrag = nil

        if !drag.isExternal {
            // Keep the app intact in its original Launchpad slot while pinning a copy/alias onto the Dock
            layoutModel = drag.originalLayoutBackup
            displayedPages = layoutModel.pages
            syncLayersToDisplayedPages(animated: true)
        } else {
            layoutModel.pruneEmptyPages()
            displayedPages = layoutModel.pages
            syncLayersToDisplayedPages(animated: true)
            onLayoutDidChange?(layoutModel)
        }

        let draggingItem = NSDraggingItem(pasteboardWriter: app.url as NSURL)
        let iconSize = max(48.0, metrics.iconSize)
        let dragImage: NSImage
        if let cgImg = iconCache.icon(for: app) {
            dragImage = NSImage(cgImage: cgImg, size: NSSize(width: iconSize, height: iconSize))
        } else {
            dragImage = NSWorkspace.shared.icon(forFile: app.path)
            dragImage.size = NSSize(width: iconSize, height: iconSize)
        }
        let dragFrame = NSRect(
            x: viewPoint.x - iconSize * 0.5,
            y: viewPoint.y - iconSize * 0.5,
            width: iconSize,
            height: iconSize
        )
        draggingItem.setDraggingFrame(dragFrame, contents: dragImage)

        isSystemDockDragActive = true
        onDockDragStateChanged?(true)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    // MARK: - NSDraggingSource

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isSystemDockDragActive = false
        onDockDragStateChanged?(false)
    }

    private func activateMergeTarget(id: String) {
        guard activeDrag != nil, mergeCandidateID == id else { return }
        activeMergeTargetID = id
        tileLookup[id]?.setMergeTargetHighlighted(true)
        folderGlassViews[id]?.setMergeHighlighted(true)
    }

    private func clearMergeHighlight() {
        mergeDwellTimer?.invalidate()
        mergeDwellTimer = nil
        mergeCandidateID = nil
        if let activeID = activeMergeTargetID {
            tileLookup[activeID]?.setMergeTargetHighlighted(false)
            folderGlassViews[activeID]?.setMergeHighlighted(false)
            activeMergeTargetID = nil
        }
    }

    private func updateEdgeHover(at viewPoint: CGPoint) {
        guard let drag = activeDrag else { return }
        let edgeZone = max(68.0, bounds.width * 0.065)

        let desiredDirection: Int
        if viewPoint.x < edgeZone && currentPage > 0 {
            desiredDirection = -1
        } else if viewPoint.x > bounds.width - edgeZone {
            let isLastPage = currentPage >= displayedPages.count - 1
            let currentHasOtherItems = displayedPages[currentPage].contains { $0.id != drag.entry.id }
            if !isLastPage || currentHasOtherItems {
                desiredDirection = 1
            } else {
                desiredDirection = 0
            }
        } else {
            desiredDirection = 0
        }

        if desiredDirection == edgeHoverDirection {
            return
        }

        edgeFlipTimer?.invalidate()
        edgeFlipTimer = nil
        edgeHoverDirection = desiredDirection
        updateEdgeGlowVisual(direction: desiredDirection)

        guard desiredDirection != 0 else { return }

        edgeFlipTimer = Timer.scheduledTimer(withTimeInterval: 0.50, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performEdgePageFlip(direction: desiredDirection)
            }
        }
    }

    private func performEdgePageFlip(direction: Int) {
        guard activeDrag != nil, edgeHoverDirection == direction else { return }

        if direction < 0 {
            guard currentPage > 0 else { return }
            let nextPage = currentPage - 1
            let insertIdx = min(displayedPages[nextPage].count, LaunchpadGridConfig.itemsPerPage - 1)
            movePlaceholder(toPage: nextPage, index: insertIdx)
            goToPage(nextPage, animated: true)
        } else {
            let nextPage = currentPage + 1
            if nextPage >= layoutModel.pages.count {
                // Automatically create a brand-new trailing page for the dragged item
                layoutModel.pages.append([])
                displayedPages = layoutModel.pages
            }
            let insertIdx = displayedPages[nextPage].count
            movePlaceholder(toPage: nextPage, index: insertIdx)
            goToPage(nextPage, animated: true)
        }

        // Re-arm timer if user continues holding at edge to cross another page
        edgeFlipTimer?.invalidate()
        edgeFlipTimer = Timer.scheduledTimer(withTimeInterval: 0.72, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performEdgePageFlip(direction: direction)
            }
        }
    }

    private func movePlaceholder(toPage targetPage: Int, index targetIndex: Int) {
        guard var drag = activeDrag else { return }
        guard targetPage >= 0 && targetPage < layoutModel.pages.count else { return }

        let currentCount = layoutModel.pages[targetPage].count
        let clampedIndex: Int
        if drag.placeholderPage == targetPage {
            clampedIndex = max(0, min(targetIndex, max(0, currentCount - 1)))
            if drag.placeholderIndex == clampedIndex { return }
        } else {
            clampedIndex = max(0, min(targetIndex, currentCount))
        }

        _ = layoutModel.removeEntry(withID: drag.entry.id)
        layoutModel.insertEntry(drag.entry, atPage: targetPage, index: clampedIndex)

        if let newLoc = layoutModel.location(ofEntryID: drag.entry.id) {
            drag.placeholderPage = newLoc.page
            drag.placeholderIndex = newLoc.index
            activeDrag = drag
        }

        displayedPages = layoutModel.pages
        syncLayersToDisplayedPages(animated: true)
    }

    private func finishActiveDrag(at viewPoint: CGPoint) {
        guard let drag = activeDrag else { return }
        // Accept merge if highlight is active OR if user released while still directly centered over a merge candidate
        let mergeTargetID = activeMergeTargetID ?? mergeCandidateID
        clearMergeHighlight()
        edgeFlipTimer?.invalidate()
        edgeFlipTimer = nil
        edgeHoverDirection = 0
        updateEdgeGlowVisual(direction: 0)

        let floatingLayer = drag.floatingLayer
        activeDrag = nil

        // Case A: Merge dragged app (or batch of apps) into target app / folder
        if let targetID = mergeTargetID,
           case .app(let draggedApp) = drag.entry,
           let targetTile = tileLookup[targetID],
           let rootLayer = self.layer {

            let targetCenterInView = rootLayer.convert(CGPoint(x: targetTile.bounds.midX, y: targetTile.bounds.midY), from: targetTile)

            _ = layoutModel.removeEntry(withID: draggedApp.id)
            if let batchApps = drag.batchApps, batchApps.count > 1 {
                _ = layoutModel.mergeApps(batchApps, ontoEntryID: targetID)
            } else {
                _ = layoutModel.mergeApp(draggedApp, ontoEntryID: targetID)
            }
            layoutModel.pruneEmptyPages()

            if drag.isBatchDrag {
                selectedAppIDs.removeAll()
                isBatchSelectionMode = false
                onMultiSelectStateChanged?(false, 0)
            }

            let finalPage = min(currentPage, max(0, layoutModel.pages.count - 1))
            displayedPages = layoutModel.pages
            currentPage = finalPage
            savedNormalPage = finalPage

            // Animate floating icon/stack shrinking smoothly into the target folder
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                floatingLayer.removeFromSuperlayer()
            }
            let posAnim = CABasicAnimation(keyPath: "position")
            posAnim.fromValue = NSValue(point: floatingLayer.position)
            posAnim.toValue = NSValue(point: targetCenterInView)
            posAnim.duration = 0.18
            posAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            floatingLayer.position = targetCenterInView
            floatingLayer.add(posAnim, forKey: "mergeDropPos")

            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = NSValue(caTransform3D: floatingLayer.transform)
            scaleAnim.toValue = NSValue(caTransform3D: CATransform3DMakeScale(0.35, 0.35, 1.0))
            scaleAnim.duration = 0.18
            floatingLayer.transform = CATransform3DMakeScale(0.35, 0.35, 1.0)
            floatingLayer.add(scaleAnim, forKey: "mergeDropScale")

            let fadeAnim = CABasicAnimation(keyPath: "opacity")
            fadeAnim.fromValue = floatingLayer.opacity
            fadeAnim.toValue = 0.0
            fadeAnim.duration = 0.16
            floatingLayer.opacity = 0.0
            floatingLayer.add(fadeAnim, forKey: "mergeDropFade")
            CATransaction.commit()

            syncLayersToDisplayedPages(animated: true)
            if scrollOffsetX > maxScrollOffset {
                animateSpring(toPage: finalPage, initialVelocity: 0)
            }
            onLayoutDidChange?(layoutModel)
            return
        }

        // Case B1: Batch Drag drop into target grid slot (insert all selected apps in original relative order)
        if let batchApps = drag.batchApps, batchApps.count > 1 {
            let placeholderLoc = layoutModel.location(ofEntryID: drag.entry.id) ?? (drag.placeholderPage, drag.placeholderIndex)
            _ = layoutModel.removeEntry(withID: drag.entry.id)
            layoutModel.insertAppsInOrder(batchApps, atPage: placeholderLoc.page, index: placeholderLoc.index)

            selectedAppIDs.removeAll()
            isBatchSelectionMode = false
            onMultiSelectStateChanged?(false, 0)

            displayedPages = layoutModel.pages
            let anchorID = batchApps[0].id
            let landedLoc = layoutModel.location(ofEntryID: anchorID)
            let finalPage = landedLoc?.page ?? min(currentPage, max(0, displayedPages.count - 1))
            currentPage = finalPage
            savedNormalPage = finalPage

            syncLayersToDisplayedPages(animated: true)

            if let anchorTile = tileLookup[anchorID], let rootLayer = self.layer {
                let destCenter = rootLayer.convert(CGPoint(x: anchorTile.bounds.midX, y: anchorTile.bounds.midY), from: anchorTile)
                CATransaction.begin()
                CATransaction.setCompletionBlock {
                    floatingLayer.removeFromSuperlayer()
                }
                let settlePos = CASpringAnimation(keyPath: "position")
                settlePos.fromValue = NSValue(point: floatingLayer.position)
                settlePos.toValue = NSValue(point: destCenter)
                settlePos.stiffness = 320
                settlePos.damping = 30
                settlePos.duration = min(0.22, settlePos.settlingDuration)
                floatingLayer.position = destCenter
                floatingLayer.add(settlePos, forKey: "batchDropPos")

                let settleFade = CABasicAnimation(keyPath: "opacity")
                settleFade.fromValue = floatingLayer.opacity
                settleFade.toValue = 0.0
                settleFade.duration = 0.18
                floatingLayer.opacity = 0.0
                floatingLayer.add(settleFade, forKey: "batchDropFade")
                CATransaction.commit()
            } else {
                floatingLayer.removeFromSuperlayer()
            }

            if abs(scrollOffsetX - CGFloat(finalPage) * pageWidth) > 1.0 {
                animateSpring(toPage: finalPage, initialVelocity: 0)
            }
            onLayoutDidChange?(layoutModel)
            return
        }

        // Case B2: Single item drop cleanly into placeholder slot
        layoutModel.pruneEmptyPages()
        displayedPages = layoutModel.pages
        let landedLoc = layoutModel.location(ofEntryID: drag.entry.id)
        let finalPage = landedLoc?.page ?? min(currentPage, max(0, displayedPages.count - 1))
        currentPage = finalPage
        savedNormalPage = finalPage

        syncLayersToDisplayedPages(animated: true)

        if let landedTile = tileLookup[drag.entry.id], let rootLayer = self.layer {
            landedTile.isHidden = true
            folderGlassViews[drag.entry.id]?.isHidden = true
            let destCenter = rootLayer.convert(CGPoint(x: landedTile.bounds.midX, y: landedTile.bounds.midY), from: landedTile)

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    floatingLayer.removeFromSuperlayer()
                    landedTile.isHidden = false
                    self?.folderGlassViews[drag.entry.id]?.isHidden = false
                }
            }

            let settlePos = CASpringAnimation(keyPath: "position")
            settlePos.fromValue = NSValue(point: floatingLayer.position)
            settlePos.toValue = NSValue(point: destCenter)
            settlePos.stiffness = 310
            settlePos.damping = 30
            settlePos.duration = min(0.24, settlePos.settlingDuration)
            floatingLayer.position = destCenter
            floatingLayer.add(settlePos, forKey: "dropSettlePos")

            let settleScale = CASpringAnimation(keyPath: "transform")
            settleScale.fromValue = NSValue(caTransform3D: floatingLayer.transform)
            settleScale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            settleScale.stiffness = 310
            settleScale.damping = 30
            settleScale.duration = min(0.24, settleScale.settlingDuration)
            floatingLayer.transform = CATransform3DIdentity
            floatingLayer.opacity = 1.0
            floatingLayer.add(settleScale, forKey: "dropSettleScale")
            CATransaction.commit()
        } else {
            floatingLayer.removeFromSuperlayer()
        }

        if abs(scrollOffsetX - CGFloat(finalPage) * pageWidth) > 1.0 {
            animateSpring(toPage: finalPage, initialVelocity: 0)
        }
        onLayoutDidChange?(layoutModel)
    }

    private func cancelActiveDragIfNeeded() {
        guard let drag = activeDrag else { return }
        clearMergeHighlight()
        edgeFlipTimer?.invalidate()
        edgeFlipTimer = nil
        edgeHoverDirection = 0
        updateEdgeGlowVisual(direction: 0)
        drag.floatingLayer.removeFromSuperlayer()
        activeDrag = nil

        if !drag.isExternal {
            layoutModel = drag.originalLayoutBackup
            displayedPages = layoutModel.pages
            syncLayersToDisplayedPages(animated: false)
        }
    }

    private func updateEdgeGlowVisual(direction: Int) {
        let glowWidth: CGFloat = 56.0
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let glowStrong = NSColor.labelColor.withAlphaComponent(0.14).cgColor
            let glowClear = NSColor.labelColor.withAlphaComponent(0.0).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if direction < 0 {
                edgeGlowLayer.frame = CGRect(x: 0, y: 0, width: glowWidth, height: bounds.height)
                edgeGlowLayer.colors = [glowStrong, glowClear]
                edgeGlowLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
                edgeGlowLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            } else if direction > 0 {
                edgeGlowLayer.frame = CGRect(x: bounds.width - glowWidth, y: 0, width: glowWidth, height: bounds.height)
                edgeGlowLayer.colors = [glowClear, glowStrong]
                edgeGlowLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
                edgeGlowLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            }
            CATransaction.commit()
        }

        let targetOpacity: Float = direction == 0 ? 0.0 : 1.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = edgeGlowLayer.presentation()?.opacity ?? edgeGlowLayer.opacity
        fade.toValue = targetOpacity
        fade.duration = 0.18
        edgeGlowLayer.opacity = targetOpacity
        edgeGlowLayer.add(fade, forKey: "edgeGlowOpacity")
    }

    // MARK: - Hit Testing Helpers

    /// Computes the target reorder index with directional center-pass hysteresis so:
    /// - Approaching a neighbor icon does NOT push it away before you can drop on it to merge a folder
    /// - Passing beyond a neighbor's center smoothly slides it out of the way with zero back-and-forth oscillation
    private func reorderSlotIndexOnCurrentPage(for viewPoint: CGPoint, drag: ActiveDrag) -> Int? {
        let cols = LaunchpadGridConfig.columns
        let rows = LaunchpadGridConfig.rows
        let countOnPage = currentPage < displayedPages.count ? displayedPages[currentPage].count : 0

        let relX = viewPoint.x - metrics.gridOriginX
        let relY = metrics.gridTopY - viewPoint.y

        let col = max(0, min(cols - 1, Int(floor(relX / max(1, metrics.cellWidth)))))
        let row = max(0, min(rows - 1, Int(floor(relY / max(1, metrics.cellHeight)))))
        let rawSlot = row * cols + col

        // Dropping into empty trailing space beyond the last item on the page always appends cleanly
        if rawSlot >= countOnPage {
            return max(0, countOnPage - (drag.placeholderPage == currentPage ? 1 : 0))
        }

        // If coming from a different page, allow placing cleanly once in any cell gap
        guard drag.placeholderPage == currentPage else {
            return max(0, min(rawSlot, countOnPage))
        }

        let currentSlot = drag.placeholderIndex
        if rawSlot == currentSlot {
            return nil
        }

        // For same-row moves, require crossing past the target cell's center in the direction of movement
        let currentRow = currentSlot / cols
        let cellCenterX = (CGFloat(col) + 0.5) * metrics.cellWidth
        if row == currentRow {
            if rawSlot > currentSlot && relX <= cellCenterX {
                return nil
            }
            if rawSlot < currentSlot && relX >= cellCenterX {
                return nil
            }
        } else {
            // Across rows: require crossing past the target row's vertical center (or landing cleanly in a horizontal gap)
            let cellCenterY = (CGFloat(row) + 0.5) * metrics.cellHeight
            if row > currentRow && relY <= cellCenterY && abs(relX - cellCenterX) < metrics.iconSize * 0.48 {
                return nil
            }
            if row < currentRow && relY >= cellCenterY && abs(relX - cellCenterX) < metrics.iconSize * 0.48 {
                return nil
            }
        }

        return max(0, min(rawSlot, max(0, countOnPage - 1)))
    }

    private func slotIndexOnCurrentPage(for viewPoint: CGPoint) -> Int {
        let cols = LaunchpadGridConfig.columns
        let rows = LaunchpadGridConfig.rows

        let relX = viewPoint.x - metrics.gridOriginX
        let relY = metrics.gridTopY - viewPoint.y

        let col = max(0, min(cols - 1, Int(floor(relX / max(1, metrics.cellWidth)))))
        let row = max(0, min(rows - 1, Int(floor(relY / max(1, metrics.cellHeight)))))
        let rawSlot = row * cols + col

        let countOnPage = currentPage < displayedPages.count ? displayedPages[currentPage].count : 0
        return max(0, min(rawSlot, countOnPage))
    }

    private func hitTestMergeTarget(at viewPoint: CGPoint, excludingID: String) -> AppIconLayer? {
        guard currentPage >= 0 && currentPage < tileLayersByPage.count else { return nil }
        guard let rootLayer = self.layer else { return nil }

        for tile in tileLayersByPage[currentPage] where tile.entryID != excludingID {
            let pointInTile = tile.convert(viewPoint, from: rootLayer)
            if tile.isPointInMergeZone(pointInTile: pointInTile) {
                return tile
            }
        }
        return nil
    }

    private func hitTestTile(at viewPoint: CGPoint) -> AppIconLayer? {
        guard currentPage >= 0 && currentPage < tileLayersByPage.count else { return nil }
        guard let rootLayer = self.layer else { return nil }

        let candidatePages = [currentPage - 1, currentPage, currentPage + 1]
            .filter { $0 >= 0 && $0 < tileLayersByPage.count }

        for pageIndex in candidatePages {
            for tile in tileLayersByPage[pageIndex] where !tile.isHidden {
                let pointInTile = tile.convert(viewPoint, from: rootLayer)
                if tile.hitTestInteractiveArea(pointInTile: pointInTile) {
                    return tile
                }
            }
        }
        return nil
    }
}
