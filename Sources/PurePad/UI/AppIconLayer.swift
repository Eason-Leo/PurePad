import AppKit
import CoreGraphics
import QuartzCore

/// Pure CALayer tile representing either a single App or a macOS 15 3x3 Frosted Folder on the Launchpad grid.
/// Uses pre-rendered Retina textures with zero live CALayer shadow blur passes for locked 120Hz ProMotion performance.
final class AppIconLayer: CALayer {
    private(set) var entry: LaunchpadEntry

    var entryID: String { entry.id }
    var appItem: AppItem? {
        if case .app(let item) = entry { return item }
        return nil
    }
    var folderItem: FolderItem? {
        if case .folder(let folder) = entry { return folder }
        return nil
    }

    private let selectionLayer = CALayer()
    private let mergeRingLayer = CALayer()
    private let iconLayer = CALayer()
    private let unselectedRingLayer = CALayer()
    private let checkBadgeLayer = CALayer()
    private let folderBackdropLayer = CAGradientLayer()
    private var folderMiniIconLayers: [CALayer] = []
    private let labelLayer = CALayer()

    private var isPressed = false
    private var isMergeHighlighted = false
    private var isBatchModeActive = false
    private var isMultiSelected = false
    var usesExternalFolderGlass: Bool = false {
        didSet {
            if entry.isFolder {
                folderBackdropLayer.isHidden = usesExternalFolderGlass
            }
        }
    }

    private var currentIconSize: CGFloat = 88
    private var renderedLabelText: String = ""
    private var renderedLabelWidth: CGFloat = 0
    private var renderedLabelScale: CGFloat = 0
    private var renderedAppearanceName: NSAppearance.Name?
    private var renderedClassicStyle: Bool = false
    private var currentAppearance: NSAppearance?
    private(set) var isClassicStyle: Bool = false

    var iconFrameInTile: CGRect {
        entry.isFolder ? folderBackdropLayer.frame : iconLayer.frame
    }

    @MainActor
    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "cornerRadius": NSNull()
    ]

    @MainActor
    init(
        entry: LaunchpadEntry,
        iconCache: IconCache,
        backingScale: CGFloat,
        appearance: NSAppearance? = nil,
        isClassicStyle: Bool = false
    ) {
        self.entry = entry
        self.currentAppearance = appearance ?? NSApp.effectiveAppearance
        self.isClassicStyle = isClassicStyle
        super.init()

        self.actions = Self.disabledActions
        self.contentsScale = backingScale

        // Selection highlight (top search match) — styled dynamically via semantic labelColor
        selectionLayer.actions = Self.disabledActions
        selectionLayer.borderWidth = 1.0
        selectionLayer.isHidden = true
        addSublayer(selectionLayer)

        // Merge-into-folder highlight ring — styled dynamically via semantic labelColor
        mergeRingLayer.actions = Self.disabledActions
        mergeRingLayer.borderWidth = 1.5
        mergeRingLayer.opacity = 0.0
        mergeRingLayer.isHidden = true
        addSublayer(mergeRingLayer)

        // Single App icon layer
        iconLayer.actions = Self.disabledActions
        iconLayer.contentsGravity = .resizeAspect
        iconLayer.contentsScale = backingScale
        iconLayer.minificationFilter = .trilinear
        iconLayer.magnificationFilter = .trilinear
        addSublayer(iconLayer)

        // Delicate hollow circular placeholder for unselected icons while Batch Selection Mode is active
        unselectedRingLayer.actions = Self.disabledActions
        unselectedRingLayer.contentsGravity = .resizeAspect
        unselectedRingLayer.contentsScale = backingScale
        unselectedRingLayer.contents = Self.cachedUnselectedRingImage(scale: backingScale)
        unselectedRingLayer.isHidden = true
        unselectedRingLayer.zPosition = 18
        iconLayer.addSublayer(unselectedRingLayer)

        // Clean circular checkmark badge for multi-selection (child of iconLayer so it tracks bounce & wiggle)
        checkBadgeLayer.actions = Self.disabledActions
        checkBadgeLayer.contentsGravity = .resizeAspect
        checkBadgeLayer.contentsScale = backingScale
        checkBadgeLayer.contents = Self.cachedSelectionBadgeImage(scale: backingScale)
        checkBadgeLayer.isHidden = true
        checkBadgeLayer.zPosition = 20
        iconLayer.addSublayer(checkBadgeLayer)

        // Fallback folder backdrop (only used by floating drag clones; grid folders use FolderGlassTileView)
        folderBackdropLayer.actions = Self.disabledActions
        folderBackdropLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        folderBackdropLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        folderBackdropLayer.borderWidth = 0.9
        folderBackdropLayer.masksToBounds = true
        addSublayer(folderBackdropLayer)

        for _ in 0..<9 {
            let mini = CALayer()
            mini.actions = Self.disabledActions
            mini.contentsGravity = .resizeAspect
            mini.contentsScale = backingScale
            mini.minificationFilter = .trilinear
            mini.magnificationFilter = .trilinear
            folderBackdropLayer.addSublayer(mini)
            folderMiniIconLayers.append(mini)
        }

        // Pre-rendered Retina semantic label texture (zero drop shadow, crisp in Light & Dark Mode)
        labelLayer.actions = Self.disabledActions
        labelLayer.contentsGravity = .center
        labelLayer.contentsScale = backingScale
        labelLayer.minificationFilter = .trilinear
        labelLayer.magnificationFilter = .trilinear
        addSublayer(labelLayer)

        applySemanticColors()
        configureVisuals(using: iconCache)
    }

    override init(layer: Any) {
        if let other = layer as? AppIconLayer {
            self.entry = other.entry
        } else {
            self.entry = .app(AppItem(id: "", bundleIdentifier: nil, path: "", displayName: "", bundleName: ""))
        }
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @MainActor
    func updateEntry(_ newEntry: LaunchpadEntry, iconCache: IconCache) {
        self.entry = newEntry
        configureVisuals(using: iconCache)
        if renderedLabelWidth > 0 {
            let scale = max(1.0, contentsScale)
            rerenderLabelTexture(text: newEntry.displayName, width: renderedLabelWidth, height: 24.0, scale: scale)
        }
        if newEntry.isFolder {
            layoutFolderMiniIcons()
        }
    }

    @MainActor
    func refreshIcons(using iconCache: IconCache) {
        configureVisuals(using: iconCache)
    }

    @MainActor
    private func configureVisuals(using iconCache: IconCache) {
        switch entry {
        case .app(let item):
            iconLayer.isHidden = false
            folderBackdropLayer.isHidden = true
            iconLayer.contents = iconCache.icon(for: item)
        case .folder(let folder):
            iconLayer.isHidden = true
            folderBackdropLayer.isHidden = usesExternalFolderGlass
            if !usesExternalFolderGlass {
                for i in 0..<9 {
                    if i < folder.apps.count {
                        folderMiniIconLayers[i].isHidden = false
                        folderMiniIconLayers[i].contents = iconCache.icon(for: folder.apps[i])
                    } else {
                        folderMiniIconLayers[i].isHidden = true
                        folderMiniIconLayers[i].contents = nil
                    }
                }
            }
        }
    }

    @MainActor
    func updateAppearance(_ appearance: NSAppearance, isClassicStyle: Bool? = nil) {
        currentAppearance = appearance
        if let isClassicStyle {
            self.isClassicStyle = isClassicStyle
        }
        applySemanticColors()
        if renderedLabelWidth > 0 {
            let scale = max(1.0, contentsScale)
            rerenderLabelTexture(text: entry.displayName, width: renderedLabelWidth, height: 24.0, scale: scale)
        }
    }

    @MainActor
    private func applySemanticColors() {
        if isClassicStyle {
            // Classic macOS 15 Sequoia translucent frosted palette
            selectionLayer.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            selectionLayer.borderColor = NSColor.white.withAlphaComponent(0.34).cgColor

            mergeRingLayer.backgroundColor = NSColor(calibratedWhite: 0.95, alpha: 0.28).cgColor
            mergeRingLayer.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor

            folderBackdropLayer.colors = [
                NSColor(calibratedWhite: 0.96, alpha: 0.28).cgColor,
                NSColor(calibratedWhite: 0.84, alpha: 0.17).cgColor
            ]
            folderBackdropLayer.borderColor = NSColor.white.withAlphaComponent(0.38).cgColor
            return
        }

        let appearance = currentAppearance ?? NSApp.effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            selectionLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            selectionLayer.borderColor = NSColor.labelColor.withAlphaComponent(0.24).cgColor

            mergeRingLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            mergeRingLayer.borderColor = NSColor.labelColor.withAlphaComponent(0.38).cgColor

            folderBackdropLayer.colors = [
                NSColor.labelColor.withAlphaComponent(0.12).cgColor,
                NSColor.labelColor.withAlphaComponent(0.06).cgColor
            ]
            folderBackdropLayer.borderColor = NSColor.separatorColor.cgColor
        }
    }

    @MainActor
    func updateBackingScale(_ scale: CGFloat) {
        contentsScale = scale
        iconLayer.contentsScale = scale
        unselectedRingLayer.contentsScale = scale
        unselectedRingLayer.contents = Self.cachedUnselectedRingImage(scale: scale)
        checkBadgeLayer.contentsScale = scale
        checkBadgeLayer.contents = Self.cachedSelectionBadgeImage(scale: scale)
        labelLayer.contentsScale = scale
        for mini in folderMiniIconLayers {
            mini.contentsScale = scale
        }
        if renderedLabelWidth > 0 && renderedLabelScale != scale {
            rerenderLabelTexture(text: entry.displayName, width: renderedLabelWidth, height: 24.0, scale: scale)
        }
    }

    @MainActor
    func layoutTile(cellSize: CGSize, iconSize: CGFloat) {
        let alignedCellWidth = floor(cellSize.width)
        let alignedCellHeight = floor(cellSize.height)
        let alignedIconSize = floor(iconSize)
        currentIconSize = alignedIconSize

        bounds = CGRect(x: 0, y: 0, width: alignedCellWidth, height: alignedCellHeight)

        let labelHeight: CGFloat = 24.0
        let iconLabelGap: CGFloat = floor(max(4.0, alignedIconSize * 0.065))
        let totalContentHeight = alignedIconSize + iconLabelGap + labelHeight

        // Standard macOS coordinates (Y increases upwards) with exact integer point alignment
        let bottomY = floor((alignedCellHeight - totalContentHeight) * 0.5)
        let labelWidth = floor(alignedCellWidth * 0.92)
        let labelX = floor((alignedCellWidth - labelWidth) * 0.5)

        let iconX = floor((alignedCellWidth - alignedIconSize) * 0.5)
        let iconY = bottomY + labelHeight + iconLabelGap

        iconLayer.frame = CGRect(x: iconX, y: iconY, width: alignedIconSize, height: alignedIconSize)

        let badgeSize = floor(max(18.0, min(22.0, alignedIconSize * 0.25)))
        let badgeInset = floor(alignedIconSize * 0.04)
        let badgeRect = CGRect(
            x: alignedIconSize - badgeSize - badgeInset,
            y: alignedIconSize - badgeSize - badgeInset,
            width: badgeSize,
            height: badgeSize
        )
        unselectedRingLayer.frame = badgeRect
        checkBadgeLayer.frame = badgeRect

        // Folder squircle matches native Big Sur / Sequoia icon optical body (~84.4% of full 256px canvas)
        let folderInset = floor(alignedIconSize * 0.078)
        let folderSize = alignedIconSize - folderInset * 2
        folderBackdropLayer.frame = CGRect(
            x: iconX + folderInset,
            y: iconY + folderInset,
            width: folderSize,
            height: folderSize
        )
        folderBackdropLayer.cornerRadius = floor(folderSize * 0.225)
        layoutFolderMiniIcons()

        // Merge preview ring surrounds the icon optical body cleanly
        let ringPad = floor(alignedIconSize * 0.04)
        mergeRingLayer.frame = folderBackdropLayer.frame.insetBy(dx: -ringPad, dy: -ringPad)
        mergeRingLayer.cornerRadius = floor(mergeRingLayer.bounds.width * 0.24)

        labelLayer.frame = CGRect(x: labelX, y: bottomY, width: labelWidth, height: labelHeight)

        let scale = max(1.0, contentsScale)
        let activeAppearanceName = (currentAppearance ?? NSApp.effectiveAppearance).name
        if abs(renderedLabelWidth - labelWidth) > 0.5
            || renderedLabelScale != scale
            || renderedLabelText != entry.displayName
            || renderedAppearanceName != activeAppearanceName
            || renderedClassicStyle != isClassicStyle
            || labelLayer.contents == nil {
            rerenderLabelTexture(text: entry.displayName, width: labelWidth, height: labelHeight, scale: scale)
        }

        let highlightPadX: CGFloat = 12.0
        let highlightPadY: CGFloat = 8.0
        selectionLayer.frame = CGRect(
            x: floor(max(2, iconX - highlightPadX)),
            y: floor(max(2, iconY - highlightPadY)),
            width: floor(min(alignedCellWidth - 4, alignedIconSize + highlightPadX * 2)),
            height: floor(min(alignedCellHeight - 4, alignedIconSize + highlightPadY * 2))
        )
        selectionLayer.cornerRadius = floor(alignedIconSize * 0.24)
    }

    private func layoutFolderMiniIcons() {
        let box = folderBackdropLayer.bounds
        guard box.width > 10 else { return }
        let padding = floor(box.width * 0.11)
        let gap = floor(box.width * 0.04)
        let miniSize = floor((box.width - padding * 2 - gap * 2) / 3.0)
        let gridSpan = miniSize * 3 + gap * 2
        let startX = floor((box.width - gridSpan) * 0.5)
        let topY = floor(box.height - (box.height - gridSpan) * 0.5)

        for i in 0..<9 {
            let col = i % 3
            let row = i / 3
            let x = startX + CGFloat(col) * (miniSize + gap)
            let y = topY - CGFloat(row + 1) * miniSize - CGFloat(row) * gap
            folderMiniIconLayers[i].frame = CGRect(x: x, y: y, width: miniSize, height: miniSize)
        }
    }

    func setHighlighted(_ highlighted: Bool) {
        selectionLayer.isHidden = !highlighted
    }

    /// Shows or hides the delicate hollow circular placeholder on unselected icons during Batch Selection Mode.
    @MainActor
    func setBatchModeActive(_ active: Bool) {
        guard !entry.isFolder else { return }
        isBatchModeActive = active
        unselectedRingLayer.isHidden = !(active && !isMultiSelected)
    }

    /// Toggles multi-select state on an app icon with spring micro-scale bounce,
    /// gentle ±1.5° random-phase wiggle (`CAKeyframeAnimation`), and a clean checkmark badge.
    @MainActor
    func setMultiSelected(_ selected: Bool, animated: Bool) {
        guard !entry.isFolder else { return }

        if isMultiSelected == selected {
            unselectedRingLayer.isHidden = !(isBatchModeActive && !selected)
            if selected && iconLayer.animation(forKey: "multiSelectWiggle") == nil {
                startWiggleAnimation()
            }
            return
        }

        isMultiSelected = selected
        checkBadgeLayer.isHidden = !selected
        unselectedRingLayer.isHidden = !(isBatchModeActive && !selected)

        if animated {
            let bounce = CASpringAnimation(keyPath: "transform.scale")
            bounce.fromValue = selected ? 0.87 : 1.07
            bounce.toValue = 1.0
            bounce.stiffness = 440.0
            bounce.damping = 24.0
            bounce.mass = 1.0
            bounce.duration = bounce.settlingDuration
            iconLayer.add(bounce, forKey: "multiSelectBounce")

            if selected {
                let badgePop = CASpringAnimation(keyPath: "transform.scale")
                badgePop.fromValue = 0.45
                badgePop.toValue = 1.0
                badgePop.stiffness = 460.0
                badgePop.damping = 22.0
                badgePop.duration = badgePop.settlingDuration
                checkBadgeLayer.add(badgePop, forKey: "badgePop")
            }
        }

        if selected {
            startWiggleAnimation()
        } else {
            iconLayer.removeAnimation(forKey: "multiSelectWiggle")
        }
    }

    /// Immediately removes all multi-select wiggle/bounce animations and hides both badge and hollow placeholder.
    @MainActor
    func stopMultiSelectAnimation() {
        isBatchModeActive = false
        isMultiSelected = false
        unselectedRingLayer.isHidden = true
        checkBadgeLayer.isHidden = true
        checkBadgeLayer.removeAllAnimations()
        iconLayer.removeAnimation(forKey: "multiSelectWiggle")
        iconLayer.removeAnimation(forKey: "multiSelectBounce")
    }

    private func startWiggleAnimation() {
        let angle = CGFloat(1.5 * .pi / 180.0)
        let wiggle = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        wiggle.values = [-angle, angle, -angle]
        wiggle.keyTimes = [0.0, 0.5, 1.0]
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        wiggle.timingFunctions = [ease, ease]
        let cycleDuration = Double.random(in: 0.27...0.31)
        wiggle.duration = cycleDuration
        wiggle.timeOffset = Double.random(in: 0.0..<cycleDuration)
        wiggle.repeatCount = .infinity
        wiggle.isRemovedOnCompletion = false
        iconLayer.add(wiggle, forKey: "multiSelectWiggle")
    }

    @MainActor
    private static var badgeImageCache: [Int: CGImage] = [:]
    @MainActor
    private static var unselectedRingCache: [Int: CGImage] = [:]

    @MainActor
    private static func cachedUnselectedRingImage(scale: CGFloat) -> CGImage? {
        let key = max(1, Int(round(scale * 10)))
        if let cached = unselectedRingCache[key] {
            return cached
        }

        let pointSize: CGFloat = 22.0
        let px = max(22, Int(ceil(pointSize * max(1.0, scale))))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: px,
            height: px,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.scaleBy(x: CGFloat(px) / pointSize, y: CGFloat(px) / pointSize)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let circleRect = CGRect(x: 2.0, y: 2.0, width: pointSize - 4.0, height: pointSize - 4.0)
        // Subtle dark translucent fill + crisp white hollow ring so it reads cleanly on both light & dark icons
        ctx.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.22))
        ctx.fillEllipse(in: circleRect)

        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.80))
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: circleRect)

        guard let img = ctx.makeImage() else { return nil }
        unselectedRingCache[key] = img
        return img
    }

    @MainActor
    private static func cachedSelectionBadgeImage(scale: CGFloat) -> CGImage? {
        let key = max(1, Int(round(scale * 10)))
        if let cached = badgeImageCache[key] {
            return cached
        }

        let pointSize: CGFloat = 22.0
        let px = max(22, Int(ceil(pointSize * max(1.0, scale))))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: px,
            height: px,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.scaleBy(x: CGFloat(px) / pointSize, y: CGFloat(px) / pointSize)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let circleRect = CGRect(x: 1.5, y: 1.5, width: pointSize - 3.0, height: pointSize - 3.0)

        // Crisp Apple blue circle + clean white outer ring
        ctx.setFillColor(CGColor(red: 0.0, green: 0.478, blue: 1.0, alpha: 1.0))
        ctx.fillEllipse(in: circleRect)

        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: circleRect)

        // Crisp centered white checkmark (Y-up coordinates)
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        ctx.setLineWidth(2.1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 6.6, y: 11.1))
        ctx.addLine(to: CGPoint(x: 9.7, y: 8.0))
        ctx.addLine(to: CGPoint(x: 15.6, y: 14.1))
        ctx.strokePath()

        guard let img = ctx.makeImage() else { return nil }
        badgeImageCache[key] = img
        return img
    }

    func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed

        let targetLayer = entry.isFolder ? folderBackdropLayer : iconLayer
        CATransaction.begin()
        CATransaction.setAnimationDuration(pressed ? 0.08 : 0.16)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        targetLayer.transform = pressed
            ? CATransform3DMakeScale(0.91, 0.91, 1.0)
            : CATransform3DIdentity
        targetLayer.opacity = pressed ? 0.78 : 1.0
        CATransaction.commit()
    }

    /// Shows or hides the macOS 15 frosted glass folder-merge highlight ring when hovering an app over this tile.
    func setMergeTargetHighlighted(_ highlighted: Bool) {
        guard isMergeHighlighted != highlighted else { return }
        isMergeHighlighted = highlighted

        if highlighted {
            mergeRingLayer.isHidden = false
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(0.84, 0.84, 1.0))
            spring.toValue = NSValue(caTransform3D: CATransform3DMakeScale(1.08, 1.08, 1.0))
            spring.stiffness = 340
            spring.damping = 24
            spring.duration = spring.settlingDuration
            mergeRingLayer.transform = CATransform3DMakeScale(1.08, 1.08, 1.0)
            mergeRingLayer.add(spring, forKey: "mergeRingScale")

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = mergeRingLayer.presentation()?.opacity ?? 0.0
            fade.toValue = 1.0
            fade.duration = 0.14
            mergeRingLayer.opacity = 1.0
            mergeRingLayer.add(fade, forKey: "mergeRingOpacity")

            if entry.isFolder {
                let folderScale = CASpringAnimation(keyPath: "transform")
                folderScale.fromValue = NSValue(caTransform3D: folderBackdropLayer.presentation()?.transform ?? CATransform3DIdentity)
                folderScale.toValue = NSValue(caTransform3D: CATransform3DMakeScale(1.08, 1.08, 1.0))
                folderScale.stiffness = 320
                folderScale.damping = 24
                folderScale.duration = folderScale.settlingDuration
                folderBackdropLayer.transform = CATransform3DMakeScale(1.08, 1.08, 1.0)
                folderBackdropLayer.add(folderScale, forKey: "folderMergeScale")
            }
        } else {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = mergeRingLayer.presentation()?.opacity ?? mergeRingLayer.opacity
            fade.toValue = 0.0
            fade.duration = 0.14
            mergeRingLayer.opacity = 0.0
            mergeRingLayer.transform = CATransform3DIdentity
            mergeRingLayer.add(fade, forKey: "mergeRingOpacity")

            if entry.isFolder {
                let folderScale = CABasicAnimation(keyPath: "transform")
                folderScale.fromValue = NSValue(caTransform3D: folderBackdropLayer.presentation()?.transform ?? folderBackdropLayer.transform)
                folderScale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                folderScale.duration = 0.14
                folderBackdropLayer.transform = CATransform3DIdentity
                folderBackdropLayer.add(folderScale, forKey: "folderMergeScale")
            }
        }
    }

    /// Animates this tile smoothly to a new grid position with a macOS Launchpad spring displacement curve.
    func animatePosition(to newPosition: CGPoint) {
        let currentPos = presentation()?.position ?? position
        if hypot(currentPos.x - newPosition.x, currentPos.y - newPosition.y) < 0.5 {
            position = newPosition
            return
        }

        let spring = CASpringAnimation(keyPath: "position")
        spring.fromValue = NSValue(point: currentPos)
        spring.toValue = NSValue(point: newPosition)
        spring.stiffness = 240.0
        spring.damping = 28.0
        spring.mass = 1.0
        spring.duration = spring.settlingDuration
        position = newPosition
        add(spring, forKey: "slotReorderSpring")
    }

    /// Hit-test within the interactive icon + label footprint (leaving surrounding margin as clickable empty space).
    func hitTestInteractiveArea(pointInTile: CGPoint) -> Bool {
        let iconHit = iconLayer.frame.insetBy(dx: -8, dy: -6)
        let labelHit = labelLayer.frame.insetBy(dx: -4, dy: -4)
        return iconHit.contains(pointInTile) || labelHit.contains(pointInTile)
    }

    /// Generous merge zone covering the visible icon body so dragging an app onto another app/folder
    /// reliably triggers folder creation without the target icon fleeing away.
    func isPointInMergeZone(pointInTile: CGPoint) -> Bool {
        let targetRect = entry.isFolder ? folderBackdropLayer.frame : iconLayer.frame.insetBy(dx: 4, dy: 4)
        return targetRect.contains(pointInTile)
    }

    /// Creates a crisp visual snapshot layer for floating drag-and-drop above the grid.
    @MainActor
    func makeFloatingDragClone(iconCache: IconCache) -> AppIconLayer {
        let clone = AppIconLayer(
            entry: entry,
            iconCache: iconCache,
            backingScale: max(1.0, contentsScale),
            appearance: currentAppearance,
            isClassicStyle: isClassicStyle
        )
        clone.layoutTile(cellSize: bounds.size, iconSize: currentIconSize)
        clone.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        return clone
    }

    @MainActor
    private func rerenderLabelTexture(text: String, width: CGFloat, height: CGFloat, scale: CGFloat) {
        let appearance = currentAppearance ?? NSApp.effectiveAppearance
        renderedLabelText = text
        renderedLabelWidth = width
        renderedLabelScale = scale
        renderedAppearanceName = appearance.name
        renderedClassicStyle = isClassicStyle

        let pxWidth = max(2, Int(ceil(width * scale)))
        let pxHeight = max(2, Int(ceil(height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: pxWidth,
            height: pxHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(false)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        if isClassicStyle {
            // Classic macOS 15 Sequoia crisp white label + soft dark shadow
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.72)
            shadow.shadowBlurRadius = 2.6
            shadow.shadowOffset = NSSize(width: 0, height: -1.0)

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.96),
                .paragraphStyle: paragraph,
                .shadow: shadow
            ]
            let attrString = NSAttributedString(string: text, attributes: attrs)
            let drawRect = CGRect(x: 3, y: 3, width: max(1, width - 6), height: max(1, height - 5))

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            attrString.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            NSGraphicsContext.restoreGraphicsState()
        } else {
            // Pure macOS 26/27 Liquid Glass semantic NSColor.labelColor with NO drop shadow
            appearance.performAsCurrentDrawingAppearance {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: paragraph
                ]

                let attrString = NSAttributedString(string: text, attributes: attrs)
                let drawRect = CGRect(x: 2, y: 3, width: max(1, width - 4), height: max(1, height - 5))

                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                attrString.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        labelLayer.contents = ctx.makeImage()
        labelLayer.contentsScale = scale
    }
}
