import AppKit
import CoreGraphics
import QuartzCore

/// Pass-through `NSGlassEffectContainerView` that groups all folder `NSGlassEffectView` tiles
/// into a single GPU glass rendering pass (`spacing = 0`) while letting all pointer & scroll
/// events pass directly to `LaunchpadGridView` beneath it.
@MainActor
final class PassthroughGlassContainerView: NSGlassEffectContainerView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // spacing = 0 enables single-pass batch processing across all folder glass views
        // without causing unwanted liquid merging distortion between neighboring folders.
        self.spacing = 0
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Transparent pass-through canvas placed in `PassthroughGlassContainerView.contentView`.
@MainActor
final class PassthroughGlassCanvasView: NSView {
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

/// Native macOS 26/27 Liquid Glass folder tile (`NSGlassEffectView`) whose 3x3 miniature app icons
/// live strictly inside `contentView`. Grouped inside a shared `NSGlassEffectContainerView`.
@MainActor
final class FolderGlassTileView: NSGlassEffectView {
    private let miniGridContentView = NSView()
    private var miniIconLayers: [CALayer] = []
    private var isPressedState = false
    private var isMergeState = false

    private static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull()
    ]

    init(folder: FolderItem, iconCache: IconCache, backingScale: CGFloat) {
        super.init(frame: .zero)
        setupGlass(backingScale: backingScale)
        update(folder: folder, iconCache: iconCache)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupGlass(backingScale: CGFloat) {
        wantsLayer = true
        // Pure native Liquid Glass folder card — no tintColor so macOS 26/27 light/dark & transparency settings apply naturally
        self.style = .regular
        self.tintColor = nil
        if #available(macOS 27.0, *) {
            self.effectIsInteractive = true
        }

        miniGridContentView.wantsLayer = true
        miniGridContentView.autoresizingMask = [.width, .height]
        miniGridContentView.layer?.actions = Self.disabledActions
        miniGridContentView.layer?.masksToBounds = true
        self.contentView = miniGridContentView

        for _ in 0..<9 {
            let mini = CALayer()
            mini.actions = Self.disabledActions
            mini.contentsGravity = .resizeAspect
            mini.contentsScale = backingScale
            mini.minificationFilter = .trilinear
            mini.magnificationFilter = .trilinear
            miniGridContentView.layer?.addSublayer(mini)
            miniIconLayers.append(mini)
        }
    }

    func update(folder: FolderItem, iconCache: IconCache) {
        for i in 0..<9 {
            if i < folder.apps.count {
                miniIconLayers[i].isHidden = false
                miniIconLayers[i].contents = iconCache.icon(for: folder.apps[i])
            } else {
                miniIconLayers[i].isHidden = true
                miniIconLayers[i].contents = nil
            }
        }
        layoutMiniIcons(in: bounds)
    }

    func updateBackingScale(_ scale: CGFloat) {
        for mini in miniIconLayers {
            mini.contentsScale = scale
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.tintColor = nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutMiniIcons(in: CGRect(origin: .zero, size: newSize))
    }

    override func layout() {
        super.layout()
        layoutMiniIcons(in: bounds)
    }

    func layoutMiniIcons(in box: CGRect) {
        guard box.width > 10, box.height > 10 else { return }

        let radius = floor(box.width * 0.225)
        cornerRadius = radius
        if miniGridContentView.frame != box {
            miniGridContentView.frame = box
        }
        miniGridContentView.layer?.cornerRadius = radius

        let padding = floor(box.width * 0.115)
        let gap = floor(box.width * 0.042)
        let miniSize = floor((box.width - padding * 2 - gap * 2) / 3.0)
        let gridSpan = miniSize * 3 + gap * 2
        let startX = floor((box.width - gridSpan) * 0.5)
        let topY = floor(box.height - (box.height - gridSpan) * 0.5)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<9 {
            let col = i % 3
            let row = i / 3
            let x = startX + CGFloat(col) * (miniSize + gap)
            let y = topY - CGFloat(row + 1) * miniSize - CGFloat(row) * gap
            miniIconLayers[i].frame = CGRect(x: x, y: y, width: miniSize, height: miniSize)
        }
        CATransaction.commit()
    }

    func setPressed(_ pressed: Bool) {
        guard isPressedState != pressed else { return }
        isPressedState = pressed
        applyInteractionScale()
    }

    func setMergeHighlighted(_ highlighted: Bool) {
        guard isMergeState != highlighted else { return }
        isMergeState = highlighted
        applyInteractionScale()
    }

    private func applyInteractionScale() {
        guard let layer = self.layer else { return }
        let targetScale: CGFloat
        if isMergeState {
            targetScale = 1.09
        } else if isPressedState {
            targetScale = 0.91
        } else {
            targetScale = 1.0
        }

        // Scale cleanly around the center of the folder glass box
        let cx = bounds.midX
        let cy = bounds.midY
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, cx, cy, 0)
        transform = CATransform3DScale(transform, targetScale, targetScale, 1.0)
        transform = CATransform3DTranslate(transform, -cx, -cy, 0)

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: layer.presentation()?.transform ?? layer.transform)
        spring.toValue = NSValue(caTransform3D: transform)
        spring.stiffness = 340
        spring.damping = 26
        spring.duration = spring.settlingDuration
        layer.transform = transform
        layer.add(spring, forKey: "folderGlassScale")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
