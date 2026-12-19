import Foundation

/// Persists the user's custom Launchpad page order and folders as local JSON, and strictly reconciles
/// newly installed apps to the last empty slot of the last page (creating a new page only if full)
/// without ever disturbing the user's existing arrangement.
final class LayoutPersistence: Sendable {
    private struct PersistedDocument: Codable {
        let version: Int
        let pages: [[PersistedEntry]]
    }

    private enum PersistedEntry: Codable {
        case app(id: String)
        case folder(id: String, name: String, appIds: [String])

        private enum CodingKeys: String, CodingKey {
            case type
            case id
            case name
            case appIds
        }

        private enum EntryType: String, Codable {
            case app
            case folder
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(EntryType.self, forKey: .type)
            let id = try container.decode(String.self, forKey: .id)
            switch type {
            case .app:
                self = .app(id: id)
            case .folder:
                let name = try container.decodeIfPresent(String.self, forKey: .name) ?? "文件夹"
                let appIds = try container.decodeIfPresent([String].self, forKey: .appIds) ?? []
                self = .folder(id: id, name: name, appIds: appIds)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .app(let id):
                try container.encode(EntryType.app, forKey: .type)
                try container.encode(id, forKey: .id)
            case .folder(let id, let name, let appIds):
                try container.encode(EntryType.folder, forKey: .type)
                try container.encode(id, forKey: .id)
                try container.encode(name, forKey: .name)
                try container.encode(appIds, forKey: .appIds)
            }
        }
    }

    let storageURL: URL
    private let ioQueue = DispatchQueue(label: "com.purepad.app.layoutPersistence", qos: .utility)

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.storageURL = appSupport
                .appendingPathComponent("PurePad", isDirectory: true)
                .appendingPathComponent("layout.json", isDirectory: false)
        }
    }

    /// Loads saved layout (if any) and reconciles against the current scanned apps on disk.
    /// - Existing apps and folders keep their exact saved page & position.
    /// - Uninstalled apps are removed automatically.
    /// - Newly installed apps are STRICTLY appended to the last empty slot of the last page (or a new page if full).
    func loadAndReconcile(scannedApps: [AppItem]) -> LaunchpadLayout {
        let loadedDoc: PersistedDocument? = ioQueue.sync {
            guard FileManager.default.fileExists(atPath: storageURL.path) else {
                return nil
            }
            guard let data = try? Data(contentsOf: storageURL),
                  let doc = try? JSONDecoder().decode(PersistedDocument.self, from: data) else {
                // Corrupt or truncated JSON on disk: preserve a best-effort backup before recovering cleanly
                let backupURL = storageURL.deletingPathExtension().appendingPathExtension("corrupt.json")
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: storageURL, to: backupURL)
                return nil
            }
            return doc
        }

        guard let doc = loadedDoc else {
            let initial = LaunchpadLayout(apps: scannedApps)
            saveAsync(initial)
            return initial
        }

        let reconciled = reconcile(document: doc, scannedApps: scannedApps)
        saveAsync(reconciled)
        return reconciled
    }

    /// Reconciles an already in-memory layout (e.g. after FSEvents notifies of install/uninstall)
    /// using the exact same preservation + strict append-last rule, persisting asynchronously on the serial IO queue.
    func reconcile(currentLayout: LaunchpadLayout, scannedApps: [AppItem]) -> LaunchpadLayout {
        let doc = makeDocument(from: currentLayout)
        let reconciled = reconcile(document: doc, scannedApps: scannedApps)
        if reconciled != currentLayout {
            saveAsync(reconciled)
        }
        return reconciled
    }

    /// Strictly serialized, non-blocking atomic write so rapid edits never race or block the 120Hz main thread.
    func saveAsync(_ layout: LaunchpadLayout) {
        let doc = makeDocument(from: layout)
        let targetURL = storageURL
        ioQueue.async {
            Self.writeDocumentAtomically(doc, to: targetURL)
        }
    }

    func save(_ layout: LaunchpadLayout) {
        let doc = makeDocument(from: layout)
        let targetURL = storageURL
        ioQueue.sync {
            Self.writeDocumentAtomically(doc, to: targetURL)
        }
    }

    private static func writeDocumentAtomically(_ doc: PersistedDocument, to targetURL: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(doc) else { return }

        let dir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: targetURL, options: .atomic)
    }

    private func makeDocument(from layout: LaunchpadLayout) -> PersistedDocument {
        let encodedPages: [[PersistedEntry]] = layout.pages.map { page in
            page.map { entry in
                switch entry {
                case .app(let app):
                    return .app(id: app.id)
                case .folder(let folder):
                    return .folder(id: folder.id, name: folder.name, appIds: folder.apps.map(\.id))
                }
            }
        }
        return PersistedDocument(version: 1, pages: encodedPages)
    }

    private func reconcile(document: PersistedDocument, scannedApps: [AppItem]) -> LaunchpadLayout {
        var scannedByID: [String: AppItem] = [:]
        scannedByID.reserveCapacity(scannedApps.count)
        for app in scannedApps {
            scannedByID[app.id] = app
        }

        var placedAppIDs = Set<String>()
        var reconciledPages: [[LaunchpadEntry]] = []
        reconciledPages.reserveCapacity(document.pages.count)

        // 1. Preserve every existing page, app, and folder in exact user-arranged order; drop uninstalled apps
        for savedPage in document.pages {
            var rebuiltPage: [LaunchpadEntry] = []
            rebuiltPage.reserveCapacity(savedPage.count)

            for savedEntry in savedPage {
                switch savedEntry {
                case .app(let id):
                    if let app = scannedByID[id], !placedAppIDs.contains(app.id) {
                        rebuiltPage.append(.app(app))
                        placedAppIDs.insert(app.id)
                    }
                case .folder(let id, let name, let appIds):
                    var validFolderApps: [AppItem] = []
                    for appID in appIds {
                        if let app = scannedByID[appID], !placedAppIDs.contains(app.id) {
                            validFolderApps.append(app)
                            placedAppIDs.insert(app.id)
                        }
                    }
                    if !validFolderApps.isEmpty {
                        rebuiltPage.append(.folder(FolderItem(id: id, name: name, apps: validFolderApps)))
                    }
                }
            }

            if !rebuiltPage.isEmpty {
                reconciledPages.append(rebuiltPage)
            }
        }

        if reconciledPages.isEmpty {
            reconciledPages = [[]]
        }

        // 2. Collect newly installed apps not present in saved layout
        let newApps = scannedApps
            .filter { !placedAppIDs.contains($0.id) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

        // 3. STRICT APPEND-LAST RULE: always append to the last empty slot of the last page;
        // if the last page is already full, create a new page at the end.
        let pageCapacity = LaunchpadGridConfig.itemsPerPage
        for newApp in newApps {
            if let lastCount = reconciledPages.last?.count, lastCount < pageCapacity {
                reconciledPages[reconciledPages.count - 1].append(.app(newApp))
            } else {
                reconciledPages.append([.app(newApp)])
            }
        }

        return LaunchpadLayout(pages: reconciledPages)
    }
}
