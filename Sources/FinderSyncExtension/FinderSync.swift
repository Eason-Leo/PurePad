import AppKit
import FinderSync
import Foundation
import os

@objc(FinderSync)
final class FinderSync: FIFinderSync, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.purepad.app.FinderSync", category: "FinderSync")

    override init() {
        super.init()
        reloadConfigAndSyncDirectories()

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleConfigDidChange),
            name: FinderMenuConfig.didChangeNotification,
            object: nil
        )
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc nonisolated func handleConfigDidChange() {
        reloadConfigAndSyncDirectories()
    }

    private func reloadConfigAndSyncDirectories() {
        let loaded = FinderMenuConfig.load()
        guard loaded.isEnabled else {
            FIFinderSyncController.default().directoryURLs = []
            return
        }
        let urls = loaded.monitoredDirectories
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        FIFinderSyncController.default().directoryURLs = Set(urls)
    }

    // MARK: - Contextual Menu

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let currentConfig = FinderMenuConfig.load()

        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        guard currentConfig.isEnabled else {
            return menu
        }

        switch menuKind {
        case .contextualMenuForContainer, .toolbarItemMenu:
            let enabledTemplates = currentConfig.enabledNewFileKinds
            if !enabledTemplates.isEmpty {
                if currentConfig.flattenNewFileMenu {
                    for kind in enabledTemplates {
                        let item = NSMenuItem(
                            title: kind.flatMenuTitle,
                            action: selector(for: kind),
                            keyEquivalent: ""
                        )
                        item.isEnabled = true
                        if let icon = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: kind.flatMenuTitle) {
                            icon.isTemplate = true
                            item.image = icon
                        }
                        menu.addItem(item)
                    }
                } else {
                    let newFileRoot = NSMenuItem(title: "新建文件", action: nil, keyEquivalent: "")
                    if let icon = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: "新建文件") {
                        icon.isTemplate = true
                        newFileRoot.image = icon
                    }

                    let submenu = NSMenu(title: "新建文件")
                    submenu.autoenablesItems = false
                    for kind in enabledTemplates {
                        let item = NSMenuItem(
                            title: kind.menuTitle,
                            action: selector(for: kind),
                            keyEquivalent: ""
                        )
                        item.isEnabled = true
                        if let icon = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: kind.menuTitle) {
                            icon.isTemplate = true
                            item.image = icon
                        }
                        submenu.addItem(item)
                    }
                    newFileRoot.submenu = submenu
                    newFileRoot.action = nil
                    newFileRoot.target = nil
                    menu.addItem(newFileRoot)
                }
            }

            if currentConfig.enableCopyPath {
                menu.addItem(makeCopyPathMenuItem())
            }

        case .contextualMenuForItems, .contextualMenuForSidebar:
            if currentConfig.enableCopyPath {
                menu.addItem(makeCopyPathMenuItem())
            }

        @unknown default:
            break
        }

        return menu
    }

    private func selector(for kind: NewFileTemplateKind) -> Selector {
        switch kind {
        case .txt: return #selector(createNewTxt(_:))
        case .docx: return #selector(createNewDocx(_:))
        case .xlsx: return #selector(createNewXlsx(_:))
        case .pptx: return #selector(createNewPptx(_:))
        case .md: return #selector(createNewMd(_:))
        }
    }

    private func makeCopyPathMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "复制文件路径", action: #selector(copyFilePath(_:)), keyEquivalent: "")
        item.isEnabled = true
        if let icon = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "复制文件路径") {
            icon.isTemplate = true
            item.image = icon
        }
        return item
    }

    // MARK: - Non-isolated @objc Actions
    // CRITICAL: Finder invokes menu actions on `com.apple.NSXPCConnection.user.endpoint` (NOT main queue).
    // Do NOT use `@IBAction` in Swift 6 because `@IBAction` implies `@MainActor` and triggers a SIGTRAP crash
    // (`_swift_task_checkIsolatedSwift`) when called from Finder's XPC queue!

    @objc nonisolated func createNewTxt(_ sender: AnyObject?) {
        createNewFile(ofKind: .txt)
    }

    @objc nonisolated func createNewDocx(_ sender: AnyObject?) {
        createNewFile(ofKind: .docx)
    }

    @objc nonisolated func createNewXlsx(_ sender: AnyObject?) {
        createNewFile(ofKind: .xlsx)
    }

    @objc nonisolated func createNewPptx(_ sender: AnyObject?) {
        createNewFile(ofKind: .pptx)
    }

    @objc nonisolated func createNewMd(_ sender: AnyObject?) {
        createNewFile(ofKind: .md)
    }

    @objc nonisolated func copyFilePath(_ sender: AnyObject?) {
        // Must read selectedItemURLs / targetedURL synchronously before returning from the XPC call
        let controller = FIFinderSyncController.default()
        let paths: [String]
        if let selected = controller.selectedItemURLs(), !selected.isEmpty {
            paths = selected.map(\.path)
        } else if let target = controller.targetedURL() {
            paths = [target.path]
        } else {
            logger.error("copyFilePath: no selectedItemURLs or targetedURL")
            return
        }

        let joined = paths.joined(separator: "\n")

        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.declareTypes([.string], owner: nil)
            pb.setString(joined, forType: .string)
        }
    }

    // MARK: - File Creation

    private nonisolated func createNewFile(ofKind kind: NewFileTemplateKind) {
        guard let targetDir = FIFinderSyncController.default().targetedURL(),
              targetDir.isFileURL else {
            logger.error("createNewFile(\(kind.rawValue)): targetedURL is nil or non-file URL")
            return
        }

        let didAccess = targetDir.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                targetDir.stopAccessingSecurityScopedResource()
            }
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetDir.path, isDirectory: &isDir), isDir.boolValue else {
            logger.error("createNewFile(\(kind.rawValue)): target directory does not exist")
            return
        }
        if let volumeValues = try? targetDir.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           volumeValues.volumeIsReadOnly == true {
            logger.error("createNewFile(\(kind.rawValue)): target volume is read-only")
            return
        }
        guard fm.isWritableFile(atPath: targetDir.path) else {
            logger.error("createNewFile(\(kind.rawValue)): target directory is not writable")
            return
        }

        let templateURL: URL?
        if let templateName = kind.templateResourceName {
            let bundle = Bundle(for: FinderSync.self)
            guard let resolvedTemplate = bundle.url(
                forResource: templateName,
                withExtension: kind.fileExtension,
                subdirectory: "Templates"
            ) else {
                logger.error("Missing OOXML template: \(templateName).\(kind.fileExtension)")
                return
            }
            templateURL = resolvedTemplate
        } else {
            templateURL = nil
        }

        // Bounded retry handles concurrent TOCTOU name collisions while strictly refusing to overwrite existing files
        for _ in 0..<5 {
            let destinationURL = uniqueDestinationURL(
                in: targetDir,
                baseName: kind.defaultBaseName,
                fileExtension: kind.fileExtension
            )
            do {
                if let templateURL {
                    try fm.copyItem(at: templateURL, to: destinationURL)
                    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destinationURL.path)
                } else {
                    try Data().write(to: destinationURL, options: .withoutOverwriting)
                }
                return
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            } catch {
                logger.error("Failed to create \(kind.rawValue) file: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    /// Generates a guaranteed non-colliding file URL (e.g. `新建文档.docx` -> `新建文档 2.docx` -> `新建文档 3.docx`).
    private nonisolated func uniqueDestinationURL(in directory: URL, baseName: String, fileExtension: String) -> URL {
        let fm = FileManager.default
        let initial = directory.appendingPathComponent("\(baseName).\(fileExtension)", isDirectory: false)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }

        var counter = 2
        while counter < 10_000 {
            let candidate = directory.appendingPathComponent("\(baseName) \(counter).\(fileExtension)", isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }

        let shortUUID = String(UUID().uuidString.prefix(8))
        let fallback = "\(baseName) \(shortUUID).\(fileExtension)"
        return directory.appendingPathComponent(fallback, isDirectory: false)
    }
}
