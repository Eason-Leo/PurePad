import AppKit
import QuartzCore

/// Compact floating Liquid Glass capsule displayed while Batch Selection Mode is active:
/// shows "批量选择 · 已选 N 项" on the left and a crisp "完成" button on the right.
@MainActor
final class BatchSelectionBannerView: NSView {
    var onDoneClicked: (() -> Void)?

    private let glassView = NSGlassEffectView()
    private let slotView = BatchBannerSlotView()
    private let contentContainer = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "批量选择 · 已选 0 项")
    private let doneButton = NSButton()

    private var isClassicStyle: Bool = false
    private var isBannerShown: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        isHidden = true
        alphaValue = 0

        glassView.style = .regular
        glassView.tintColor = nil
        glassView.cornerRadius = 17.0
        if #available(macOS 27.0, *) {
            glassView.effectIsInteractive = true
        }
        glassView.autoresizingMask = [.width, .height]
        addSubview(glassView)

        slotView.wantsLayer = true
        glassView.contentView = slotView

        contentContainer.wantsLayer = true
        contentContainer.translatesAutoresizingMaskIntoConstraints = true
        contentContainer.autoresizingMask = []
        contentContainer.layer?.cornerRadius = 17.0
        slotView.addSubview(contentContainer)

        if let sym = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "批量选择") {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold))
        }
        iconView.contentTintColor = .systemBlue
        iconView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(iconView)

        titleLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(titleLabel)

        doneButton.title = "完成"
        doneButton.isBordered = false
        doneButton.wantsLayer = true
        doneButton.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        doneButton.layer?.cornerRadius = 11.0
        doneButton.layer?.backgroundColor = NSColor.systemBlue.cgColor
        doneButton.target = self
        doneButton.action = #selector(handleDoneClicked)
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(doneButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 13),
            iconView.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),

            doneButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),
            doneButton.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -6),
            doneButton.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            doneButton.widthAnchor.constraint(equalToConstant: 48),
            doneButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        applyVisualStyle()
    }

    override func layout() {
        super.layout()
        let radius = bounds.height * 0.5
        glassView.frame = bounds
        glassView.cornerRadius = radius
        contentContainer.frame = bounds
        contentContainer.layer?.cornerRadius = radius
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualStyle()
    }

    func setClassicStyle(_ isClassic: Bool) {
        isClassicStyle = isClassic
        applyVisualStyle()
    }

    private func applyVisualStyle() {
        let doneAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        doneButton.attributedTitle = NSAttributedString(string: "完成", attributes: doneAttrs)
        doneButton.layer?.backgroundColor = NSColor.systemBlue.cgColor

        if isClassicStyle {
            titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
            glassView.tintColor = NSColor.black.withAlphaComponent(0.24)
            contentContainer.layer?.borderWidth = 0.75
            contentContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        } else {
            titleLabel.textColor = .labelColor
            glassView.tintColor = nil
            contentContainer.layer?.borderWidth = 0
        }
    }

    func update(visible: Bool, selectedCount: Int, animated: Bool) {
        titleLabel.stringValue = "批量选择 · 已选 \(selectedCount) 项"

        guard isBannerShown != visible else { return }
        isBannerShown = visible

        if visible {
            isHidden = false
            if animated {
                alphaValue = 0.0
                if let layer = self.layer {
                    let cx = bounds.midX
                    let cy = bounds.midY
                    var fromT = CATransform3DIdentity
                    fromT = CATransform3DTranslate(fromT, cx, cy, 0)
                    fromT = CATransform3DScale(fromT, 0.90, 0.90, 1.0)
                    fromT = CATransform3DTranslate(fromT, -cx, -cy, 0)
                    let spring = CASpringAnimation(keyPath: "transform")
                    spring.fromValue = NSValue(caTransform3D: fromT)
                    spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                    spring.stiffness = 360
                    spring.damping = 26
                    spring.duration = spring.settlingDuration
                    layer.transform = CATransform3DIdentity
                    layer.add(spring, forKey: "bannerShowScale")
                }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    self.animator().alphaValue = 1.0
                }
            } else {
                alphaValue = 1.0
                layer?.transform = CATransform3DIdentity
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.15
                    self.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.isBannerShown else { return }
                        self.isHidden = true
                    }
                })
            } else {
                alphaValue = 0.0
                isHidden = true
            }
        }
    }

    @objc private func handleDoneClicked() {
        onDoneClicked?()
    }
}

@MainActor
private final class BatchBannerSlotView: NSView {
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
