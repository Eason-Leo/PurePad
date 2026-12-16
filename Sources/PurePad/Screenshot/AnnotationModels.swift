import AppKit
import CoreGraphics
import CoreImage
import Foundation

enum AnnotationTool: String, CaseIterable, Sendable {
    case rectangle
    case ellipse
    case arrow
    case freehand
    case mosaic
    case text

    var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .freehand: return "pencil.tip"
        case .mosaic: return "checkerboard.rectangle"
        case .text: return "character"
        }
    }

    @MainActor
    func makeToolbarIconImage() -> NSImage? {
        switch self {
        case .mosaic:
            return Self.makeClassicMosaicIcon()
        case .text:
            return Self.makeUppercaseAIcon()
        default:
            return NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14.0, weight: .medium))
        }
    }

    /// Classic 4x4 alternating checkerboard mosaic template icon (instantly recognizable in Light & Dark Mode).
    @MainActor
    private static func makeClassicMosaicIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { rect in
            let insetRect = rect.insetBy(dx: 1.0, dy: 1.0)
            let clipPath = NSBezierPath(roundedRect: insetRect, xRadius: 2.5, yRadius: 2.5)
            NSGraphicsContext.saveGraphicsState()
            clipPath.addClip()

            let cols = 4
            let rows = 4
            let cellW = insetRect.width / CGFloat(cols)
            let cellH = insetRect.height / CGFloat(rows)
            NSColor.black.setFill()
            for r in 0..<rows {
                for c in 0..<cols where (r + c) % 2 == 0 {
                    let cell = CGRect(
                        x: insetRect.minX + CGFloat(c) * cellW,
                        y: insetRect.minY + CGFloat(r) * cellH,
                        width: cellW + 0.15,
                        height: cellH + 0.15
                    )
                    cell.fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()

            // Crisp outer border so light cells still form a clean square silhouette
            NSColor.black.setStroke()
            clipPath.lineWidth = 1.15
            clipPath.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    /// Crisp uppercase "A" template icon for the Text annotation tool.
    @MainActor
    private static func makeUppercaseAIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { rect in
            let font = NSFont.systemFont(ofSize: 14.5, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.black
            ]
            let str = "A" as NSString
            let textSize = str.size(withAttributes: attrs)
            let drawOrigin = NSPoint(
                x: (rect.width - textSize.width) * 0.5,
                y: (rect.height - textSize.height) * 0.5 - 0.5
            )
            str.draw(at: drawOrigin, withAttributes: attrs)
            return true
        }
        img.isTemplate = true
        return img
    }

    var tooltip: String {
        switch self {
        case .rectangle: return "画方框（按住 Shift 绘制正方形）"
        case .ellipse: return "画圈（按住 Shift 绘制正圆）"
        case .arrow: return "打箭头"
        case .freehand: return "自由绘画"
        case .mosaic: return "打码（像素马赛克）"
        case .text: return "写字"
        }
    }

    var usesColor: Bool {
        self != .mosaic
    }
}

enum AnnotationColor: Int, CaseIterable, Sendable {
    case red
    case yellow
    case green
    case blue
    case white
    case black

    var nsColor: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1.0)
        case .yellow: return NSColor(srgbRed: 1.0, green: 0.80, blue: 0.0, alpha: 1.0)
        case .green: return NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1.0)
        case .blue: return NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
        case .white: return NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .black: return NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
        }
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }

    var accessibilityName: String {
        switch self {
        case .red: return "红色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .white: return "白色"
        case .black: return "黑色"
        }
    }
}

enum AnnotationSizeTier: Int, CaseIterable, Sendable {
    case small = 0
    case medium = 1
    case large = 2

    var strokeWidth: CGFloat {
        switch self {
        case .small: return 2.5
        case .medium: return 4.5
        case .large: return 7.5
        }
    }

    var mosaicBrushWidth: CGFloat {
        switch self {
        case .small: return 16.0
        case .medium: return 26.0
        case .large: return 40.0
        }
    }

    /// Pixellation block size in logical points (multiplied by display backing scale for CIPixellate).
    var mosaicBlockPoints: CGFloat {
        switch self {
        case .small: return 6.0
        case .medium: return 11.0
        case .large: return 18.0
        }
    }

    var textFontSize: CGFloat {
        switch self {
        case .small: return 16.0
        case .medium: return 22.0
        case .large: return 30.0
        }
    }

    var displayLabel: String {
        switch self {
        case .small: return "细"
        case .medium: return "中"
        case .large: return "粗"
        }
    }
}

/// Immutable value representing a single committed or in-progress annotation in overlay view point space.
struct AnnotationItem: Equatable, Sendable {
    let id: UUID
    var tool: AnnotationTool
    var color: AnnotationColor
    var sizeTier: AnnotationSizeTier

    // Geometry in overlay view points (bottom-left origin)
    var startPoint: CGPoint
    var endPoint: CGPoint
    var points: [CGPoint]
    var text: String

    init(
        id: UUID = UUID(),
        tool: AnnotationTool,
        color: AnnotationColor,
        sizeTier: AnnotationSizeTier,
        startPoint: CGPoint = .zero,
        endPoint: CGPoint = .zero,
        points: [CGPoint] = [],
        text: String = ""
    ) {
        self.id = id
        self.tool = tool
        self.color = color
        self.sizeTier = sizeTier
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.points = points
        self.text = text
    }

    func translated(by dx: CGFloat, dy: CGFloat) -> AnnotationItem {
        var copy = self
        copy.startPoint = CGPoint(x: startPoint.x + dx, y: startPoint.y + dy)
        copy.endPoint = CGPoint(x: endPoint.x + dx, y: endPoint.y + dy)
        copy.points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        return copy
    }

    var normalizedRect: CGRect {
        CGRect(
            x: min(startPoint.x, endPoint.x),
            y: min(startPoint.y, endPoint.y),
            width: abs(endPoint.x - startPoint.x),
            height: abs(endPoint.y - startPoint.y)
        )
    }

    func textBoundingRect(maxWidth: CGFloat = 600) -> CGRect {
        let font = NSFont.systemFont(ofSize: sizeTier.textFontSize, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph
        ]
        let nsStr = text as NSString
        let measured = nsStr.boundingRect(
            with: NSSize(width: maxWidth, height: 2000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        let w = ceil(max(24, measured.width + 8))
        let h = ceil(max(font.pointSize * 1.35, measured.height + 6))
        // `startPoint` stores top-left visual anchor of the text block in bottom-left coordinates
        return CGRect(x: startPoint.x, y: startPoint.y - h, width: w, height: h)
    }
}

/// Lazily caches full-display pixelated `CGImage` layers per mosaic grain tier for real-time 120Hz brushing.
@MainActor
final class MosaicImageCache {
    private let baseImage: CGImage
    private let scale: CGFloat
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var cache: [AnnotationSizeTier: CGImage] = [:]

    init(baseImage: CGImage, scale: CGFloat) {
        self.baseImage = baseImage
        self.scale = max(1.0, scale)
    }

    func pixelatedImage(for tier: AnnotationSizeTier) -> CGImage {
        if let cached = cache[tier] {
            return cached
        }
        let ciInput = CIImage(cgImage: baseImage)
        let extent = ciInput.extent
        let blockPixels = max(4.0, tier.mosaicBlockPoints * scale)

        guard let filter = CIFilter(name: "CIPixellate") else {
            return baseImage
        }
        filter.setValue(ciInput.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(blockPixels, forKey: kCIInputScaleKey)
        filter.setValue(CIVector(x: 0, y: 0), forKey: kCIInputCenterKey)

        if let output = filter.outputImage?.cropped(to: extent),
           let rendered = ciContext.createCGImage(output, from: extent) {
            cache[tier] = rendered
            return rendered
        }
        return baseImage
    }

    func clear() {
        cache.removeAll()
    }
}

/// Unified high-DPI renderer shared by live preview (`NSView.draw`) and final Retina image export.
@MainActor
enum AnnotationRenderer {
    static func draw(
        items: [AnnotationItem],
        in context: CGContext,
        displayBounds: CGRect,
        mosaicCache: MosaicImageCache
    ) {
        for item in items {
            draw(item: item, in: context, displayBounds: displayBounds, mosaicCache: mosaicCache)
        }
    }

    static func draw(
        item: AnnotationItem,
        in context: CGContext,
        displayBounds: CGRect,
        mosaicCache: MosaicImageCache
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        switch item.tool {
        case .rectangle:
            let rect = item.normalizedRect
            guard rect.width >= 1 || rect.height >= 1 else { return }
            context.setStrokeColor(item.color.cgColor)
            context.setLineWidth(item.sizeTier.strokeWidth)
            context.setLineJoin(.round)
            let cornerRadius = min(4.0, min(rect.width, rect.height) * 0.15)
            let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            context.addPath(path)
            context.strokePath()

        case .ellipse:
            let rect = item.normalizedRect
            guard rect.width >= 1 || rect.height >= 1 else { return }
            context.setStrokeColor(item.color.cgColor)
            context.setLineWidth(item.sizeTier.strokeWidth)
            context.strokeEllipse(in: rect)

        case .arrow:
            drawArrow(
                from: item.startPoint,
                to: item.endPoint,
                color: item.color.cgColor,
                lineWidth: item.sizeTier.strokeWidth,
                in: context
            )

        case .freehand:
            guard !item.points.isEmpty else { return }
            let path = makeSmoothPath(from: item.points)
            context.setStrokeColor(item.color.cgColor)
            context.setLineWidth(item.sizeTier.strokeWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(path)
            context.strokePath()

        case .mosaic:
            guard !item.points.isEmpty else { return }
            let brushPath = makeSmoothPath(from: item.points)
            let stroked = brushPath.copy(
                strokingWithWidth: item.sizeTier.mosaicBrushWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 2.0
            )
            context.addPath(stroked)
            context.clip()
            context.interpolationQuality = .none
            let pixelated = mosaicCache.pixelatedImage(for: item.sizeTier)
            context.draw(pixelated, in: displayBounds)

        case .text:
            guard !item.text.isEmpty else { return }
            drawTextAnnotation(item, in: context)
        }
    }

    private static func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        color: CGColor,
        lineWidth: CGFloat,
        in context: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 2 else { return }

        let angle = atan2(dy, dx)
        let headLength = min(length * 0.55, max(14.0, lineWidth * 4.4))
        let headWidth = headLength * 0.78

        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * (headLength * 0.72),
            y: end.y - sin(angle) * (headLength * 0.72)
        )

        // Tapered / clean shaft
        context.setStrokeColor(color)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        // Crisp filled arrowhead
        let leftWing = CGPoint(
            x: end.x - headLength * cos(angle) + (headWidth * 0.5) * sin(angle),
            y: end.y - headLength * sin(angle) - (headWidth * 0.5) * cos(angle)
        )
        let rightWing = CGPoint(
            x: end.x - headLength * cos(angle) - (headWidth * 0.5) * sin(angle),
            y: end.y - headLength * sin(angle) + (headWidth * 0.5) * cos(angle)
        )
        let notch = CGPoint(
            x: end.x - headLength * 0.78 * cos(angle),
            y: end.y - headLength * 0.78 * sin(angle)
        )

        context.setFillColor(color)
        context.beginPath()
        context.move(to: end)
        context.addLine(to: leftWing)
        context.addLine(to: notch)
        context.addLine(to: rightWing)
        context.closePath()
        context.fillPath()
    }

    private static func makeSmoothPath(from points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        if points.count == 1 {
            path.move(to: first)
            path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y + 0.1))
            return path
        }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private static func drawTextAnnotation(_ item: AnnotationItem, in context: CGContext) {
        let font = NSFont.systemFont(ofSize: item.sizeTier.textFontSize, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 2.5
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = (item.color == .black)
            ? NSColor.white.withAlphaComponent(0.35)
            : NSColor.black.withAlphaComponent(0.45)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: item.color.nsColor,
            .shadow: shadow,
            .paragraphStyle: paragraph
        ]

        let rect = item.textBoundingRect()
        let prevContext = NSGraphicsContext.current
        let nsCtx = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.current = nsCtx
        (item.text as NSString).draw(
            with: CGRect(x: rect.minX + 4, y: rect.minY + 3, width: rect.width - 8, height: rect.height - 6),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        NSGraphicsContext.current = prevContext
    }

    /// Extracts the unannotated Retina cropped base image for a selection rect
    /// (stored inside PinnedImageWindow so in-place re-editing preserves full Undo & original mosaic pixels).
    static func cropBaseImage(
        baseImage: CGImage,
        displayBounds: CGRect,
        selectionRect: CGRect,
        scale: CGFloat
    ) -> CGImage? {
        let safeScale = max(1.0, scale)
        let pixelW = max(1, Int(round(selectionRect.width * safeScale)))
        let pixelH = max(1, Int(round(selectionRect.height * safeScale)))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.scaleBy(x: safeScale, y: safeScale)
        ctx.translateBy(x: -selectionRect.minX, y: -selectionRect.minY)
        ctx.draw(baseImage, in: displayBounds)
        return ctx.makeImage()
    }

    /// Composites the selected region + all annotations into a sharp native Retina `CGImage`.
    static func renderCompositeImage(
        baseImage: CGImage,
        displayBounds: CGRect,
        selectionRect: CGRect,
        scale: CGFloat,
        annotations: [AnnotationItem],
        mosaicCache: MosaicImageCache
    ) -> CGImage? {
        let safeScale = max(1.0, scale)
        let pixelW = max(1, Int(round(selectionRect.width * safeScale)))
        let pixelH = max(1, Int(round(selectionRect.height * safeScale)))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.scaleBy(x: safeScale, y: safeScale)
        ctx.translateBy(x: -selectionRect.minX, y: -selectionRect.minY)

        // 1. Original frozen screen pixels
        ctx.draw(baseImage, in: displayBounds)

        // 2. Clip annotations cleanly to selection bounds & render
        ctx.clip(to: selectionRect)
        draw(items: annotations, in: ctx, displayBounds: displayBounds, mosaicCache: mosaicCache)

        return ctx.makeImage()
    }
}
