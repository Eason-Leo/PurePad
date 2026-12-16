import AppKit
import FinderSync
import SharedFinderMenu

/// Native macOS 26/27 Settings window featuring toolbar tabs ("右键菜单" and "截图").
@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    private static let finderMenuTabID = NSToolbarItem.Identifier("finderMenuTab")
    private static let screenshotTabID = NSToolbarItem.Identifier("screenshotTab")

    var onTestScreenshot: (() -> Void)? {
        didSet {
            screenshotVC.onTestScreenshot = onTestScreenshot
        }
    }

    private let finderMenuVC = FinderMenuSettingsViewController()
    private let screenshotVC = ScreenshotSettingsViewController()

    init() {
        // Sized so every control including the bottom directory buttons fits cleanly without scrolling
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 625),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "右键菜单"
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "PurePadSettingsToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = Self.finderMenuTabID
        window.toolbar = toolbar

        window.contentViewController = finderMenuVC
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showSettings(appearance: NSAppearance?) {
        window?.appearance = appearance
        finderMenuVC.refreshExtensionStatus()
        finderMenuVC.reloadFromDisk()
        screenshotVC.refreshStatus()
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        finderMenuVC.refreshExtensionStatus()
        screenshotVC.refreshStatus()
    }

    func windowWillClose(_ notification: Notification) {
        screenshotVC.stopRecordingIfNeeded()
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.finderMenuTabID, Self.screenshotTabID]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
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

    @objc private func selectFinderMenuTab() {
        screenshotVC.stopRecordingIfNeeded()
        window?.title = "右键菜单"
        window?.contentViewController = finderMenuVC
        resizeWindowContent(height: 625)
    }

    @objc private func selectScreenshotTab() {
        screenshotVC.refreshStatus()
        window?.title = "截图"
        window?.contentViewController = screenshotVC
        resizeWindowContent(height: 460)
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

    private let statusDotView = NSView()
    private let statusTitleLabel = NSTextField(labelWithString: "")
    private let statusSubtitleLabel = NSTextField(labelWithString: "")

    private var templateSwitches: [NewFileTemplateKind: NSSwitch] = [:]
    private let flattenMenuSwitch = NSSwitch()
    private let copyPathSwitch = NSSwitch()

    private let tableView = NSTableView()
    private let removeButton = NSButton()

    override func loadView() {
        let root = AppearanceSyncRootView(frame: NSRect(x: 0, y: 0, width: 560, height: 625))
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
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 14, right: 20)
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

        // 1. Extension Status & One-Click System Settings Card
        let statusCard = makeStatusCard()
        stack.addArrangedSubview(statusCard)
        statusCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2. "新建文件" Formats Section
        let formatsHeader = makeSectionHeader("「新建文件」格式与展示方式")
        stack.addArrangedSubview(formatsHeader)
        stack.setCustomSpacing(5, after: formatsHeader)

        let formatsCard = makeCardContainer()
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
        stack.setCustomSpacing(5, after: actionHeader)

        let actionCard = makeCardContainer()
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
        stack.setCustomSpacing(5, after: dirHeader)

        let dirCard = makeDirectoriesCard()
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

        let addButton = NSButton(title: "添加目录…", target: self, action: #selector(handleAddDirectory))
        addButton.bezelStyle = .rounded
        addButton.controlSize = .small
        addButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(addButton)

        removeButton.title = "移除"
        removeButton.bezelStyle = .rounded
        removeButton.controlSize = .small
        removeButton.target = self
        removeButton.action = #selector(handleRemoveDirectory)
        removeButton.isEnabled = false
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(removeButton)

        let resetButton = NSButton(title: "恢复默认", target: self, action: #selector(handleResetDirectories))
        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resetButton)

        NSLayoutConstraint.activate([
            tableScroll.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            tableScroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            tableScroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6),
            tableScroll.heightAnchor.constraint(equalToConstant: 86),

            sep.topAnchor.constraint(equalTo: tableScroll.bottomAnchor, constant: 4),
            sep.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: card.trailingAnchor),

            addButton.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 7),
            addButton.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            addButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -7),

            removeButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            removeButton.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 8),

            resetButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            resetButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12)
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
        for kind in NewFileTemplateKind.allCases {
            templateSwitches[kind]?.state = config.isEnabled(kind) ? .on : .off
        }
        flattenMenuSwitch.state = config.flattenNewFileMenu ? .on : .off
        copyPathSwitch.state = config.enableCopyPath ? .on : .off
        tableView.reloadData()
        removeButton.isEnabled = tableView.selectedRow >= 0
    }

    private func commitConfig() {
        config.saveAndNotify()
    }

    // MARK: - Actions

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
        removeButton.isEnabled = tableView.selectedRow >= 0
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

    private let permDotView = NSView()
    private let permTitleLabel = NSTextField(labelWithString: "")
    private let permSubtitleLabel = NSTextField(labelWithString: "")

    private let recorderControl = ShortcutRecorderControl()
    private let hotkeyHintLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let root = AppearanceSyncRootView(frame: NSRect(x: 0, y: 0, width: 560, height: 460))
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
        hasScreenRecordingPermission = ScreenCaptureService.hasScreenRecordingPermission
        updatePermissionDotColor()
        if hasScreenRecordingPermission {
            permTitleLabel.stringValue = "屏幕录制权限已授权"
            permSubtitleLabel.stringValue = "随时按下全局快捷键即可定格多显示器 Retina 画面进行标注与置顶贴图。"
        } else {
            permTitleLabel.stringValue = "尚未授予「屏幕录制」权限"
            permSubtitleLabel.stringValue = "首次截图时会弹窗引导，也可点右侧按钮提前前往「系统设置 → 录屏与系统录音」开启。"
        }

        recorderControl.shortcut = ScreenshotHotkeyManager.shared.currentShortcut
        updateHotkeyHintLabel()
    }

    private func updatePermissionDotColor() {
        guard isViewLoaded else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            permDotView.layer?.backgroundColor = (hasScreenRecordingPermission ? NSColor.systemGreen : NSColor.systemOrange).cgColor
        }
    }

    private func updateHotkeyHintLabel() {
        let manager = ScreenshotHotkeyManager.shared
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
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let cardWidthOffset: CGFloat = -40

        // 1. Screen Recording Permission Status Card
        let permCard = makePermissionCard()
        stack.addArrangedSubview(permCard)
        permCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 2. Global Hotkey Recorder Section
        let hotkeyHeader = makeHeader("全局截图快捷键")
        stack.addArrangedSubview(hotkeyHeader)
        stack.setCustomSpacing(6, after: hotkeyHeader)

        let hotkeyCard = makeHotkeyCard()
        stack.addArrangedSubview(hotkeyCard)
        hotkeyCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true

        // 3. Usage Tips Card
        let tipsHeader = makeHeader("快捷操作说明")
        stack.addArrangedSubview(tipsHeader)
        stack.setCustomSpacing(6, after: tipsHeader)

        let tipsCard = makeTipsCard()
        stack.addArrangedSubview(tipsCard)
        tipsCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: cardWidthOffset).isActive = true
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

        let openBtn = NSButton(title: "前往系统设置…", target: self, action: #selector(handleOpenScreenRecordingSettings))
        openBtn.bezelStyle = .rounded
        openBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(openBtn)

        NSLayoutConstraint.activate([
            permDotView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            permDotView.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            permDotView.widthAnchor.constraint(equalToConstant: 10),
            permDotView.heightAnchor.constraint(equalToConstant: 10),

            openBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            openBtn.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            permTitleLabel.leadingAnchor.constraint(equalTo: permDotView.trailingAnchor, constant: 10),
            permTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openBtn.leadingAnchor, constant: -12),
            permTitleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),

            permSubtitleLabel.leadingAnchor.constraint(equalTo: permTitleLabel.leadingAnchor),
            permSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openBtn.leadingAnchor, constant: -12),
            permSubtitleLabel.topAnchor.constraint(equalTo: permTitleLabel.bottomAnchor, constant: 3),
            permSubtitleLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11)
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
        }
        recorderControl.onShortcutRecorded = { [weak self] newShortcut in
            _ = ScreenshotHotkeyManager.shared.updateShortcut(newShortcut)
            self?.updateHotkeyHintLabel()
        }
        card.addSubview(recorderControl)

        let clearBtn = NSButton(title: "清除", target: self, action: #selector(handleClearShortcut))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        clearBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(clearBtn)

        let resetBtn = NSButton(title: "恢复默认 (⌥A)", target: self, action: #selector(handleResetShortcut))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resetBtn)

        let testBtn = NSButton(title: "立即测试截图", target: self, action: #selector(handleTestScreenshot))
        testBtn.bezelStyle = .rounded
        testBtn.controlSize = .small
        testBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(testBtn)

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
            rowTitle.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),

            recorderControl.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            recorderControl.centerYAnchor.constraint(equalTo: rowTitle.centerYAnchor),
            recorderControl.widthAnchor.constraint(equalToConstant: 168),
            recorderControl.heightAnchor.constraint(equalToConstant: 28),

            sep.topAnchor.constraint(equalTo: recorderControl.bottomAnchor, constant: 12),
            sep.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            sep.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            hotkeyHintLabel.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 9),
            hotkeyHintLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            hotkeyHintLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            clearBtn.topAnchor.constraint(equalTo: hotkeyHintLabel.bottomAnchor, constant: 10),
            clearBtn.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            clearBtn.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11),

            resetBtn.centerYAnchor.constraint(equalTo: clearBtn.centerYAnchor),
            resetBtn.leadingAnchor.constraint(equalTo: clearBtn.trailingAnchor, constant: 8),

            testBtn.centerYAnchor.constraint(equalTo: clearBtn.centerYAnchor),
            testBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14)
        ])

        return card
    }

    private func makeTipsCard() -> NSView {
        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let lines: [(String, String)] = [
            ("选区与微调", "拖拽框选后可拖动 8 个控制点调整范围；方框/画圈按住 Shift 锁定正方形/正圆"),
            ("标注与文字", "6 种工具 + 6 色 + 3 档粗细/马赛克颗粒；写字时按 Enter 仅确认文字，⌘Z / ⌘⇧Z 撤销重做"),
            ("完成与贴图", "Enter 完成并置顶前台（同时复制），⌘C 仅复制，⌘S 保存 PNG，Esc 取消"),
            ("悬浮贴图操作", "支持多张并存，左键拖拽移动、滚轮/双指缩放、悬停浮现工具条、选中按 Esc 关闭")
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

// MARK: - Interactive Shortcut Recorder Control

@MainActor
private final class ShortcutRecorderControl: NSView {
    var onShortcutRecorded: ((ScreenshotShortcut) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?

    var shortcut: ScreenshotShortcut? {
        didSet { updateDisplay() }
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

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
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
