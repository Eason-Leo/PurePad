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
    private let screenshotCoordinator = ScreenshotCoordinator()
    private var directoryWatcher: AppDirectoryWatcher?

    private var currentLayout = LaunchpadLayout(pages: [[]])
    private var currentAppearanceMode = AppearanceMode.loadSaved()
    private var window: LaunchpadWindow?
    private var viewController: LaunchpadViewController?
    private var settingsWindowController: SettingsWindowController?

    private var presentationState: PresentationState = .hidden
    private var transitionToken: Int = 0
    private var hasCompletedInitialBootstrap = false
    private var lastShowTimestamp: TimeInterval = 0
    private var lastHideTimestamp: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Ensure shared Finder Sync config exists on disk right away so the extension can read defaults
        if !FileManager.default.fileExists(atPath: FinderMenuConfig.sharedConfigURL().path) {
            FinderMenuConfig().saveAndNotify()
        }
        setupMainMenu()
        setupWindowAndController()
        setupScreenshotCoordinator()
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
        switch presentationState {
        case .hidden, .hiding:
            presentLaunchpad()
        case .showing:
            break
        case .shown:
            if now - lastShowTimestamp >= 0.45 {
                dismissLaunchpad(hideApp: true)
            }
        }
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard hasCompletedInitialBootstrap else { return }
        // Don't auto-summon fullscreen Launchpad if user is interacting with Settings, Screenshot, or Pinned floating images
        if settingsWindowController?.window?.isVisible == true
            || screenshotCoordinator.isScreenshotSessionActive
            || screenshotCoordinator.hasVisiblePinnedWindows {
            return
        }
        if presentationState == .hidden {
            let elapsedSinceHide = ProcessInfo.processInfo.systemUptime - lastHideTimestamp
            if elapsedSinceHide > 0.12 {
                presentLaunchpad()
            }
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        let elapsedSinceShow = ProcessInfo.processInfo.systemUptime - lastShowTimestamp
        guard elapsedSinceShow > 0.20 else { return }
        if presentationState == .shown || presentationState == .showing {
            dismissLaunchpad(hideApp: false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Bootstrap & Data Sync

    private func bootstrapDataAndPresent() async {
        let scanner = self.appScanner
        let apps: [AppItem] = await Task.detached(priority: .userInitiated) {
            scanner.scanApplications()
        }.value

        let persistedLayout = layoutPersistence.loadAndReconcile(scannedApps: apps)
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

        viewController?.setLayout(persistedLayout)

        hasCompletedInitialBootstrap = true
        presentLaunchpad()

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
            self.iconCache.evict(keepingValidIDs: Set(apps.map(\.id)))
            await self.iconCache.preload(items: apps)

            let reconciled = persistence.reconcile(currentLayout: self.currentLayout, scannedApps: apps)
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
            await self.iconCache.preload(items: apps)
            let fresh = LaunchpadLayout(apps: apps)
            self.currentLayout = fresh
            persistence.save(fresh)
            self.viewController?.setLayout(fresh)
        }
    }

    // MARK: - Instant Present & Hide

    private func presentLaunchpad() {
        guard let window, let viewController else { return }
        guard presentationState != .shown && presentationState != .showing else { return }

        transitionToken += 1
        let token = transitionToken
        presentationState = .showing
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
        // Guarantee active Key & Main Window on every summon so NSGlassEffectView always renders in active state
        NSApp.activate()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeMain()

        viewController.animateIn { [weak self] in
            guard let self, self.transitionToken == token, self.presentationState == .showing else { return }
            self.presentationState = .shown
        }
    }

    private func dismissLaunchpad(hideApp: Bool) {
        guard let window, let viewController else { return }
        guard presentationState == .shown || presentationState == .showing else { return }

        transitionToken += 1
        let token = transitionToken
        presentationState = .hiding
        lastHideTimestamp = ProcessInfo.processInfo.systemUptime

        viewController.animateOut { [weak self] in
            guard let self, self.transitionToken == token, self.presentationState == .hiding else { return }
            window.orderOut(nil)
            viewController.resetTransientStateAfterHide()
            self.presentationState = .hidden
            self.lastHideTimestamp = ProcessInfo.processInfo.systemUptime
            // Never call NSApp.hide(nil) while floating pinned screenshots are on screen,
            // otherwise macOS would hide the pinned images along with Launchpad.
            if hideApp && !self.screenshotCoordinator.hasVisiblePinnedWindows {
                NSApp.hide(nil)
            }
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
            let persistence = self.layoutPersistence
            Task.detached(priority: .utility) {
                persistence.save(updatedLayout)
            }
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
        vc.onResetLayoutRequested = { [weak self] in
            self?.resetToDefaultLayout()
        }
        vc.onSelectAppearanceModeRequested = { [weak self] mode in
            self?.applyAppearanceMode(mode)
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
        win.onEscapePressed = { [weak self] in
            self?.dismissLaunchpad(hideApp: true)
        }

        self.viewController = vc
        self.window = win
    }

    private func applyAppearanceMode(_ mode: AppearanceMode) {
        currentAppearanceMode = mode
        mode.save()
        window?.appearance = mode.nsAppearance
        settingsWindowController?.window?.appearance = mode.isClassicSequoia ? nil : mode.nsAppearance
        viewController?.setAppearanceMode(mode)
        if mode.isClassicSequoia {
            applyCachedOrLoadClassicWallpaper(for: targetScreen())
        }
    }

    @objc private func openSettingsWindow() {
        // Dismiss fullscreen Launchpad cleanly without hiding the app so Settings stays frontmost
        if presentationState == .shown || presentationState == .showing {
            dismissLaunchpad(hideApp: false)
        }
        if settingsWindowController == nil {
            let controller = SettingsWindowController()
            controller.onTestScreenshot = { [weak self] in
                self?.screenshotCoordinator.beginScreenshot()
            }
            settingsWindowController = controller
        }
        let settingsAppearance = currentAppearanceMode.isClassicSequoia ? nil : currentAppearanceMode.nsAppearance
        settingsWindowController?.showSettings(appearance: settingsAppearance)
    }

    private func setupScreenshotCoordinator() {
        screenshotCoordinator.getLaunchpadWindowNumber = { [weak self] in
            self?.window?.windowNumber
        }
        screenshotCoordinator.onWillBeginScreenshot = { [weak self] in
            guard let self else { return }
            if self.presentationState == .shown || self.presentationState == .showing {
                self.window?.orderOut(nil)
                self.viewController?.resetTransientStateAfterHide()
                self.presentationState = .hidden
                self.lastHideTimestamp = ProcessInfo.processInfo.systemUptime
            }
        }
        screenshotCoordinator.startGlobalHotkeyListening()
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
