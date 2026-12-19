import AppKit
import FinderSync
import ServiceManagement
import SharedFinderMenu

/// Native macOS 26/27 Settings window featuring toolbar tabs ("启动台 / 通用", "右键菜单", and "截图").
/// Strict singleton so at most one Settings window can ever exist.
@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private static let launchpadTabID = NSToolbarItem.Identifier("launchpadTab")
    private static let finderMenuTabID = NSToolbarItem.Identifier("finderMenuTab")
    private static let screenshotTabID = NSToolbarItem.Identifier("screenshotTab")

    var onTestScreenshot: (() -> Void)? {
        didSet {
            screenshotVC.onTestScreenshot = onTestScreenshot
        }
    }

    var onResetLayout: (() -> Void)? {
        didSet {
            launchpadVC.onResetLayout = onResetLayout
        }
    }

    private let launchpadVC = LaunchpadSettingsViewController()
    private let finderMenuVC = FinderMenuSettingsViewController()
    private let screenshotVC = ScreenshotSettingsViewController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 675),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "启动台 / 通用"
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "PurePadSettingsToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = Self.launchpadTabID
        window.toolbar = toolbar

        window.contentViewController = launchpadVC
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showSettings(appearance: NSAppearance?) {
        window?.appearance = appearance
        launchpadVC.refreshStatus()
        finderMenuVC.refreshExtensionStatus()
        finderMenuVC.reloadFromDisk()
        screenshotVC.refreshStatus()

        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        launchpadVC.refreshStatus()
        finderMenuVC.refreshExtensionStatus()
        screenshotVC.refreshStatus()
    }

    func windowWillClose(_ notification: Notification) {
        launchpadVC.stopRecordingIfNeeded()
        screenshotVC.stopRecordingIfNeeded()
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.launchpadTabID, Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.launchpadTabID, Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.launchpadTabID, Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.launchpadTabID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "启动台 / 通用"
            item.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "启动台 / 通用")
            item.target = self
            item.action = #selector(selectLaunchpadTab)
            return item

        case Self.finderMenuTabID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "右键菜单"
            item.image = NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: "右键菜单")
            item.target = self
            item.action = #selector(selectFinderMenuTab)
            return item

        case Self.screenshotTabID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "截图"
            item.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "截图")
            item.target = self
            item.action = #selector(selectScreenshotTab)
            return item

        default:
            return nil
        }
    }

    @objc private func selectLaunchpadTab() {
        screenshotVC.stopRecordingIfNeeded()
        launchpadVC.refreshStatus()
        window?.title = "启动台 / 通用"
        window?.contentViewController = launchpadVC
        resizeWindowContent(height: 675)
    }

    @objc private func selectFinderMenuTab() {
        launchpadVC.stopRecordingIfNeeded()
        screenshotVC.stopRecordingIfNeeded()
        finderMenuVC.refreshExtensionStatus()
        finderMenuVC.reloadFromDisk()
        window?.title = "右键菜单"
        window?.contentViewController = finderMenuVC
        resizeWindowContent(height: 680)
    }

    @objc private func selectScreenshotTab() {
        launchpadVC.stopRecordingIfNeeded()
        screenshotVC.refreshStatus()
        window?.title = "截图"
        window?.contentViewController = screenshotVC
        resizeWindowContent(height: 535)
    }

    private func resizeWindowContent(height: CGFloat) {
        guard let window else { return }
        let currentFrame = window.frame
        let targetFrameRect = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 560, height: height))
        let deltaH = targetFrameRect.height - currentFrame.height
        let newFrame = NSRect(
            x: currentFrame.origin.x,
            y: currentFrame.origin.y - deltaH,
            width: targetFrameRect.width,
            height: targetFrameRect.height
        )
        window.setFrame(newFrame, display: true, animate: true)
    }
}

// MARK: - Appearance-Aware Native System Settings Card

/// Grouped settings card that dynamically adapts to Light & Dark Mode just like macOS System Settings:
/// - Light Mode: crisp elevated white card + delicate subtle dark hairline border
/// - Dark Mode: slightly elevated translucent light-over-dark card + delicate light hairline border
@MainActor
private final class SettingsCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11.0
        layer?.borderWidth = 0.75
        layer?.masksToBounds = true
        applyAppearanceColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isDark {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.75).cgColor
                layer?.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
            }
        }
    }
}

// MARK: - Finder Right-Click Menu Settings Pane

@MainActor
private final class FinderMenuSettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private var config = FinderMenuConfig.load()
    private var lastExtensionEnabled: Bool = false

    private let masterEnableSwitch = NSSwitch()

    private let statusDotView = NSView()
    private let statusTitleLabel = NSTextField(labelWithString: "")
    private let statusSubtitleLabel = NSTextField(labelWithString: "")

    private var templateSwitches: [NewFileTemplateKind: NSSwitch] = [:]
    private let flattenMenuSwitch = NSSwitch()
    private let copyPathSwitch = NSSwitch()

    private let tableView = NSTableView()
    private let addDirButton = NSButton()
    private let removeButton = NSButton()
    private let resetDirButton = NSButton()

    private var formatsCardView: NSView?
    private var actionCardView: NSView?
    private var dirCardView: NSView?

    override func loadView() {
        let root = AppearanceSyncRootView(frame: NSRect(x: 0, y: 0, width: 560, height: 680))
        root.onAppearanceChanged = { [weak self] in
            self?.updateStatusDotColor()
        }
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        applyConfigToControls()
        refreshExtensionStatus()
    }

    func reloadFromDisk() {
        config = FinderMenuConfig.load()
        applyConfigToControls()
    }

    func refreshExtensionStatus() {
        lastExtensionEnabled = FIFinderSyncController.isExtensionEnabled
        updateStatusDotColor()
        if lastExtensionEnabled {
            statusTitleLabel.stringValue = "PurePad 访达右键菜单扩展已启用"
            statusSubtitleLabel.stringValue = "在下方允许的目录中右键即可新建文件或复制路径。"
        } else {
            statusTitleLabel.stringValue = "PurePad 访达右键菜单扩展尚未开启"
            statusSubtitleLabel.stringValue = "请点击右侧按钮前往「系统设置 → 登录项与扩展 → 访达扩展」勾选开启「PurePad 右键菜单」。"
        }
    }

    private func updateStatusDotColor() {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            statusDotView.layer?.backgroundColor = (lastExtensionEnabled ? NSColor.systemGreen : NSColor.systemOrange).cgColor
        }
    }

    private func buildUI() {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 12, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let clipDoc = FlippedDocumentView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(stack)
        scrollView.documentView = clipDoc

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            clipDoc.widthAnchor.constraint(equalTo: scrollView.widthAnchor),
            stack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor)
        ])

        let cardWidthOffset: CGFloat = -40

        // 0. Master Enable Toggle Card (topmost)
        let masterCard = makeCardContainer()
        masterEnableSwitch.controlSize = .small
        masterEnableSwitch.target = self
        masterEnableSwitch.action = #selector(handleMasterToggle(_:))
        let masterRow = makeSwitchRow(
            symbolName: "cursorarrow.click.2",
            title: "启用访达右键菜单",
            subtitle: "关闭后隐藏所有 PurePad 访达右键菜单项；重新开启立即恢复",
            toggle: masterEnableSwitch
        )
        masterCard.addSubview(masterRow)
        pinAllEdges(masterRow, to: masterCard)
        stack.addArrangedSubview(masterCard)
        masterCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 1. Extension Status & One-Click System Settings Card
        let statusCard = makeStatusCard()
        stack.addArrangedSubview(statusCard)
        statusCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2. "新建文件" Formats Section
        let formatsHeader = makeSectionHeader("「新建文件」格式与展示方式")
        stack.addArrangedSubview(formatsHeader)
        stack.setCustomSpacing(4, after: formatsHeader)

        let formatsCard = makeCardContainer()
        formatsCardView = formatsCard
        let formatsStack = NSStackView()
        formatsStack.orientation = .vertical
        formatsStack.spacing = 0
        formatsStack.translatesAutoresizingMaskIntoConstraints = false
        formatsCard.addSubview(formatsStack)
        pinAllEdges(formatsStack, to: formatsCard)

        for kind in NewFileTemplateKind.allCases {
            let toggle = NSSwitch()
            toggle.controlSize = .small
            toggle.target = self
            toggle.action = #selector(handleTemplateToggle(_:))
            toggle.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
            templateSwitches[kind] = toggle

            let subtitle: String? = (kind == .md) ? "默认关闭，开启后可快速新建空白 .md 文件" : nil
            let row = makeSwitchRow(
                symbolName: kind.symbolName,
                title: kind.menuTitle,
                subtitle: subtitle,
                toggle: toggle
            )
            formatsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: formatsStack.widthAnchor).isActive = true

            let sep = makeHairlineSeparator()
            formatsStack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: formatsStack.widthAnchor, constant: -28).isActive = true
        }

        flattenMenuSwitch.controlSize = .small
        flattenMenuSwitch.target = self
        flattenMenuSwitch.action = #selector(handleFlattenMenuToggle(_:))
        let flattenRow = makeSwitchRow(
            symbolName: "list.bullet.indent",
            title: "平铺到一级右键菜单",
            subtitle: "直接显示在一级菜单中点击即建，避免点击「新建文件」父级时收起菜单",
            toggle: flattenMenuSwitch
        )
        formatsStack.addArrangedSubview(flattenRow)
        flattenRow.widthAnchor.constraint(equalTo: formatsStack.widthAnchor).isActive = true

        stack.addArrangedSubview(formatsCard)
        formatsCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 3. Copy File Path Section
        let actionHeader = makeSectionHeader("快捷操作")
        stack.addArrangedSubview(actionHeader)
        stack.setCustomSpacing(4, after: actionHeader)

        let actionCard = makeCardContainer()
        actionCardView = actionCard
        copyPathSwitch.controlSize = .small
        copyPathSwitch.target = self
        copyPathSwitch.action = #selector(handleCopyPathToggle(_:))
        let copyRow = makeSwitchRow(
            symbolName: "doc.on.clipboard",
            title: "复制文件路径",
            subtitle: "右键任意文件、文件夹或空白处复制完整 POSIX 路径（多选按换行分隔）",
            toggle: copyPathSwitch
        )
        actionCard.addSubview(copyRow)
        pinAllEdges(copyRow, to: actionCard)
        stack.addArrangedSubview(actionCard)
        actionCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 4. Allowed Directories Section
        let dirHeader = makeSectionHeader("允许显示右键菜单的目录")
        stack.addArrangedSubview(dirHeader)
        stack.setCustomSpacing(4, after: dirHeader)

        let dirCard = makeDirectoriesCard()
        dirCardView = dirCard
        stack.addArrangedSubview(dirCard)
        dirCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true
    }

    private func makeStatusCard() -> NSView {
        let card = makeCardContainer()

        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = 5
        statusDotView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(statusDotView)

        statusTitleLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        statusTitleLabel.textColor = .labelColor
        statusTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(statusTitleLabel)

        statusSubtitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        statusSubtitleLabel.textColor = .secondaryLabelColor
        statusSubtitleLabel.lineBreakMode = .byWordWrapping
        statusSubtitleLabel.maximumNumberOfLines = 2
        statusSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(statusSubtitleLabel)

        let openPrefsButton = NSButton(title: "前往系统设置开启…", target: self, action: #selector(handleOpenSystemExtensionSettings))
        openPrefsButton.bezelStyle = .rounded
        openPrefsButton.keyEquivalent = ""
        openPrefsButton.controlSize = .regular
        openPrefsButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(openPrefsButton)

        NSLayoutConstraint.activate([
            statusDotView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            statusDotView.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            statusDotView.widthAnchor.constraint(equalToConstant: 10),
            statusDotView.heightAnchor.constraint(equalToConstant: 10),

            openPrefsButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            openPrefsButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            statusTitleLabel.leadingAnchor.constraint(equalTo: statusDotView.trailingAnchor, constant: 10),
            statusTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openPrefsButton.leadingAnchor, constant: -12),
            statusTitleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),

            statusSubtitleLabel.leadingAnchor.constraint(equalTo: statusTitleLabel.leadingAnchor),
            statusSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openPrefsButton.leadingAnchor, constant: -12),
            statusSubtitleLabel.topAnchor.constraint(equalTo: statusTitleLabel.bottomAnchor, constant: 2),
            statusSubtitleLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])

        return card
    }

    private func makeDirectoriesCard() -> NSView {
        let card = makeCardContainer()

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("PathColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 28
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self

        let tableScroll = NSScrollView()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.drawsBackground = false
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(tableScroll)

        let sep = makeHairlineSeparator()
        card.addSubview(sep)

        addDirButton.title = "添加目录…"
        addDirButton.bezelStyle = .rounded
        addDirButton.controlSize = .small
        addDirButton.target = self
        addDirButton.action = #selector(handleAddDirectory)
        addDirButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(addDirButton)

        removeButton.title = "移除"
        removeButton.bezelStyle = .rounded
        removeButton.controlSize = .small
        removeButton.target = self
        removeButton.action = #selector(handleRemoveDirectory)
        removeButton.isEnabled = false
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(removeButton)

        resetDirButton.title = "恢复默认"
        resetDirButton.bezelStyle = .rounded
        resetDirButton.controlSize = .small
        resetDirButton.target = self
        resetDirButton.action = #selector(handleResetDirectories)
        resetDirButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resetDirButton)

        NSLayoutConstraint.activate([
            tableScroll.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            tableScroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            tableScroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6),
            tableScroll.heightAnchor.constraint(equalToConstant: 82),

            sep.topAnchor.constraint(equalTo: tableScroll.bottomAnchor, constant: 4),
            sep.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: card.trailingAnchor),

            addDirButton.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 6),
            addDirButton.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            addDirButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),

            removeButton.centerYAnchor.constraint(equalTo: addDirButton.centerYAnchor),
            removeButton.leadingAnchor.constraint(equalTo: addDirButton.trailingAnchor, constant: 8),

            resetDirButton.centerYAnchor.constraint(equalTo: addDirButton.centerYAnchor),
            resetDirButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12)
        ])

        return card
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeCardContainer() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func makeHairlineSeparator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }

    private func makeSwitchRow(symbolName: String, title: String, subtitle: String?, toggle: NSSwitch) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium))
        }
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleLabel)

        toggle.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(toggle)

        if let subtitle {
            let subLabel = NSTextField(labelWithString: subtitle)
            subLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            subLabel.textColor = .secondaryLabelColor
            subLabel.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(subLabel)

            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                iconView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 18),

                toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor),

                titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
                titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),

                subLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
                subLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
                subLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -7)
            ])
        } else {
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                iconView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 18),

                toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor),

                titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
                titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),

                row.heightAnchor.constraint(equalToConstant: 34)
            ])
        }

        return row
    }

    private func pinAllEdges(_ child: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }

    private func applyConfigToControls() {
        masterEnableSwitch.state = config.isEnabled ? .on : .off
        for kind in NewFileTemplateKind.allCases {
            templateSwitches[kind]?.state = config.isEnabled(kind) ? .on : .off
        }
        flattenMenuSwitch.state = config.flattenNewFileMenu ? .on : .off
        copyPathSwitch.state = config.enableCopyPath ? .on : .off
        tableView.reloadData()
        updateMasterControlsEnabled(config.isEnabled)
    }

    private func updateMasterControlsEnabled(_ enabled: Bool) {
        let dimmedAlpha: CGFloat = enabled ? 1.0 : 0.45
        formatsCardView?.alphaValue = dimmedAlpha
        actionCardView?.alphaValue = dimmedAlpha
        dirCardView?.alphaValue = dimmedAlpha

        for toggle in templateSwitches.values {
            toggle.isEnabled = enabled
        }
        flattenMenuSwitch.isEnabled = enabled
        copyPathSwitch.isEnabled = enabled
        tableView.isEnabled = enabled
        addDirButton.isEnabled = enabled
        resetDirButton.isEnabled = enabled
        removeButton.isEnabled = enabled && tableView.selectedRow >= 0
    }

    private func commitConfig() {
        config.saveAndNotify()
    }

    // MARK: - Actions

    @objc private func handleMasterToggle(_ sender: NSSwitch) {
        config.isEnabled = (sender.state == .on)
        updateMasterControlsEnabled(config.isEnabled)
        commitConfig()
    }

    @objc private func handleOpenSystemExtensionSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    @objc private func handleTemplateToggle(_ sender: NSSwitch) {
        guard let raw = sender.identifier?.rawValue,
              let kind = NewFileTemplateKind(rawValue: raw) else { return }
        config.setEnabled(sender.state == .on, for: kind)
        commitConfig()
    }

    @objc private func handleFlattenMenuToggle(_ sender: NSSwitch) {
        config.flattenNewFileMenu = (sender.state == .on)
        commitConfig()
    }

    @objc private func handleCopyPathToggle(_ sender: NSSwitch) {
        config.enableCopyPath = (sender.state == .on)
        commitConfig()
    }

    @objc private func handleAddDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "添加目录"
        panel.message = "选择允许显示访达右键菜单的文件夹"

        guard let hostWindow = view.window else { return }
        panel.beginSheetModal(for: hostWindow) { [weak self] response in
            guard let self, response == .OK else { return }
            var changed = false
            for url in panel.urls {
                let path = url.standardizedFileURL.path
                if !self.config.monitoredDirectories.contains(path) {
                    self.config.monitoredDirectories.append(path)
                    changed = true
                }
            }
            if changed {
                self.commitConfig()
                self.tableView.reloadData()
            }
        }
    }

    @objc private func handleRemoveDirectory() {
        let row = tableView.selectedRow
        guard row >= 0 && row < config.monitoredDirectories.count else { return }
        config.monitoredDirectories.remove(at: row)
        commitConfig()
        tableView.reloadData()
        removeButton.isEnabled = tableView.selectedRow >= 0
    }

    @objc private func handleResetDirectories() {
        config.monitoredDirectories = FinderMenuConfig.defaultMonitoredDirectories()
        commitConfig()
        tableView.reloadData()
        removeButton.isEnabled = false
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        config.monitoredDirectories.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < config.monitoredDirectories.count else { return nil }
        let path = config.monitoredDirectories[row]

        let cellID = NSUserInterfaceItemIdentifier("DirCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = cellID

            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon

            let label = NSTextField(labelWithString: "")
            label.font = NSFont.systemFont(ofSize: 12.5)
            label.textColor = .labelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label

            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),

                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }

        let home = FinderMenuConfig.realUserHomePath()
        let displayPath: String
        if path == home {
            displayPath = "用户主目录 (~) — 含桌面、文稿、下载"
        } else if path.hasPrefix(home + "/") {
            displayPath = "~" + path.dropFirst(home.count)
        } else {
            displayPath = path
        }

        cell.imageView?.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "文件夹")
        cell.imageView?.contentTintColor = .controlAccentColor
        cell.textField?.stringValue = displayPath
        cell.toolTip = path
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = config.isEnabled && tableView.selectedRow >= 0
    }
}

@MainActor
private final class AppearanceSyncRootView: NSView {
    var onAppearanceChanged: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Screenshot Settings Pane

@MainActor
private final class ScreenshotSettingsViewController: NSViewController {
    var onTestScreenshot: (() -> Void)?

    private var hasScreenRecordingPermission = false

    private let masterEnableSwitch = NSSwitch()

    private let permDotView = NSView()
    private let permTitleLabel = NSTextField(labelWithString: "")
    private let permSubtitleLabel = NSTextField(labelWithString: "")
    private let openPermButton = NSButton()

    private let recorderControl = ShortcutRecorderControl()
    private let clearShortcutButton = NSButton()
    private let resetShortcutButton = NSButton()
    private let testScreenshotButton = NSButton()
    private let hotkeyHintLabel = NSTextField(labelWithString: "")

    private var permCardView: NSView?
    private var hotkeyCardView: NSView?

    override func loadView() {
        let root = AppearanceSyncRootView(frame: NSRect(x: 0, y: 0, width: 560, height: 535))
        root.onAppearanceChanged = { [weak self] in
            self?.updatePermissionDotColor()
        }
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        refreshStatus()
    }

    func stopRecordingIfNeeded() {
        recorderControl.cancelRecording()
    }

    func refreshStatus() {
        guard isViewLoaded else { return }
        hasScreenRecordingPermission = ScreenCaptureService.hasScreenRecordingPermission
        updatePermissionDotColor()
        if hasScreenRecordingPermission {
            permTitleLabel.stringValue = "屏幕录制权限已授权"
            permSubtitleLabel.stringValue = "随时按下全局快捷键即可定格多显示器 Retina 画面进行标注与置顶贴图。"
        } else {
            permTitleLabel.stringValue = "尚未授予「屏幕录制」权限"
            permSubtitleLabel.stringValue = "首次截图时会弹窗引导，也可点右侧按钮提前前往「系统设置 → 录屏与系统录音」开启。"
        }

        let enabled = ScreenshotHotkeyManager.shared.isFeatureEnabled
        masterEnableSwitch.state = enabled ? .on : .off
        recorderControl.shortcut = ScreenshotHotkeyManager.shared.currentShortcut
        updateMasterFeatureControls(enabled: enabled)
        updateHotkeyHintLabel()
    }

    private func updateMasterFeatureControls(enabled: Bool) {
        if !enabled {
            recorderControl.cancelRecording()
        }
        let alpha: CGFloat = enabled ? 1.0 : 0.45
        permCardView?.alphaValue = alpha
        hotkeyCardView?.alphaValue = alpha
        openPermButton.isEnabled = enabled
        recorderControl.isEnabled = enabled
        clearShortcutButton.isEnabled = enabled
        resetShortcutButton.isEnabled = enabled
        testScreenshotButton.isEnabled = enabled
    }

    private func updatePermissionDotColor() {
        guard isViewLoaded else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            permDotView.layer?.backgroundColor = (hasScreenRecordingPermission ? NSColor.systemGreen : NSColor.systemOrange).cgColor
        }
    }

    private func updateHotkeyHintLabel() {
        let manager = ScreenshotHotkeyManager.shared
        guard manager.isFeatureEnabled else {
            hotkeyHintLabel.stringValue = "截图功能已关闭，全局快捷键已注销；重新开启后将按已保存快捷键自动恢复。"
            hotkeyHintLabel.textColor = .secondaryLabelColor
            return
        }
        if let shortcut = manager.currentShortcut {
            if manager.lastRegistrationSucceeded {
                hotkeyHintLabel.stringValue = "全局热键 \(shortcut.displayString) 已生效（无需辅助功能权限）。"
                hotkeyHintLabel.textColor = .secondaryLabelColor
            } else {
                hotkeyHintLabel.stringValue = "快捷键 \(shortcut.displayString) 可能已被其他应用占用，请点击录制框更换组合键。"
                hotkeyHintLabel.textColor = .systemOrange
            }
        } else {
            hotkeyHintLabel.stringValue = "当前未启用截图快捷键，点击录制框设置或点击「恢复默认」。"
            hotkeyHintLabel.textColor = .secondaryLabelColor
        }
    }

    private func buildUI() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 14, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let cardWidthOffset: CGFloat = -40

        // 0. Master Screenshot Toggle Card (topmost)
        let masterCard = makeMasterToggleCard()
        stack.addArrangedSubview(masterCard)
        masterCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 1. Screen Recording Permission Status Card
        let permCard = makePermissionCard()
        permCardView = permCard
        stack.addArrangedSubview(permCard)
        permCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2. Global Hotkey Recorder Section
        let hotkeyHeader = makeHeader("全局截图快捷键")
        stack.addArrangedSubview(hotkeyHeader)
        stack.setCustomSpacing(5, after: hotkeyHeader)

        let hotkeyCard = makeHotkeyCard()
        hotkeyCardView = hotkeyCard
        stack.addArrangedSubview(hotkeyCard)
        hotkeyCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 3. Usage Tips Card
        let tipsHeader = makeHeader("快捷操作说明")
        stack.addArrangedSubview(tipsHeader)
        stack.setCustomSpacing(5, after: tipsHeader)

        let tipsCard = makeTipsCard()
        stack.addArrangedSubview(tipsCard)
        tipsCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true
    }

    private func makeMasterToggleCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "启用截图功能") {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: "启用截图功能")
        titleLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleLabel)

        let subLabel = NSTextField(labelWithString: "关闭后立即注销截图全局快捷键；重新开启自动恢复已保存快捷键")
        subLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        subLabel.textColor = .secondaryLabelColor
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(subLabel)

        masterEnableSwitch.controlSize = .small
        masterEnableSwitch.target = self
        masterEnableSwitch.action = #selector(handleMasterScreenshotToggle(_:))
        masterEnableSwitch.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(masterEnableSwitch)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),

            masterEnableSwitch.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            masterEnableSwitch.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: masterEnableSwitch.leadingAnchor, constant: -10),

            subLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subLabel.trailingAnchor.constraint(lessThanOrEqualTo: masterEnableSwitch.leadingAnchor, constant: -10),
            subLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
        ])

        return card
    }

    private func makePermissionCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        permDotView.wantsLayer = true
        permDotView.layer?.cornerRadius = 5
        permDotView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(permDotView)

        permTitleLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        permTitleLabel.textColor = .labelColor
        permTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(permTitleLabel)

        permSubtitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        permSubtitleLabel.textColor = .secondaryLabelColor
        permSubtitleLabel.lineBreakMode = .byWordWrapping
        permSubtitleLabel.maximumNumberOfLines = 2
        permSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(permSubtitleLabel)

        openPermButton.title = "前往系统设置…"
        openPermButton.bezelStyle = .rounded
        openPermButton.target = self
        openPermButton.action = #selector(handleOpenScreenRecordingSettings)
        openPermButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(openPermButton)

        NSLayoutConstraint.activate([
            permDotView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            permDotView.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            permDotView.widthAnchor.constraint(equalToConstant: 10),
            permDotView.heightAnchor.constraint(equalToConstant: 10),

            openPermButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            openPermButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            permTitleLabel.leadingAnchor.constraint(equalTo: permDotView.trailingAnchor, constant: 10),
            permTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openPermButton.leadingAnchor, constant: -12),
            permTitleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),

            permSubtitleLabel.leadingAnchor.constraint(equalTo: permTitleLabel.leadingAnchor),
            permSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openPermButton.leadingAnchor, constant: -12),
            permSubtitleLabel.topAnchor.constraint(equalTo: permTitleLabel.bottomAnchor, constant: 3),
            permSubtitleLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])

        return card
    }

    private func makeHotkeyCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let rowTitle = NSTextField(labelWithString: "开始截图与标注")
        rowTitle.font = NSFont.systemFont(ofSize: 13.0, weight: .medium)
        rowTitle.textColor = .labelColor
        rowTitle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rowTitle)

        recorderControl.translatesAutoresizingMaskIntoConstraints = false
        recorderControl.onRecordingStateChanged = { isRecording in
            ScreenshotHotkeyManager.shared.setPaused(isRecording)
            LaunchpadHotkeyManager.shared.setPaused(isRecording)
        }
        recorderControl.onShortcutRecorded = { [weak self] newShortcut in
            guard let self else { return }
            if let lpShortcut = LaunchpadHotkeyManager.shared.currentShortcut, lpShortcut == newShortcut {
                self.recorderControl.shortcut = ScreenshotHotkeyManager.shared.currentShortcut
                self.hotkeyHintLabel.stringValue = "快捷键 \(newShortcut.displayString) 已分配给启动台呼出，请更换组合键。"
                self.hotkeyHintLabel.textColor = .systemOrange
                return
            }
            _ = ScreenshotHotkeyManager.shared.updateShortcut(newShortcut)
            self.updateHotkeyHintLabel()
        }
        card.addSubview(recorderControl)

        clearShortcutButton.title = "清除"
        clearShortcutButton.bezelStyle = .rounded
        clearShortcutButton.controlSize = .small
        clearShortcutButton.target = self
        clearShortcutButton.action = #selector(handleClearShortcut)
        clearShortcutButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(clearShortcutButton)

        resetShortcutButton.title = "恢复默认 (⌥A)"
        resetShortcutButton.bezelStyle = .rounded
        resetShortcutButton.controlSize = .small
        resetShortcutButton.target = self
        resetShortcutButton.action = #selector(handleResetShortcut)
        resetShortcutButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resetShortcutButton)

        testScreenshotButton.title = "立即测试截图"
        testScreenshotButton.bezelStyle = .rounded
        testScreenshotButton.controlSize = .small
        testScreenshotButton.target = self
        testScreenshotButton.action = #selector(handleTestScreenshot)
        testScreenshotButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(testScreenshotButton)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(sep)

        hotkeyHintLabel.font = NSFont.systemFont(ofSize: 11.5)
        hotkeyHintLabel.textColor = .secondaryLabelColor
        hotkeyHintLabel.lineBreakMode = .byWordWrapping
        hotkeyHintLabel.maximumNumberOfLines = 2
        hotkeyHintLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(hotkeyHintLabel)

        NSLayoutConstraint.activate([
            rowTitle.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            rowTitle.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),

            recorderControl.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            recorderControl.centerYAnchor.constraint(equalTo: rowTitle.centerYAnchor),
            recorderControl.widthAnchor.constraint(equalToConstant: 168),
            recorderControl.heightAnchor.constraint(equalToConstant: 28),

            sep.topAnchor.constraint(equalTo: recorderControl.bottomAnchor, constant: 10),
            sep.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            sep.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            hotkeyHintLabel.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
            hotkeyHintLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            hotkeyHintLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            clearShortcutButton.topAnchor.constraint(equalTo: hotkeyHintLabel.bottomAnchor, constant: 9),
            clearShortcutButton.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            clearShortcutButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),

            resetShortcutButton.centerYAnchor.constraint(equalTo: clearShortcutButton.centerYAnchor),
            resetShortcutButton.leadingAnchor.constraint(equalTo: clearShortcutButton.trailingAnchor, constant: 8),

            testScreenshotButton.centerYAnchor.constraint(equalTo: clearShortcutButton.centerYAnchor),
            testScreenshotButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14)
        ])

        return card
    }

    private func makeTipsCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let lines: [(String, String)] = [
            ("三模式与吸附", "默认智能态拖拽框选、悬停窗口单击即选、顶部胶囊可一键全屏，均进入微调与标注态"),
            ("标注与文字", "6 种工具 + 6 色 + 3 档粗细/马赛克；写字时 Enter 确认文字，⌘Z / ⌘⇧Z 撤销重做"),
            ("复制、取消与贴图", "未选工具时双击选区直接复制；右键三段取消（未框选退出 / 无标注撤选区 / 有标注防误触）；Enter 置顶贴图"),
            ("悬浮贴图操作", "支持多张并存，左键拖拽移动、滚轮/双指缩放、双击原地再编辑、选中按 Esc 关闭")
        ]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 11, left: 14, bottom: 11, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])

        for (title, detail) in lines {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 10

            let keyLabel = NSTextField(labelWithString: title)
            keyLabel.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
            keyLabel.textColor = .labelColor
            keyLabel.translatesAutoresizingMaskIntoConstraints = false
            keyLabel.widthAnchor.constraint(equalToConstant: 82).isActive = true

            let descLabel = NSTextField(wrappingLabelWithString: detail)
            descLabel.font = NSFont.systemFont(ofSize: 11.5)
            descLabel.textColor = .secondaryLabelColor
            descLabel.maximumNumberOfLines = 2

            row.addArrangedSubview(keyLabel)
            row.addArrangedSubview(descLabel)
            stack.addArrangedSubview(row)
        }

        return card
    }

    private func makeHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    @objc private func handleMasterScreenshotToggle(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        _ = ScreenshotHotkeyManager.shared.setFeatureEnabled(enabled)
        updateMasterFeatureControls(enabled: enabled)
        updateHotkeyHintLabel()
    }

    @objc private func handleOpenScreenRecordingSettings() {
        ScreenCaptureService.openScreenRecordingPreferences()
    }

    @objc private func handleClearShortcut() {
        recorderControl.cancelRecording()
        recorderControl.shortcut = nil
        _ = ScreenshotHotkeyManager.shared.updateShortcut(nil)
        updateHotkeyHintLabel()
    }

    @objc private func handleResetShortcut() {
        recorderControl.cancelRecording()
        if let lpShortcut = LaunchpadHotkeyManager.shared.currentShortcut, lpShortcut == .defaultShortcut {
            hotkeyHintLabel.stringValue = "默认快捷键 \(ScreenshotShortcut.defaultShortcut.displayString) 已分配给启动台呼出，请先调整启动台快捷键或录制其他组合键。"
            hotkeyHintLabel.textColor = .systemOrange
            return
        }
        recorderControl.shortcut = .defaultShortcut
        _ = ScreenshotHotkeyManager.shared.updateShortcut(.defaultShortcut)
        updateHotkeyHintLabel()
    }

    @objc private func handleTestScreenshot() {
        recorderControl.cancelRecording()
        view.window?.orderOut(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.onTestScreenshot?()
        }
    }
}

// MARK: - Launchpad & General Settings Pane

@MainActor
private final class LaunchpadSettingsViewController: NSViewController {
    var onResetLayout: (() -> Void)?

    private let launchAtLoginSwitch = NSSwitch()
    private let launchAtLoginSubtitleLabel = NSTextField(labelWithString: "")

    private let recorderControl = ShortcutRecorderControl()
    private let clearHotkeyButton = NSButton()
    private let hotkeyHintLabel = NSTextField(labelWithString: "")

    private let hotCornerSwitch = NSSwitch()
    private let cornerSegment = NSSegmentedControl()
    private let screenScopeSegment = NSSegmentedControl()
    private let hotCornerNoticeCard = SettingsCardView()

    override func loadView() {
        self.view = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 675))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        refreshStatus()
    }

    func stopRecordingIfNeeded() {
        recorderControl.cancelRecording()
    }

    func refreshStatus() {
        guard isViewLoaded else { return }

        syncLaunchAtLoginUI()

        let manager = LaunchpadHotkeyManager.shared
        recorderControl.shortcut = manager.currentShortcut
        clearHotkeyButton.isEnabled = (manager.currentShortcut != nil)
        updateHotkeyHintLabel()

        let hc = HotCornerManager.shared.config
        hotCornerSwitch.state = hc.isEnabled ? .on : .off
        if let idx = HotCornerPosition.allCases.firstIndex(of: hc.corner) {
            cornerSegment.selectedSegment = idx
        }
        if let idx = HotCornerScreenScope.allCases.firstIndex(of: hc.screenScope) {
            screenScopeSegment.selectedSegment = idx
        }
        updateHotCornerControlsState(enabled: hc.isEnabled)
    }

    private func syncLaunchAtLoginUI(customError: String? = nil) {
        let status = LaunchAtLoginManager.status
        launchAtLoginSwitch.state = (status == .enabled) ? .on : .off
        if let customError {
            launchAtLoginSubtitleLabel.stringValue = customError
            launchAtLoginSubtitleLabel.textColor = .systemOrange
            return
        }
        switch status {
        case .enabled:
            launchAtLoginSubtitleLabel.stringValue = "登录 macOS 时静默常驻后台并预加载图标缓存，不自动弹出全屏启动台。"
            launchAtLoginSubtitleLabel.textColor = .secondaryLabelColor
        case .requiresApproval:
            launchAtLoginSubtitleLabel.stringValue = "已提交注册，请前往「系统设置 → 通用 → 登录项与扩展」允许 PurePad 开机自启。"
            launchAtLoginSubtitleLabel.textColor = .systemOrange
        default:
            launchAtLoginSubtitleLabel.stringValue = "开启后登录系统时静默常驻后台并预加载图标，不自动弹出全屏启动台。"
            launchAtLoginSubtitleLabel.textColor = .secondaryLabelColor
        }
    }

    private func updateHotkeyHintLabel(customWarning: String? = nil) {
        if let customWarning {
            hotkeyHintLabel.stringValue = customWarning
            hotkeyHintLabel.textColor = .systemOrange
            return
        }
        let manager = LaunchpadHotkeyManager.shared
        if let shortcut = manager.currentShortcut {
            if manager.lastRegistrationSucceeded {
                hotkeyHintLabel.stringValue = "全局热键 \(shortcut.displayString) 已生效，按下可切换 PurePad 启动台显示/隐藏（无需辅助功能权限）。"
                hotkeyHintLabel.textColor = .secondaryLabelColor
            } else {
                hotkeyHintLabel.stringValue = "快捷键 \(shortcut.displayString) 可能已被其他应用占用，请点击录制框更换组合键。"
                hotkeyHintLabel.textColor = .systemOrange
            }
        } else {
            hotkeyHintLabel.stringValue = "默认留空（未设置时不注册全局热键）。点击上方录制框按组合键即可启用。"
            hotkeyHintLabel.textColor = .secondaryLabelColor
        }
    }

    private func updateHotCornerControlsState(enabled: Bool) {
        cornerSegment.isEnabled = enabled
        screenScopeSegment.isEnabled = enabled
        hotCornerNoticeCard.isHidden = !enabled
    }

    private func buildUI() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let cardWidthOffset: CGFloat = -40

        // 0. Launch at Login (General)
        let generalCard = makeLaunchAtLoginCard()
        stack.addArrangedSubview(generalCard)
        generalCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 1. Launchpad Global Hotkey
        let hotkeyHeader = makeHeader("启动台呼出快捷键")
        stack.addArrangedSubview(hotkeyHeader)
        stack.setCustomSpacing(5, after: hotkeyHeader)

        let hotkeyCard = makeHotkeyCard()
        stack.addArrangedSubview(hotkeyCard)
        hotkeyCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2. Invisible Hot Corner
        let hcHeader = makeHeader("隐形触发角")
        stack.addArrangedSubview(hcHeader)
        stack.setCustomSpacing(5, after: hcHeader)

        let hcCard = makeHotCornerCard()
        stack.addArrangedSubview(hcCard)
        hcCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2B. Conflict avoidance hint (shown when Hot Corner is enabled)
        configureHotCornerNoticeCard()
        stack.addArrangedSubview(hotCornerNoticeCard)
        hotCornerNoticeCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 3. Tips Card
        let tipsHeader = makeHeader("网格效率操作")
        stack.addArrangedSubview(tipsHeader)
        stack.setCustomSpacing(5, after: tipsHeader)

        let tipsCard = makeTipsCard()
        stack.addArrangedSubview(tipsCard)
        tipsCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 4. Reset Section (bottommost, guarded by two-step NSAlert confirmation)
        let resetHeader = makeHeader("重置")
        stack.addArrangedSubview(resetHeader)
        stack.setCustomSpacing(5, after: resetHeader)

        let resetCard = makeResetLayoutCard()
        stack.addArrangedSubview(resetCard)
        resetCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true
    }

    private func makeResetLayoutCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "恢复默认布局")
        titleLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleLabel)

        let subLabel = NSTextField(labelWithString: "清空所有自定义排序和文件夹，恢复默认排列且无法撤销")
        subLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        subLabel.textColor = .secondaryLabelColor
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(subLabel)

        let resetButton = NSButton(title: "恢复默认布局…", target: self, action: #selector(handleResetLayoutClicked))
        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small
        resetButton.contentTintColor = .systemRed
        resetButton.attributedTitle = NSAttributedString(
            string: "恢复默认布局…",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.systemRed
            ]
        )
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resetButton)

        NSLayoutConstraint.activate([
            resetButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            resetButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: resetButton.leadingAnchor, constant: -10),

            subLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subLabel.trailingAnchor.constraint(lessThanOrEqualTo: resetButton.leadingAnchor, constant: -10),
            subLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
        ])

        return card
    }

    @objc private func handleResetLayoutClicked() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确定要恢复默认布局吗？"
        alert.informativeText = "将清空所有自定义排序和文件夹，恢复默认排列且无法撤销。"
        // First button is the default Return-key action ("取消") to prevent accidental resets
        alert.addButton(withTitle: "取消")
        let confirmButton = alert.addButton(withTitle: "恢复默认")
        confirmButton.hasDestructiveAction = true

        if let hostWindow = view.window {
            alert.beginSheetModal(for: hostWindow) { [weak self] response in
                if response == .alertSecondButtonReturn {
                    self?.onResetLayout?()
                }
            }
        } else {
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                onResetLayout?()
            }
        }
    }

    private func makeLaunchAtLoginCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: "power.circle", accessibilityDescription: "开机自动启动") {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14.0, weight: .medium))
        }
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: "开机自动启动")
        titleLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleLabel)

        launchAtLoginSubtitleLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        launchAtLoginSubtitleLabel.textColor = .secondaryLabelColor
        launchAtLoginSubtitleLabel.lineBreakMode = .byWordWrapping
        launchAtLoginSubtitleLabel.maximumNumberOfLines = 2
        launchAtLoginSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(launchAtLoginSubtitleLabel)

        launchAtLoginSwitch.controlSize = .small
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(handleLaunchAtLoginToggle(_:))
        launchAtLoginSwitch.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(launchAtLoginSwitch)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),

            launchAtLoginSwitch.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            launchAtLoginSwitch.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: launchAtLoginSwitch.leadingAnchor, constant: -10),

            launchAtLoginSubtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            launchAtLoginSubtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            launchAtLoginSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: launchAtLoginSwitch.leadingAnchor, constant: -10),
            launchAtLoginSubtitleLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
        ])

        return card
    }

    @objc private func handleLaunchAtLoginToggle(_ sender: NSSwitch) {
        let wantEnabled = (sender.state == .on)
        do {
            try LaunchAtLoginManager.setEnabled(wantEnabled)
            syncLaunchAtLoginUI()
        } catch {
            syncLaunchAtLoginUI(customError: "无法更改开机自启状态（请将 PurePad.app 拖入「应用程序」文件夹后重试）：\(error.localizedDescription)")
        }
    }

    private func makeHotkeyCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let rowTitle = NSTextField(labelWithString: "显示 / 隐藏启动台")
        rowTitle.font = NSFont.systemFont(ofSize: 13.0, weight: .medium)
        rowTitle.textColor = .labelColor
        rowTitle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rowTitle)

        recorderControl.translatesAutoresizingMaskIntoConstraints = false
        recorderControl.onRecordingStateChanged = { isRecording in
            LaunchpadHotkeyManager.shared.setPaused(isRecording)
            ScreenshotHotkeyManager.shared.setPaused(isRecording)
        }
        recorderControl.onShortcutRecorded = { [weak self] newShortcut in
            guard let self else { return }
            if let shotShortcut = ScreenshotHotkeyManager.shared.currentShortcut, shotShortcut == newShortcut {
                self.recorderControl.shortcut = LaunchpadHotkeyManager.shared.currentShortcut
                self.clearHotkeyButton.isEnabled = (LaunchpadHotkeyManager.shared.currentShortcut != nil)
                self.updateHotkeyHintLabel(customWarning: "快捷键 \(newShortcut.displayString) 已分配给截图功能，请更换组合键。")
                return
            }
            _ = LaunchpadHotkeyManager.shared.updateShortcut(newShortcut)
            self.clearHotkeyButton.isEnabled = true
            self.updateHotkeyHintLabel()
        }
        card.addSubview(recorderControl)

        clearHotkeyButton.title = "清除"
        clearHotkeyButton.bezelStyle = .rounded
        clearHotkeyButton.controlSize = .small
        clearHotkeyButton.target = self
        clearHotkeyButton.action = #selector(handleClearLaunchpadShortcut)
        clearHotkeyButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(clearHotkeyButton)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(sep)

        hotkeyHintLabel.font = NSFont.systemFont(ofSize: 11.5)
        hotkeyHintLabel.textColor = .secondaryLabelColor
        hotkeyHintLabel.lineBreakMode = .byWordWrapping
        hotkeyHintLabel.maximumNumberOfLines = 2
        hotkeyHintLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(hotkeyHintLabel)

        NSLayoutConstraint.activate([
            rowTitle.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            rowTitle.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),

            clearHotkeyButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            clearHotkeyButton.centerYAnchor.constraint(equalTo: rowTitle.centerYAnchor),

            recorderControl.trailingAnchor.constraint(equalTo: clearHotkeyButton.leadingAnchor, constant: -8),
            recorderControl.centerYAnchor.constraint(equalTo: rowTitle.centerYAnchor),
            recorderControl.widthAnchor.constraint(equalToConstant: 158),
            recorderControl.heightAnchor.constraint(equalToConstant: 28),

            sep.topAnchor.constraint(equalTo: recorderControl.bottomAnchor, constant: 11),
            sep.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            sep.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            hotkeyHintLabel.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
            hotkeyHintLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            hotkeyHintLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            hotkeyHintLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])

        return card
    }

    private func makeHotCornerCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rowsStack)

        NSLayoutConstraint.activate([
            rowsStack.topAnchor.constraint(equalTo: card.topAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])

        // Row 1: Enable switch
        let toggleRow = NSView()
        toggleRow.translatesAutoresizingMaskIntoConstraints = false

        let toggleTitle = NSTextField(labelWithString: "鼠标移至屏幕角落自动唤出启动台")
        toggleTitle.font = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        toggleTitle.textColor = .labelColor
        toggleTitle.translatesAutoresizingMaskIntoConstraints = false
        toggleRow.addSubview(toggleTitle)

        let toggleSub = NSTextField(labelWithString: "在选定角落放置 5×5pt 透明感应区，停留约 0.15 秒即可无感唤出")
        toggleSub.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        toggleSub.textColor = .secondaryLabelColor
        toggleSub.translatesAutoresizingMaskIntoConstraints = false
        toggleRow.addSubview(toggleSub)

        hotCornerSwitch.controlSize = .small
        hotCornerSwitch.target = self
        hotCornerSwitch.action = #selector(handleHotCornerChanged)
        hotCornerSwitch.translatesAutoresizingMaskIntoConstraints = false
        toggleRow.addSubview(hotCornerSwitch)

        NSLayoutConstraint.activate([
            hotCornerSwitch.trailingAnchor.constraint(equalTo: toggleRow.trailingAnchor, constant: -14),
            hotCornerSwitch.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),

            toggleTitle.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor, constant: 14),
            toggleTitle.topAnchor.constraint(equalTo: toggleRow.topAnchor, constant: 9),
            toggleTitle.trailingAnchor.constraint(lessThanOrEqualTo: hotCornerSwitch.leadingAnchor, constant: -10),

            toggleSub.leadingAnchor.constraint(equalTo: toggleTitle.leadingAnchor),
            toggleSub.topAnchor.constraint(equalTo: toggleTitle.bottomAnchor, constant: 2),
            toggleSub.trailingAnchor.constraint(lessThanOrEqualTo: hotCornerSwitch.leadingAnchor, constant: -10),
            toggleSub.bottomAnchor.constraint(equalTo: toggleRow.bottomAnchor, constant: -9)
        ])
        rowsStack.addArrangedSubview(toggleRow)
        toggleRow.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true

        let sep1 = NSBox()
        sep1.boxType = .separator
        sep1.translatesAutoresizingMaskIntoConstraints = false
        rowsStack.addArrangedSubview(sep1)
        sep1.widthAnchor.constraint(equalTo: rowsStack.widthAnchor, constant: -28).isActive = true

        // Row 2: Corner selection
        let cornerRow = NSView()
        cornerRow.translatesAutoresizingMaskIntoConstraints = false

        let cornerLabel = NSTextField(labelWithString: "触发角落")
        cornerLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        cornerLabel.textColor = .labelColor
        cornerLabel.translatesAutoresizingMaskIntoConstraints = false
        cornerRow.addSubview(cornerLabel)

        cornerSegment.segmentCount = HotCornerPosition.allCases.count
        cornerSegment.trackingMode = .selectOne
        cornerSegment.segmentStyle = .rounded
        cornerSegment.controlSize = .small
        for (i, pos) in HotCornerPosition.allCases.enumerated() {
            cornerSegment.setLabel(pos.displayTitle, forSegment: i)
            cornerSegment.setWidth(56, forSegment: i)
        }
        cornerSegment.target = self
        cornerSegment.action = #selector(handleHotCornerChanged)
        cornerSegment.translatesAutoresizingMaskIntoConstraints = false
        cornerRow.addSubview(cornerSegment)

        NSLayoutConstraint.activate([
            cornerRow.heightAnchor.constraint(equalToConstant: 38),
            cornerLabel.leadingAnchor.constraint(equalTo: cornerRow.leadingAnchor, constant: 14),
            cornerLabel.centerYAnchor.constraint(equalTo: cornerRow.centerYAnchor),
            cornerSegment.trailingAnchor.constraint(equalTo: cornerRow.trailingAnchor, constant: -14),
            cornerSegment.centerYAnchor.constraint(equalTo: cornerRow.centerYAnchor)
        ])
        rowsStack.addArrangedSubview(cornerRow)
        cornerRow.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true

        let sep2 = NSBox()
        sep2.boxType = .separator
        sep2.translatesAutoresizingMaskIntoConstraints = false
        rowsStack.addArrangedSubview(sep2)
        sep2.widthAnchor.constraint(equalTo: rowsStack.widthAnchor, constant: -28).isActive = true

        // Row 3: Screen scope
        let scopeRow = NSView()
        scopeRow.translatesAutoresizingMaskIntoConstraints = false

        let scopeLabel = NSTextField(labelWithString: "生效屏幕")
        scopeLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        scopeLabel.textColor = .labelColor
        scopeLabel.translatesAutoresizingMaskIntoConstraints = false
        scopeRow.addSubview(scopeLabel)

        screenScopeSegment.segmentCount = HotCornerScreenScope.allCases.count
        screenScopeSegment.trackingMode = .selectOne
        screenScopeSegment.segmentStyle = .rounded
        screenScopeSegment.controlSize = .small
        for (i, scope) in HotCornerScreenScope.allCases.enumerated() {
            screenScopeSegment.setLabel(scope.displayTitle, forSegment: i)
            screenScopeSegment.setWidth(88, forSegment: i)
        }
        screenScopeSegment.target = self
        screenScopeSegment.action = #selector(handleHotCornerChanged)
        screenScopeSegment.translatesAutoresizingMaskIntoConstraints = false
        scopeRow.addSubview(screenScopeSegment)

        NSLayoutConstraint.activate([
            scopeRow.heightAnchor.constraint(equalToConstant: 38),
            scopeLabel.leadingAnchor.constraint(equalTo: scopeRow.leadingAnchor, constant: 14),
            scopeLabel.centerYAnchor.constraint(equalTo: scopeRow.centerYAnchor),
            screenScopeSegment.trailingAnchor.constraint(equalTo: scopeRow.trailingAnchor, constant: -14),
            screenScopeSegment.centerYAnchor.constraint(equalTo: scopeRow.centerYAnchor)
        ])
        rowsStack.addArrangedSubview(scopeRow)
        scopeRow.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true

        return card
    }

    private func configureHotCornerNoticeCard() {
        hotCornerNoticeCard.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        if let sym = NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: "提示") {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        iconView.contentTintColor = .controlAccentColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        hotCornerNoticeCard.addSubview(iconView)

        let tipLabel = NSTextField(wrappingLabelWithString: "请前往「系统设置 → 桌面与程序坞 → 触发角」将同一角落设为无，避免与系统触发角冲突。")
        tipLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        tipLabel.textColor = .secondaryLabelColor
        tipLabel.maximumNumberOfLines = 2
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        hotCornerNoticeCard.addSubview(tipLabel)

        let openBtn = NSButton(title: "前往系统设置…", target: self, action: #selector(handleOpenHotCornerSettings))
        openBtn.bezelStyle = .rounded
        openBtn.controlSize = .small
        openBtn.translatesAutoresizingMaskIntoConstraints = false
        hotCornerNoticeCard.addSubview(openBtn)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: hotCornerNoticeCard.leadingAnchor, constant: 13),
            iconView.centerYAnchor.constraint(equalTo: hotCornerNoticeCard.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            openBtn.trailingAnchor.constraint(equalTo: hotCornerNoticeCard.trailingAnchor, constant: -12),
            openBtn.centerYAnchor.constraint(equalTo: hotCornerNoticeCard.centerYAnchor),

            tipLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            tipLabel.trailingAnchor.constraint(lessThanOrEqualTo: openBtn.leadingAnchor, constant: -10),
            tipLabel.topAnchor.constraint(equalTo: hotCornerNoticeCard.topAnchor, constant: 9),
            tipLabel.bottomAnchor.constraint(equalTo: hotCornerNoticeCard.bottomAnchor, constant: -9)
        ])
    }

    private func makeTipsCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let lines: [(String, String)] = [
            ("拖入程序坞", "拖着任意应用图标移入底部程序坞区域，松手即可固定到 Dock"),
            ("隐藏与恢复", "右键图标可隐藏应用（顶部搜索仍可搜到），在「... → 已隐藏的应用」随时恢复"),
            ("批量多选", "按住 ⌘ 单击或右键进入批量选择模式，支持空白处拉框多选、批量建文件夹与批量隐藏"),
            ("解散文件夹", "右键文件夹可一键解散并将内部应用按原顺序释放回网格")
        ]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])

        for (title, detail) in lines {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 10

            let keyLabel = NSTextField(labelWithString: title)
            keyLabel.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
            keyLabel.textColor = .labelColor
            keyLabel.translatesAutoresizingMaskIntoConstraints = false
            keyLabel.widthAnchor.constraint(equalToConstant: 74).isActive = true

            let descLabel = NSTextField(wrappingLabelWithString: detail)
            descLabel.font = NSFont.systemFont(ofSize: 11.5)
            descLabel.textColor = .secondaryLabelColor
            descLabel.maximumNumberOfLines = 2

            row.addArrangedSubview(keyLabel)
            row.addArrangedSubview(descLabel)
            stack.addArrangedSubview(row)
        }

        return card
    }

    private func makeHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    @objc private func handleClearLaunchpadShortcut() {
        recorderControl.cancelRecording()
        recorderControl.shortcut = nil
        clearHotkeyButton.isEnabled = false
        _ = LaunchpadHotkeyManager.shared.updateShortcut(nil)
        updateHotkeyHintLabel()
    }

    @objc private func handleHotCornerChanged() {
        let enabled = (hotCornerSwitch.state == .on)
        let cornerIdx = max(0, min(cornerSegment.selectedSegment, HotCornerPosition.allCases.count - 1))
        let scopeIdx = max(0, min(screenScopeSegment.selectedSegment, HotCornerScreenScope.allCases.count - 1))
        let newConfig = HotCornerConfig(
            isEnabled: enabled,
            corner: HotCornerPosition.allCases[cornerIdx],
            screenScope: HotCornerScreenScope.allCases[scopeIdx]
        )
        updateHotCornerControlsState(enabled: enabled)
        HotCornerManager.shared.updateConfig(newConfig)
    }

    @objc private func handleOpenHotCornerSettings() {
        HotCornerManager.openSystemHotCornerSettings()
    }
}

// MARK: - Interactive Shortcut Recorder Control

@MainActor
private final class ShortcutRecorderControl: NSView {
    var onShortcutRecorded: ((ScreenshotShortcut) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?

    var shortcut: ScreenshotShortcut? {
        didSet { updateDisplay() }
    }

    var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                cancelRecording()
            }
            updateDisplay()
        }
    }

    private var isRecording = false
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7.0
        layer?.borderWidth = 1.0

        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateDisplay()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if isRecording {
            cancelRecording()
        } else {
            beginRecording()
        }
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            cancelRecording()
        }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        if event.keyCode == 53 { // Esc cancels recording
            cancelRecording()
            return
        }

        if ScreenshotShortcut.isModifierOnlyKeyCode(event.keyCode) {
            return
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let carbonMods = ScreenshotShortcut.carbonModifiers(from: mods)

        // Require at least one modifier key (or a Function key F1–F12) so normal typing isn't stolen globally
        let isFunctionKey = (event.keyCode == 122 || event.keyCode == 120 || event.keyCode == 99 ||
                             event.keyCode == 118 || event.keyCode == 96 || event.keyCode == 97 ||
                             event.keyCode == 98 || event.keyCode == 100 || event.keyCode == 101 ||
                             event.keyCode == 109 || event.keyCode == 103 || event.keyCode == 111)
        guard carbonMods != 0 || isFunctionKey else {
            NSSound.beep()
            return
        }

        let recorded = ScreenshotShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
        shortcut = recorded
        isRecording = false
        onRecordingStateChanged?(false)
        updateDisplay()
        onShortcutRecorded?(recorded)
        window?.makeFirstResponder(nil)
    }

    func beginRecording() {
        isRecording = true
        window?.makeFirstResponder(self)
        onRecordingStateChanged?(true)
        updateDisplay()
    }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false
        onRecordingStateChanged?(false)
        updateDisplay()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDisplay()
    }

    private func updateDisplay() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isRecording {
                label.stringValue = "请按下组合键…"
                label.textColor = .controlAccentColor
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
                layer?.borderColor = NSColor.controlAccentColor.cgColor
            } else if let shortcut {
                label.stringValue = shortcut.displayString
                label.textColor = .labelColor
                layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.04)).cgColor
                layer?.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.12)).cgColor
            } else {
                label.stringValue = "点击录制快捷键"
                label.textColor = .secondaryLabelColor
                layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.03)).cgColor
                layer?.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
            }
        }
    }
}
