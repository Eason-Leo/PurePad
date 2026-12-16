import AppKit
import QuartzCore

/// Minimalist frameless page indicator dots using pure system semantic colors
/// (`NSColor.labelColor` for active page, `NSColor.tertiaryLabelColor` for inactive pages).
@MainActor
final class PageIndicatorView: NSView {
    var onSelectPage: ((Int) -> Void)?

    private var dotLayers: [CALayer] = []
    private var pageCount: Int = 1
    private var currentProgress: CGFloat = 0
    private var isClassicStyle: Bool = false

    private let dotDiameter: CGFloat = 6.5
    private let dotSpacing: CGFloat = 9.5

    private static let noImplicitActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "opacity": NSNull(),
        "backgroundColor": NSNull()
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = Self.noImplicitActions
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(pageCount: Int, progress: CGFloat) {
        let normalizedCount = max(1, pageCount)
        if normalizedCount != self.pageCount || dotLayers.count != normalizedCount {
            self.pageCount = normalizedCount
            rebuildDots()
        }
        self.currentProgress = progress
        isHidden = normalizedCount <= 1
        updateDotColors()
    }

    func setClassicStyle(_ isClassic: Bool) {
        guard isClassicStyle != isClassic else { return }
        isClassicStyle = isClassic
        if isClassic {
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.45
            layer?.shadowRadius = 2.5
            layer?.shadowOffset = CGSize(width: 0, height: -1)
        } else {
            layer?.shadowOpacity = 0
        }
        updateDotColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDotColors()
    }

    override func layout() {
        super.layout()
        layoutDots()
    }

    private func rebuildDots() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for dot in dotLayers {
            dot.removeFromSuperlayer()
        }
        dotLayers.removeAll(keepingCapacity: true)

        guard let root = self.layer else {
            CATransaction.commit()
            return
        }

        for _ in 0..<pageCount {
            let dot = CALayer()
            dot.actions = Self.noImplicitActions
            dot.cornerRadius = dotDiameter * 0.5
            root.addSublayer(dot)
            dotLayers.append(dot)
        }

        layoutDots()
        updateDotColors()
        CATransaction.commit()
    }

    private func layoutDots() {
        guard !dotLayers.isEmpty else { return }
        let totalWidth = CGFloat(dotLayers.count) * dotDiameter + CGFloat(max(0, dotLayers.count - 1)) * dotSpacing
        let startX = floor((bounds.width - totalWidth) * 0.5)
        let centerY = floor((bounds.height - dotDiameter) * 0.5)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, dot) in dotLayers.enumerated() {
            let x = startX + CGFloat(i) * (dotDiameter + dotSpacing)
            dot.frame = CGRect(x: x, y: centerY, width: dotDiameter, height: dotDiameter)
        }
        CATransaction.commit()
    }

    private func updateDotColors() {
        if isClassicStyle {
            let whiteColor = NSColor.white.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, dot) in dotLayers.enumerated() {
                let distance = abs(CGFloat(index) - currentProgress)
                let activeWeight = max(0.0, min(1.0, 1.0 - distance))
                dot.backgroundColor = whiteColor
                dot.opacity = Float(0.32 + 0.64 * activeWeight)
            }
            CATransaction.commit()
            return
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let baseColor = NSColor.labelColor.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, dot) in dotLayers.enumerated() {
                let distance = abs(CGFloat(index) - currentProgress)
                let activeWeight = max(0.0, min(1.0, 1.0 - distance))
                dot.backgroundColor = baseColor
                dot.opacity = Float(0.24 + 0.70 * activeWeight)
            }
            CATransaction.commit()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard pageCount > 1, !dotLayers.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)

        var closestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, dot) in dotLayers.enumerated() {
            let dist = abs(point.x - dot.frame.midX)
            if dist < bestDistance {
                bestDistance = dist
                closestIndex = index
            }
        }
        if bestDistance < 24 {
            onSelectPage?(closestIndex)
        }
    }
}
