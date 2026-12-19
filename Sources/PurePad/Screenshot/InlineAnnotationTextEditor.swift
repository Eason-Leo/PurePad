import AppKit
import QuartzCore

/// Transparent, Chinese-IME-safe inline text editor shared by both ScreenshotOverlayView and PinnedImageWindow.
/// Positions the first character's insertion beam directly at the user's click point (zero downward line jump)
/// and matches `AnnotationRenderer.drawTextAnnotation` pixel-for-pixel on Enter commit.
/// While typing, the editor does not intercept border drags; once committed, the text annotation can be dragged freely.
@MainActor
final class InlineAnnotationTextEditor: NSView, NSTextViewDelegate {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onFrameDidChange: ((CGRect) -> Void)?

    private(set) var annotationColor: AnnotationColor
    private(set) var sizeTier: AnnotationSizeTier
    private let constrainBounds: CGRect
    private let displayZoom: CGFloat

    private let textView = IMESafeAnnotationTextView()
    private let borderLayer = CAShapeLayer()

    private let padX: CGFloat = 4.0
    private let padY: CGFloat = 3.0

    var text: String { textView.string }

    /// Exact top-left anchor in logical (unzoomed) annotation coordinates matching `AnnotationRenderer.drawTextAnnotation`.
    var logicalTopLeftAnchor: CGPoint {
        CGPoint(x: frame.minX / displayZoom, y: frame.maxY / displayZoom)
    }

    /// Top-left anchor directly in the parent overlay view's coordinate space (for parent-managed transforms like fullscreen 95% canvas).
    var viewTopLeftAnchor: CGPoint {
        CGPoint(x: frame.minX, y: frame.maxY)
    }

    init(
        clickPoint: CGPoint,
        color: AnnotationColor,
        sizeTier: AnnotationSizeTier,
        constrainBounds: CGRect,
        displayZoom: CGFloat = 1.0
    ) {
        self.annotationColor = color
        self.sizeTier = sizeTier
        self.constrainBounds = constrainBounds
        self.displayZoom = max(0.1, displayZoom)

        let fontSize = sizeTier.textFontSize * self.displayZoom
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let singleLineH = ceil(font.ascender - font.descender + font.leading)
        let initH = ceil(singleLineH + padY * 2)
        let initW = min(max(120.0, constrainBounds.width - 8.0), 220.0)

        // Place first character's left edge directly at `clickPoint.x` and vertical center directly at `clickPoint.y`
        let idealX = clickPoint.x - padX
        let idealY = clickPoint.y - initH * 0.5

        let minX = constrainBounds.minX + 2
        let maxX = max(minX, constrainBounds.maxX - initW - 2)
        let minY = constrainBounds.minY + 2
        let maxY = max(minY, constrainBounds.maxY - initH - 2)

        let clampedX = max(minX, min(idealX, maxX))
        let clampedY = max(minY, min(idealY, maxY))

        super.init(frame: CGRect(x: floor(clampedX), y: floor(clampedY), width: initW, height: initH))
        wantsLayer = true

        // Clean dashed outline — zero top bar pushing text downward
        borderLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.88).cgColor
        borderLayer.lineWidth = 1.0
        borderLayer.lineDashPattern = [4, 3]
        layer?.addSublayer(borderLayer)

        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.delegate = self
        textView.onCommitEnter = { [weak self] in
            self?.onCommit?()
        }
        textView.onCancelEscape = { [weak self] in
            self?.onCancel?()
        }
        addSubview(textView)

        updateStyle(color: color, sizeTier: sizeTier)
        layoutSubcomponents()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func focusTextView() {
        window?.makeFirstResponder(textView)
    }

    func updateStyle(color: AnnotationColor, sizeTier: AnnotationSizeTier) {
        self.annotationColor = color
        self.sizeTier = sizeTier
        let font = NSFont.systemFont(ofSize: sizeTier.textFontSize * displayZoom, weight: .semibold)
        textView.font = font
        textView.textColor = color.nsColor
        textView.insertionPointColor = (color == .black) ? .black : .white
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: color.nsColor
        ]
        resizeToFitText()
    }

    override func layout() {
        super.layout()
        layoutSubcomponents()
    }

    private func layoutSubcomponents() {
        borderLayer.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 4,
            cornerHeight: 4,
            transform: nil
        )
        textView.frame = CGRect(
            x: padX,
            y: padY,
            width: max(16, bounds.width - padX * 2),
            height: max(16, bounds.height - padY * 2)
        )
    }

    func textDidChange(_ notification: Notification) {
        resizeToFitText()
    }

    private func resizeToFitText() {
        let maxW = max(80.0, constrainBounds.maxX - frame.minX - 2)
        let font = NSFont.systemFont(ofSize: sizeTier.textFontSize * displayZoom, weight: .semibold)
        let singleLineH = ceil(font.ascender - font.descender + font.leading)
        let content = textView.string.isEmpty ? " " : textView.string
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: max(40.0, maxW - padX * 2 - 4), height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )

        let minBoxW = min(maxW, 120.0)
        let newW = ceil(max(minBoxW, min(maxW, measured.width + padX * 2 + 16)))
        let newH = ceil(max(singleLineH, measured.height) + padY * 2)

        // Keep top edge pinned so growing to line 2 expands cleanly downward while line 1 stays fixed
        let topY = frame.maxY
        let newY = max(constrainBounds.minY + 2, topY - newH)
        let newFrame = CGRect(x: frame.minX, y: newY, width: newW, height: max(singleLineH + padY * 2, topY - newY))
        if newFrame != frame {
            frame = newFrame
            layoutSubcomponents()
            onFrameDidChange?(newFrame)
        } else {
            layoutSubcomponents()
        }
    }
}

/// Custom NSTextView that commits on Return (only when Chinese IME has no marked composing text!)
/// and inserts newlines on Shift+Return without accidentally finishing the screenshot.
@MainActor
private final class IMESafeAnnotationTextView: NSTextView {
    var onCommitEnter: (() -> Void)?
    var onCancelEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if mods.contains(.shift) {
                insertNewline(nil)
            } else {
                onCommitEnter?()
            }
            return
        }

        if event.keyCode == 53 { // Escape closes only the active text box
            onCancelEscape?()
            return
        }

        super.keyDown(with: event)
    }
}
