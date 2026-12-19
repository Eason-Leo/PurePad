import AppKit
import QuartzCore

/// Pure native macOS 26/27 Liquid Glass capsule search bar (`NSGlassEffectView`, `tintColor = nil`)
/// using 100% system semantic colors (`labelColor` / `secondaryLabelColor`) for razor-sharp Light & Dark Mode.
@MainActor
final class SearchBarView: NSView, NSTextFieldDelegate {
    var onQueryChanged: ((String) -> Void)?
    var onSubmitReturn: (() -> Void)?
    var onEscapePressed: (() -> Void)?
    var onNavigateLeft: (() -> Void)?
    var onNavigateRight: (() -> Void)?

    var onRefreshApps: (() -> Void)?
    var onRevealLayoutFile: (() -> Void)?
    var onSelectAppearanceMode: ((AppearanceMode) -> Void)?
    var onToggleBatchSelectionMode: (() -> Void)?
    var isBatchSelectionModeProvider: (() -> Bool)?
    var hiddenAppsCountProvider: (() -> Int)?
    var onOpenHiddenAppsOverlay: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuitApp: (() -> Void)?

    var currentAppearanceMode: AppearanceMode = .system {
        didSet {
            applyVisualStyle()
        }
    }

    private let glassView = NSGlassEffectView()
    private let glassSlotView = SearchGlassSlotView()
    private let contentContainer = NSView()
    private let iconView = NSImageView()
    private let textField = NSTextField()
    private let clearButton = NSButton()
    private let moreButton = NSButton()
    private var isEditingText = false

    var query: String {
        get { textField.stringValue }
        set {
            textField.stringValue = newValue
            updateClearButtonVisibility()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true

        // Pure native Liquid Glass capsule — no tintColor, automatically adapts to Light/Dark & system glass opacity
        glassView.style = .regular
        glassView.tintColor = nil
        glassView.cornerRadius = 18.0
        if #available(macOS 27.0, *) {
            glassView.effectIsInteractive = true
        }
        glassView.autoresizingMask = [.width, .height]
        addSubview(glassView)

        glassSlotView.wantsLayer = true
        glassView.contentView = glassSlotView

        contentContainer.wantsLayer = true
        contentContainer.translatesAutoresizingMaskIntoConstraints = true
        contentContainer.autoresizingMask = []
        contentContainer.layer?.cornerRadius = 18.0
        glassSlotView.addSubview(contentContainer)

        // Left magnifying glass icon (system secondaryLabelColor)
        if let symbol = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search") {
            let config = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .medium)
            iconView.image = symbol.withSymbolConfiguration(config)
        }
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(iconView)

        // Left-aligned "Search apps" text field using pure system semantic labelColor / secondaryLabelColor
        textField.wantsLayer = true
        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.alignment = .left
        textField.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textField.textColor = .labelColor
        textField.placeholderAttributedString = NSAttributedString(
            string: "Search apps",
            attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular)
            ]
        )
        textField.lineBreakMode = .byTruncatingTail
        textField.usesSingleLineMode = true
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(textField)

        // Clear button (shown when typing)
        if let clearSymbol = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "清除") {
            let config = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .regular)
            clearButton.image = clearSymbol.withSymbolConfiguration(config)
        }
        clearButton.isBordered = false
        clearButton.bezelStyle = .regularSquare
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.target = self
        clearButton.action = #selector(handleClearClicked)
        clearButton.isHidden = true
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(clearButton)

        // Rightmost circular "..." more / options button
        if let moreSymbol = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "更多选项") {
            let config = NSImage.SymbolConfiguration(pointSize: 18.0, weight: .light)
            moreButton.image = moreSymbol.withSymbolConfiguration(config)
        }
        moreButton.isBordered = false
        moreButton.bezelStyle = .regularSquare
        moreButton.contentTintColor = .secondaryLabelColor
        moreButton.target = self
        moreButton.action = #selector(handleMoreClicked(_:))
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(moreButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            moreButton.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -8),
            moreButton.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: 24),
            moreButton.heightAnchor.constraint(equalToConstant: 24),

            clearButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -4),
            clearButton.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 16),
            clearButton.heightAnchor.constraint(equalToConstant: 16),

            textField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            textField.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -4),
            textField.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor, constant: -0.5)
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualStyle()
    }

    private func applyVisualStyle() {
        let isClassic = currentAppearanceMode.isClassicSequoia
        let radius = bounds.height > 0 ? bounds.height * 0.5 : 18.0

        if isClassic {
            // Classic macOS 15 translucent glass capsule (no Liquid Glass refraction)
            glassView.isHidden = true
            if contentContainer.superview !== self {
                contentContainer.removeFromSuperview()
                contentContainer.translatesAutoresizingMaskIntoConstraints = true
                contentContainer.autoresizingMask = []
                addSubview(contentContainer)
            }
            contentContainer.frame = bounds
            contentContainer.layer?.cornerRadius = radius
            contentContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(isEditingText ? 0.19 : 0.14).cgColor
            contentContainer.layer?.borderWidth = 0.85
            contentContainer.layer?.borderColor = NSColor.white.withAlphaComponent(isEditingText ? 0.44 : 0.28).cgColor
            contentContainer.needsLayout = true

            iconView.contentTintColor = NSColor.white.withAlphaComponent(0.72)
            clearButton.contentTintColor = NSColor.white.withAlphaComponent(0.68)
            moreButton.contentTintColor = NSColor.white.withAlphaComponent(0.76)
            textField.textColor = NSColor.white.withAlphaComponent(0.96)
            textField.placeholderAttributedString = NSAttributedString(
                string: "Search apps",
                attributes: [
                    .foregroundColor: NSColor.white.withAlphaComponent(0.58),
                    .font: NSFont.systemFont(ofSize: 13.5, weight: .regular)
                ]
            )
            if let editor = textField.currentEditor() as? NSTextView {
                editor.insertionPointColor = .white
            }
        } else {
            // Pure macOS 26/27 Liquid Glass capsule + semantic colors
            glassView.isHidden = false
            glassView.tintColor = nil
            if contentContainer.superview !== glassSlotView {
                contentContainer.removeFromSuperview()
                contentContainer.translatesAutoresizingMaskIntoConstraints = true
                contentContainer.autoresizingMask = []
                glassSlotView.addSubview(contentContainer)
            }
            contentContainer.frame = bounds
            contentContainer.layer?.cornerRadius = radius
            contentContainer.layer?.backgroundColor = NSColor.clear.cgColor
            contentContainer.layer?.borderWidth = 0
            contentContainer.needsLayout = true

            iconView.contentTintColor = .secondaryLabelColor
            clearButton.contentTintColor = .secondaryLabelColor
            moreButton.contentTintColor = .secondaryLabelColor
            textField.textColor = .labelColor

            effectiveAppearance.performAsCurrentDrawingAppearance {
                textField.placeholderAttributedString = NSAttributedString(
                    string: "Search apps",
                    attributes: [
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .font: NSFont.systemFont(ofSize: 13.5, weight: .regular)
                    ]
                )
                if let editor = textField.currentEditor() as? NSTextView {
                    editor.insertionPointColor = .labelColor
                }
            }
        }
    }

    override func layout() {
        super.layout()
        let radius = bounds.height * 0.5
        glassView.frame = bounds
        glassView.cornerRadius = radius
        contentContainer.frame = bounds
        contentContainer.layer?.cornerRadius = radius
    }

    func focus(appending initialText: String? = nil) {
        window?.makeFirstResponder(textField)
        if let editor = textField.currentEditor() as? NSTextView {
            editor.insertionPointColor = currentAppearanceMode.isClassicSequoia ? .white : .labelColor
        }
        if let initialText, !initialText.isEmpty {
            let updated = textField.stringValue + initialText
            textField.stringValue = updated
            if let editor = textField.currentEditor() {
                editor.selectedRange = NSRange(location: updated.utf16.count, length: 0)
            }
            updateClearButtonVisibility()
            onQueryChanged?(updated)
        }
    }

    func clearSearch(notify: Bool) {
        if !textField.stringValue.isEmpty {
            textField.stringValue = ""
            updateClearButtonVisibility()
            if notify {
                onQueryChanged?("")
            }
        }
    }

    func blur() {
        if window?.firstResponder === textField.currentEditor() || window?.firstResponder === textField {
            window?.makeFirstResponder(nil)
        }
    }

    @objc private func handleClearClicked() {
        clearSearch(notify: true)
        focus()
    }

    @objc private func handleMoreClicked(_ sender: NSButton) {
        let menu = NSMenu()

        let appearanceRoot = NSMenuItem(title: "外观模式", action: nil, keyEquivalent: "")
        let appearanceSubmenu = NSMenu(title: "外观模式")
        for mode in AppearanceMode.allCases {
            let item = NSMenuItem(title: mode.displayTitle, action: #selector(menuSelectAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == currentAppearanceMode) ? .on : .off
            appearanceSubmenu.addItem(item)
        }
        appearanceRoot.submenu = appearanceSubmenu
        menu.addItem(appearanceRoot)

        let isBatchActive = isBatchSelectionModeProvider?() ?? false
        let batchItem = NSMenuItem(
            title: isBatchActive ? "退出批量选择模式" : "批量选择模式",
            action: #selector(menuToggleBatchSelection),
            keyEquivalent: ""
        )
        batchItem.target = self
        batchItem.state = isBatchActive ? .on : .off
        menu.addItem(batchItem)

        // Root-level "已隐藏的应用 (N)…" button opening centered scrollable Liquid Glass overlay
        let hiddenCount = hiddenAppsCountProvider?() ?? 0
        let hiddenTitle = hiddenCount > 0 ? "已隐藏的应用 (\(hiddenCount))…" : "已隐藏的应用…"
        let hiddenItem = NSMenuItem(title: hiddenTitle, action: #selector(menuOpenHiddenAppsOverlay), keyEquivalent: "")
        hiddenItem.target = self
        menu.addItem(hiddenItem)

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let refreshItem = NSMenuItem(title: "刷新应用列表", action: #selector(menuRefreshApps), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let revealItem = NSMenuItem(title: "打开布局配置 (layout.json)", action: #selector(menuRevealLayout), keyEquivalent: "")
        revealItem.target = self
        menu.addItem(revealItem)

        menu.addItem(NSMenuItem.separator())

        let hideItem = NSMenuItem(title: "隐藏 PurePad", action: #selector(menuHideLaunchpad), keyEquivalent: "")
        hideItem.target = self
        menu.addItem(hideItem)

        let quitItem = NSMenuItem(title: "退出 PurePad", action: #selector(menuQuitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        let location = NSPoint(x: sender.bounds.minX, y: sender.bounds.minY - 6)
        menu.popUp(positioning: nil, at: location, in: sender)
    }

    @objc private func menuSelectAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AppearanceMode(rawValue: raw) else { return }
        currentAppearanceMode = mode
        onSelectAppearanceMode?(mode)
    }

    @objc private func menuToggleBatchSelection() { onToggleBatchSelectionMode?() }
    @objc private func menuOpenHiddenAppsOverlay() { onOpenHiddenAppsOverlay?() }
    @objc private func menuOpenSettings() { onOpenSettings?() }
    @objc private func menuRefreshApps() { onRefreshApps?() }
    @objc private func menuRevealLayout() { onRevealLayoutFile?() }
    @objc private func menuHideLaunchpad() { onEscapePressed?() }
    @objc private func menuQuitApp() { onQuitApp?() }

    private func updateClearButtonVisibility() {
        clearButton.isHidden = textField.stringValue.isEmpty
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        isEditingText = true
        applyVisualStyle()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        isEditingText = false
        applyVisualStyle()
    }

    func controlTextDidChange(_ obj: Notification) {
        updateClearButtonVisibility()
        onQueryChanged?(textField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmitReturn?()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !textField.stringValue.isEmpty {
                clearSearch(notify: true)
            } else {
                onEscapePressed?()
            }
            return true
        case #selector(NSResponder.moveLeft(_:)):
            if textField.stringValue.isEmpty {
                onNavigateLeft?()
                return true
            }
            return false
        case #selector(NSResponder.moveRight(_:)):
            if textField.stringValue.isEmpty {
                onNavigateRight?()
                return true
            }
            return false
        default:
            return false
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = contentContainer.convert(event.locationInWindow, from: nil)
        if !moreButton.frame.contains(pt) && !clearButton.frame.contains(pt) {
            focus()
        }
    }
}

/// Slot host inside `NSGlassEffectView.contentView` that prevents AppKit from applying
/// a double autoresizing delta when `NSGlassEffectView` resolves its initial Auto Layout pass.
@MainActor
private final class SearchGlassSlotView: NSView {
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
