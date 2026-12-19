import AppKit
import QuartzCore

enum ScreenshotCaptureMode: Equatable {
    case region
    case window
}

/// Minimalist macOS 26/27 Liquid Glass capsule floating in the top safe area on capture freeze,
/// offering "区域 / 窗口 / 全屏" quick selection modes.
@MainActor
final class ScreenshotCaptureModeBarView: NSView {
    var onSelectMode: ((ScreenshotCaptureMode) -> Void)?
    var onSelectFullscreen: (() -> Void)?

    private(set) var currentMode: ScreenshotCaptureMode = .region

    private let glassView = NSGlassEffectView()
    private let slotView = ModeBarSlotView()
    private let stack = NSStackView()

    private let regionButton = ModePillButton(symbolName: "viewfinder", title: "区域")
    private let windowButton = ModePillButton(symbolName: "macwindow", title: "窗口")
    private let fullscreenButton = ModePillButton(symbolName: "rectangle.dashed", title: "全屏")

    static let barSize = CGSize(width: 222.0, height: 36.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        setMode(.region)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true

        glassView.style = .regular
        glassView.tintColor = nil
        glassView.cornerRadius = Self.barSize.height * 0.5
        if #available(macOS 27.0, *) {
            glassView.effectIsInteractive = true
        }
        glassView.autoresizingMask = [.width, .height]
        addSubview(glassView)

        slotView.wantsLayer = true
        glassView.contentView = slotView

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        slotView.addSubview(stack)

        regionButton.onClick = { [weak self] in
            self?.setMode(.region)
            self?.onSelectMode?(.region)
        }
        windowButton.onClick = { [weak self] in
            self?.setMode(.window)
            self?.onSelectMode?(.window)
        }
        fullscreenButton.onClick = { [weak self] in
            self?.onSelectFullscreen?()
        }

        stack.addArrangedSubview(regionButton)
        stack.addArrangedSubview(windowButton)
        stack.addArrangedSubview(fullscreenButton)
    }

    func setMode(_ mode: ScreenshotCaptureMode) {
        currentMode = mode
        regionButton.isSelectedState = (mode == .region)
        windowButton.isSelectedState = (mode == .window)
        fullscreenButton.isSelectedState = false
    }

    override func layout() {
        super.layout()
        glassView.frame = bounds
        glassView.cornerRadius = bounds.height * 0.5
    }
}

@MainActor
private final class ModeBarSlotView: NSView {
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

@MainActor
private final class ModePillButton: NSView {
    var onClick: (() -> Void)?
    var isSelectedState: Bool = false {
        didSet { updateColors() }
    }

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 66, height: 26))
        wantsLayer = true
        layer?.cornerRadius = 13.0
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 66),
            heightAnchor.constraint(equalToConstant: 26)
        ])

        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12.0, weight: .medium))
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateColors()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedState {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
                iconView.contentTintColor = .controlAccentColor
                titleLabel.textColor = .controlAccentColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
                iconView.contentTintColor = .labelColor
                titleLabel.textColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                iconView.contentTintColor = .labelColor
                titleLabel.textColor = .labelColor
            }
        }
    }
}
