import AppKit
import Foundation
import SharedFinderMenu

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum PresentationState {
        case hidden
        case showing
        case shown
        case hiding
    }

    private let appScanner = AppScanner()
    private let iconCache = IconCache(pixelSize: 256)
    private let wallpaperManager = WallpaperManager()
    private let layoutPersistence = LayoutPersistence()
    private let hiddenAppsPersistence = HiddenAppsPersistence()
    private let screenshotCoordinator = ScreenshotCoordinator()
    private var directoryWatcher: AppDirectoryWatcher?

    private var allScannedApps: [AppItem] = []
    private var hiddenAppIDs = Set<String>()
    private var currentLayout = LaunchpadLayout(pages: [[]])
    private var currentAppearanceMode = AppearanceMode.loadSaved()
    private var window: LaunchpadWindow?
    private var viewController: LaunchpadViewController?

    private var presentationState: PresentationState = .hidden
    private var isVisible: Bool = false
    private var isAnimating: Bool = false
    private var transitionToken: Int = 0
    private var hasCompletedInitialBootstrap = false
    private var launchedSilentlyAtLogin = false
    private var lastShowTimestamp: TimeInterval = 0
    private var isDockDragActive = false
    private var systemAppearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        launchedSilentlyAtLogin = LaunchAtLoginManager.isLaunchedSilentlyAtLogin()
        // Ensure shared Finder Sync config exists on disk right away so the extension can read defaults
        if !FileManager.default.fileExists(atPath: FinderMenuConfig.sharedConfigURL().path) {
            FinderMenuConfig().saveAndNotify()
        }
        hiddenAppIDs = hiddenAppsPersistence.load()
        setupMainMenu()
        setupWindowAndController()
        setupScreenshotCoordinator()
        setupLaunchpadTriggers()
        observeSystemNotifications()
        startDirectoryWatcher()

        Task { @MainActor in
            await bootstrapDataAndPresent()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard hasCompletedInitialBootstrap else { return false }
        guard !screenshotCoordinator.isScreenshotSessionActive else { return false }

        let now = ProcessInfo.processInfo.systemUptime
        if !isVisible || presentationState == .hidden || presentationState == .hiding {
            presentLaunchpad()
        } else if presentationState == .shown && now - lastShowTimestamp >= 0.40 {
            dismissLaunchpad(hideApp: true)
        }
        return false
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard !isDockDragActive else { return }
        let elapsedSinceShow = ProcessInfo.processInfo.systemUptime - lastShowTimestamp
        guard elapsedSinceShow > 0.20 else { return }
        if isVisible || presentationState == .shown || presentationState == .showing {
            dismissLaunchpad(hideApp: false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        directoryWatcher?.stop()
        directoryWatcher = nil
        screenshotCoordinator.teardownActiveSession()
        systemAppearanceObservation?.invalidate()
        systemAppearanceObservation = nil
    }

    // MARK: - Bootstrap & Data Sync

    private func bootstrapDataAndPresent() async {
        let scanner = self.appScanner
        let apps: [AppItem] = await Task.detached(priority: .userInitiated) {
            scanner.scanApplications()
        }.value

        allScannedApps = apps
        let visibleApps = apps.filter { !hiddenAppIDs.contains($0.id) }
        let persistence = self.layoutPersistence
        let persistedLayout: LaunchpadLayout = await Task.detached(priority: .userInitiated) {
            persistence.loadAndReconcile(scannedApps: visibleApps)
        }.value
        currentLayout = persistedLayout

        // Preload first page icons (including apps inside folders on page 1) immediately
        var firstPageApps: [AppItem] = []
        if let firstPage = persistedLayout.pages.first {
            for entry in firstPage {
                switch entry {
                case .app(let app):
                    firstPageApps.append(app)
                case .folder(let folder):
                    firstPageApps.append(contentsOf: folder.apps.prefix(9))
                }
            }
        }
        await iconCache.preload(items: firstPageApps)

        if currentAppearanceMode.isClassicSequoia {
            await refreshClassicWallpaper(for: targetScreen(), forceReload: false)
        }

        viewController?.setSearchableApps(apps)
        viewController?.setLayout(persistedLayout)

        hasCompletedInitialBootstrap = true
        if launchedSilentlyAtLogin {
            // Silent login launch: remain resident in background without popping up fullscreen Launchpad
            HotCornerManager.shared.ensurePanelsAlive()
        } else {
            presentLaunchpad()
        }

        // Warm remaining icons in background (without evicting page 1)
        let firstPageIDs = Set(firstPageApps.map(\.id))
        let remainingApps = apps.filter { !firstPageIDs.contains($0.id) }
        if !remainingApps.isEmpty {
            await iconCache.preload(items: remainingApps)
            viewController?.refreshIcons()
        }
    }

    private func reloadApplicationsFromDisk(forceRefreshUI: Bool = false) {
        let scanner = self.appScanner
        let persistence = self.layoutPersistence
        Task { @MainActor [weak self] in
            guard let self else { return }
            let apps: [AppItem] = await Task.detached(priority: .utility) {
                scanner.scanApplications()
            }.value
            self.allScannedApps = apps
            self.iconCache.evict(keepingValidIDs: Set(apps.map(\.id)))
            await self.iconCache.preload(items: apps)
            self.viewController?.setSearchableApps(apps)

            let visibleApps = apps.filter { !self.hiddenAppIDs.contains($0.id) }
            let reconciled = persistence.reconcile(currentLayout: self.currentLayout, scannedApps: visibleApps)
            if reconciled != self.currentLayout || forceRefreshUI {
                self.currentLayout = reconciled
                self.viewController?.setLayout(reconciled)
                self.viewController?.refreshIcons()
            }
        }
    }

    private func resetToDefaultLayout() {
        let scanner = self.appScanner
        let persistence = self.layoutPersistence
        Task { @MainActor [weak self] in
            guard let self else { return }
            let apps: [AppItem] = await Task.detached(priority: .userInitiated) {
                scanner.scanApplications()
            }.value
            self.allScannedApps = apps
            await self.iconCache.preload(items: apps)
            self.viewController?.setSearchableApps(apps)
            let visibleApps = apps.filter { !self.hiddenAppIDs.contains($0.id) }
            let fresh = LaunchpadLayout(apps: visibleApps)
            self.currentLayout = fresh
            persistence.saveAsync(fresh)
            self.viewController?.setLayout(fresh)
        }
    }

    // MARK: - Hidden Apps Management

    private func currentHiddenApps() -> [AppItem] {
        allScannedApps
            .filter { hiddenAppIDs.contains($0.id) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func hideApps(_ apps: [AppItem]) {
        let idsToHide = Set(apps.map(\.id))
        guard !idsToHide.isEmpty else { return }
        hiddenAppIDs.formUnion(idsToHide)
        persistHiddenApps()

        currentLayout.removeApps(withIDs: idsToHide)
        persistLayout(currentLayout)
        viewController?.setLayout(currentLayout)
    }

    private func restoreHiddenApp(_ app: AppItem) {
        guard hiddenAppIDs.remove(app.id) != nil else { return }
        persistHiddenApps()

        let visibleApps = allScannedApps.filter { !hiddenAppIDs.contains($0.id) }
        let reconciled = layoutPersistence.reconcile(currentLayout: currentLayout, scannedApps: visibleApps)
        currentLayout = reconciled
        viewController?.setLayout(reconciled)
    }

    private func restoreAllHiddenApps() {
        guard !hiddenAppIDs.isEmpty else { return }
        hiddenAppIDs.removeAll()
        persistHiddenApps()

        let reconciled = layoutPersistence.reconcile(currentLayout: currentLayout, scannedApps: allScannedApps)
        currentLayout = reconciled
        viewController?.setLayout(reconciled)
    }

    private func persistHiddenApps() {
        hiddenAppsPersistence.saveAsync(hiddenAppIDs)
    }

    private func persistLayout(_ layout: LaunchpadLayout) {
        layoutPersistence.saveAsync(layout)
    }

    // MARK: - Instant Present & Hide

    private func presentLaunchpad() {
        guard let window, let viewController else { return }
        guard presentationState != .shown && presentationState != .showing else { return }

        transitionToken += 1
        let token = transitionToken
        presentationState = .showing
        isVisible = true
        isAnimating = true
        lastShowTimestamp = ProcessInfo.processInfo.systemUptime

        // Dynamically detect MacBook Notch display vs External Display & Dock height every time Launchpad opens
        let screen = targetScreen()
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: false)
        }
        viewController.updateForScreen(screen)
        if currentAppearanceMode.isClassicSequoia {
            applyCachedOrLoadClassicWallpaper(for: screen)
        }
        viewController.prepareForInstantShow()

        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        // Force immediate foreground activation so Launchpad becomes Key Window reliably from Dock, Hotkey, or HotCorner
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeMain()

        var didFinishShow = false
        let finishShow: @MainActor () -> Void = { [weak self] in
            guard !didFinishShow else { return }
            didFinishShow = true
            guard let self, self.transitionToken == token, self.presentationState == .showing else { return }
            self.presentationState = .shown
            self.isVisible = true
            self.isAnimating = false
        }

        viewController.animateIn {
            finishShow()
        }
        // Safety fallback so presentation state can never stay locked in .showing
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            finishShow()
        }
    }

    private func dismissLaunchpad(hideApp: Bool, immediate: Bool = false) {
        guard let window, let viewController else { return }
        guard isVisible || presentationState == .shown || presentationState == .showing || window.isVisible else {
            forceResetHiddenState()
            return
        }

        transitionToken += 1
        let token = transitionToken
        presentationState = .hiding
        isAnimating = !immediate
        HotCornerManager.shared.notifyLaunchpadDidHide()

        var didFinishHide = false
        let finalizeHide: @MainActor () -> Void = { [weak self] in
            guard !didFinishHide else { return }
            didFinishHide = true
            guard let self, self.transitionToken == token else { return }

            window.orderOut(nil)
            viewController.resetTransientStateAfterHide()
            self.forceResetHiddenState()
            HotCornerManager.shared.notifyLaunchpadDidHide()

            // Asynchronously hand focus back to the desktop or previous app after ordering out Launchpad.
            // Never call NSApp.hide(nil) while floating pinned screenshots or Settings are open.
            let shouldHideApp = hideApp
                && !self.screenshotCoordinator.hasVisiblePinnedWindows
                && SettingsWindowController.shared.window?.isVisible != true
            if shouldHideApp {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isVisible, !self.isAnimating else { return }
                    guard !self.screenshotCoordinator.hasVisiblePinnedWindows,
                          SettingsWindowController.shared.window?.isVisible != true else { return }
                    NSApp.hide(nil)
                    HotCornerManager.shared.ensurePanelsAlive()
                }
            }
        }

        if immediate {
            finalizeHide()
            return
        }

        viewController.animateOut {
            finalizeHide()
        }
        // Safety fallback so state locks (isVisible / isAnimating) are always reliably cleared
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
            finalizeHide()
        }
    }

    private func forceResetHiddenState() {
        presentationState = .hidden
        isVisible = false
        isAnimating = false
    }

    private func toggleLaunchpadVisibility() {
        guard hasCompletedInitialBootstrap else { return }
        guard !screenshotCoordinator.isScreenshotSessionActive else { return }
        if !isVisible || presentationState == .hidden || presentationState == .hiding {
            presentLaunchpad()
        } else {
            dismissLaunchpad(hideApp: true)
        }
    }

    private func launchApp(_ item: AppItem) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: item.url, configuration: config) { _, _ in }

        dismissLaunchpad(hideApp: true)
    }

    // MARK: - Window, Menu, Watchers

    private func setupWindowAndController() {
        let screen = targetScreen()
        let vc = LaunchpadViewController(iconCache: iconCache, initialScreen: screen)
        vc.onLaunchApp = { [weak self] item in
            self?.launchApp(item)
        }
        vc.onLayoutDidChange = { [weak self] updatedLayout in
            guard let self else { return }
            self.currentLayout = updatedLayout
            self.layoutPersistence.saveAsync(updatedLayout)
        }
        vc.onDismissRequested = { [weak self] in
            self?.dismissLaunchpad(hideApp: true)
        }
        vc.onRefreshAppsRequested = { [weak self] in
            self?.reloadApplicationsFromDisk(forceRefreshUI: true)
        }
        vc.onRevealLayoutFileRequested = { [weak self] in
            guard let self else { return }
            let url = self.layoutPersistence.storageURL
            self.dismissLaunchpad(hideApp: false)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        vc.onSelectAppearanceModeRequested = { [weak self] mode in
            self?.applyAppearanceMode(mode)
        }
        vc.onHideAppsRequested = { [weak self] apps in
            self?.hideApps(apps)
        }
        vc.onRestoreHiddenAppRequested = { [weak self] app in
            self?.restoreHiddenApp(app)
        }
        vc.onRestoreAllHiddenAppsRequested = { [weak self] in
            self?.restoreAllHiddenApps()
        }
        vc.hiddenAppsProvider = { [weak self] in
            self?.currentHiddenApps() ?? []
        }
        vc.onDockDragStateChanged = { [weak self] active in
            self?.isDockDragActive = active
        }
        vc.onOpenSettingsRequested = { [weak self] in
            self?.openSettingsWindow()
        }
        vc.onQuitAppRequested = {
            NSApp.terminate(nil)
        }
        vc.setAppearanceMode(currentAppearanceMode)

        let win = LaunchpadWindow(screen: screen)
        win.appearance = currentAppearanceMode.nsAppearance
        win.contentViewController = vc
        win.setFrame(screen.frame, display: false)
        win.onEscapePressed = { [weak vc] in
            vc?.handleEscapeAction()
        }

        self.viewController = vc
        self.window = win
    }

    private func applyAppearanceMode(_ mode: AppearanceMode) {
        currentAppearanceMode = mode
        mode.save()
        window?.appearance = mode.nsAppearance
        SettingsWindowController.shared.window?.appearance = mode.isClassicSequoia ? nil : mode.nsAppearance
        viewController?.setAppearanceMode(mode)
        if mode.isClassicSequoia {
            applyCachedOrLoadClassicWallpaper(for: targetScreen())
        }
    }

    @objc private func openSettingsWindow() {
        // Immediately order out the fullscreen Launchpad before bringing the singleton Settings window to front
        if isVisible || presentationState == .shown || presentationState == .showing || window?.isVisible == true {
            dismissLaunchpad(hideApp: false, immediate: true)
        }
        let controller = SettingsWindowController.shared
        controller.onTestScreenshot = { [weak self] in
            self?.screenshotCoordinator.beginScreenshot()
        }
        controller.onResetLayout = { [weak self] in
            self?.resetToDefaultLayout()
        }
        let settingsAppearance = currentAppearanceMode.isClassicSequoia ? nil : currentAppearanceMode.nsAppearance
        controller.showSettings(appearance: settingsAppearance)
    }

    private func setupScreenshotCoordinator() {
        screenshotCoordinator.getLaunchpadWindowNumber = { [weak self] in
            self?.window?.windowNumber
        }
        screenshotCoordinator.onWillBeginScreenshot = { [weak self] in
            guard let self else { return }
            if self.isVisible || self.presentationState == .shown || self.presentationState == .showing || self.window?.isVisible == true {
                self.window?.orderOut(nil)
                self.viewController?.resetTransientStateAfterHide()
                self.forceResetHiddenState()
                HotCornerManager.shared.notifyLaunchpadDidHide()
            }
        }
        screenshotCoordinator.startGlobalHotkeyListening()
    }

    private func setupLaunchpadTriggers() {
        LaunchpadHotkeyManager.shared.onHotkeyPressed = { [weak self] in
            self?.toggleLaunchpadVisibility()
        }

        HotCornerManager.shared.canTriggerNow = { [weak self] in
            guard let self else { return false }
            return self.hasCompletedInitialBootstrap
                && !self.isVisible
                && !self.isAnimating
                && self.presentationState == .hidden
                && !self.screenshotCoordinator.isScreenshotSessionActive
        }
        HotCornerManager.shared.onTriggerLaunchpad = { [weak self] in
            self?.presentLaunchpad()
        }
        HotCornerManager.shared.startIfConfigured()
    }

    private func applyCachedOrLoadClassicWallpaper(for screen: NSScreen) {
        let info = wallpaperManager.currentScreenCacheInfo(for: screen)
        if let cached = wallpaperManager.cachedWallpaper(displayID: info.displayID, url: info.url, size: info.size) {
            viewController?.setClassicWallpaperImage(cached)
        } else {
            Task { @MainActor [weak self] in
                await self?.refreshClassicWallpaper(for: screen, forceReload: false)
            }
        }
    }

    private func refreshClassicWallpaper(for screen: NSScreen, forceReload: Bool) async {
        if forceReload {
            wallpaperManager.invalidateAll()
        }
        let info = wallpaperManager.currentScreenCacheInfo(for: screen)
        let img = await wallpaperManager.blurredWallpaper(displayID: info.displayID, url: info.url, size: info.size)
        viewController?.setClassicWallpaperImage(img)
    }

    private func targetScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return underMouse
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    private func startDirectoryWatcher() {
        let watcher = AppDirectoryWatcher { [weak self] in
            Task { @MainActor in
                self?.reloadApplicationsFromDisk()
            }
        }
        watcher.start()
        directoryWatcher = watcher
    }

    private func observeSystemNotifications() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleWallpaperOrSpaceChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleWallpaperOrSpaceChange),
            name: NSNotification.Name("com.apple.desktop"),
            object: nil
        )

        systemAppearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleSystemAppearanceChanged()
            }
        }
    }

    private func handleSystemAppearanceChanged() {
        viewController?.refreshEffectiveAppearance()
    }

    @objc private func handleSystemDidWake() {
        wallpaperManager.invalidateAll()
        if window?.isVisible != true {
            forceResetHiddenState()
        }
        if currentAppearanceMode.isClassicSequoia {
            let screen = targetScreen()
            Task { @MainActor [weak self] in
                await self?.refreshClassicWallpaper(for: screen, forceReload: false)
            }
        }
    }

    @objc private func handleWallpaperOrSpaceChange() {
        wallpaperManager.invalidateAll()
        guard currentAppearanceMode.isClassicSequoia else { return }
        let screen = targetScreen()
        Task { @MainActor [weak self] in
            await self?.refreshClassicWallpaper(for: screen, forceReload: false)
        }
    }

    @objc private func handleScreenParametersChanged() {
        wallpaperManager.invalidateAll()
        let screen = targetScreen()
        if let window {
            window.setFrame(screen.frame, display: presentationState == .shown)
        }
        viewController?.updateForScreen(screen)
        if currentAppearanceMode.isClassicSequoia {
            Task { @MainActor [weak self] in
                await self?.refreshClassicWallpaper(for: screen, forceReload: false)
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "PurePad")
        let settingsMenuItem = NSMenuItem(title: "设置…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsMenuItem.target = self
        appMenu.addItem(settingsMenuItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏 PurePad", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出 PurePad", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }
}
