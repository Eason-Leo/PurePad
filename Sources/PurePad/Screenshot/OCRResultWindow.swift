import AppKit
import QuartzCore

/// Lightweight native floating OCR result window:
/// - Supports freely selecting/copying any subset of lines or code
/// - One-click "复制全部" button with checkmark confirmation
/// - Press Esc to dismiss; releases text memory cleanly upon close
@MainActor
final class OCRResultWindow: NSPanel {
    var onDidClose: ((OCRResultWindow) -> Void)?

    private let statusLabel = NSTextField(labelWithString: "正在识别文字…")
    private let spinner = NSProgressIndicator()
    private let copyAllButton = NSButton()
    private let textView = NSTextView()
    private var recognizedText: String = ""

    init(nearScreenRect anchorRect: CGRect?, aboveScreenshotOverlay: Bool = false) {
        let initialSize = NSSize(width: 440, height: 300)
        let origin = Self.preferredOrigin(for: initialSize, near: anchorRect)

        super.init(
            contentRect: NSRect(origin: origin, size: initialSize),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = "文字识别 (OCR)"
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isFloatingPanel = !aboveScreenshotOverlay
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 320, height: 200)

        // CRITICAL: Always set `level` AFTER `isFloatingPanel`, because AppKit's
        // `NSPanel.isFloatingPanel = true` resets `level` back to `.floating` (3).
        level = aboveScreenshotOverlay
            ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
            : .floating

        setupUI()
    }

    /// Lowers panel back to standard `.floating` level after the fullscreen screenshot overlay closes.
    func lowerToFloatingLevel() {
        isFloatingPanel = true
        level = .floating
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc closes OCR panel
            closeAndCleanup()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        closeAndCleanup()
    }

    override func close() {
        textView.string = ""
        recognizedText = ""
        super.close()
        onDidClose?(self)
        onDidClose = nil
    }

    func closeAndCleanup() {
        orderOut(nil)
        close()
    }

    func runOCR(on cgImage: CGImage) {
        spinner.isHidden = false
        spinner.startAnimation(nil)
        statusLabel.stringValue = "正在通过 Apple Vision 识别文字…"
        copyAllButton.isEnabled = false
        textView.string = ""

        Task { @MainActor [weak self] in
            let result = await ScreenshotOCRService.recognizeText(in: cgImage)
            guard let self else { return }
            self.spinner.stopAnimation(nil)
            self.spinner.isHidden = true

            switch result {
            case .success(let text):
                self.recognizedText = text
                if text.isEmpty {
                    self.statusLabel.stringValue = "未检测到可识别的文字"
                    self.textView.string = ""
                    self.copyAllButton.isEnabled = false
                } else {
                    let lineCount = text.components(separatedBy: .newlines).count
                    self.statusLabel.stringValue = "已识别 \(lineCount) 行 · 可自由划选或一键复制"
                    self.textView.string = text
                    self.copyAllButton.isEnabled = true
                }
            case .failure(let error):
                self.statusLabel.stringValue = "识别失败：\(error.localizedDescription)"
                self.copyAllButton.isEnabled = false
            }
        }
    }

    private func setupUI() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 300))
        contentView = root

        // Top action bar
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(spinner)

        statusLabel.font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)

        copyAllButton.title = "复制全部"
        copyAllButton.bezelStyle = .rounded
        copyAllButton.keyEquivalent = "\r"
        copyAllButton.controlSize = .regular
        copyAllButton.target = self
        copyAllButton.action = #selector(handleCopyAll)
        copyAllButton.isEnabled = false
        copyAllButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(copyAllButton)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sep)

        // Scrollable selectable text area
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            spinner.centerYAnchor.constraint(equalTo: copyAllButton.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),

            copyAllButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            copyAllButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            statusLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyAllButton.leadingAnchor, constant: -10),
            statusLabel.centerYAnchor.constraint(equalTo: copyAllButton.centerYAnchor),

            sep.topAnchor.constraint(equalTo: copyAllButton.bottomAnchor, constant: 10),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: sep.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    @objc private func handleCopyAll() {
        let textToCopy = textView.string.isEmpty ? recognizedText : textView.string
        guard !textToCopy.isEmpty else { return }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(textToCopy, forType: .string)

        copyAllButton.title = "已复制 ✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.copyAllButton.title = "复制全部"
        }
    }

    private static func preferredOrigin(for size: NSSize, near anchor: CGRect?) -> NSPoint {
        let screen = NSScreen.screens.first(where: {
            if let anchor {
                return $0.frame.intersects(anchor)
            }
            return NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        }) ?? NSScreen.main ?? NSScreen.screens.first

        guard let visible = screen?.visibleFrame else {
            return NSPoint(x: 200, y: 200)
        }

        if let anchor {
            // Try placing to the right of anchor, else left, else centered
            let rightX = anchor.maxX + 14
            if rightX + size.width <= visible.maxX - 10 {
                let y = max(visible.minY + 14, min(anchor.maxY - size.height, visible.maxY - size.height - 14))
                return NSPoint(x: floor(rightX), y: floor(y))
            }
            let leftX = anchor.minX - size.width - 14
            if leftX >= visible.minX + 10 {
                let y = max(visible.minY + 14, min(anchor.maxY - size.height, visible.maxY - size.height - 14))
                return NSPoint(x: floor(leftX), y: floor(y))
            }
        }

        return NSPoint(
            x: floor(visible.midX - size.width * 0.5),
            y: floor(visible.midY - size.height * 0.5)
        )
    }
}
