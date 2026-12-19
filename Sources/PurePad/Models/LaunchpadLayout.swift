import Foundation

enum LaunchpadGridConfig {
    static let columns = 8
    static let rows = 5
    static let itemsPerPage = columns * rows // 40
}

struct FolderItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var apps: [AppItem]

    init(id: String = UUID().uuidString, name: String, apps: [AppItem]) {
        self.id = id
        self.name = name
        self.apps = apps
    }
}

enum LaunchpadEntry: Equatable, Hashable, Sendable {
    case app(AppItem)
    case folder(FolderItem)

    var id: String {
        switch self {
        case .app(let item):
            return item.id
        case .folder(let folder):
            return folder.id
        }
    }

    var displayName: String {
        switch self {
        case .app(let item):
            return item.displayName
        case .folder(let folder):
            return folder.name
        }
    }

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }
}

struct LaunchpadLayout: Equatable, Sendable {
    var pages: [[LaunchpadEntry]]

    init(apps: [AppItem]) {
        self.pages = Self.paginate(apps.map { .app($0) })
    }

    init(pages: [[LaunchpadEntry]]) {
        self.pages = pages.isEmpty ? [[]] : pages
    }

    var pageCount: Int {
        max(1, pages.count)
    }

    /// Returns every installed app across all top-level pages and inside all folders (used for live search).
    var allApps: [AppItem] {
        var result: [AppItem] = []
        for page in pages {
            for entry in page {
                switch entry {
                case .app(let item):
                    result.append(item)
                case .folder(let folder):
                    result.append(contentsOf: folder.apps)
                }
            }
        }
        return result
    }

    static func paginate(_ entries: [LaunchpadEntry]) -> [[LaunchpadEntry]] {
        guard !entries.isEmpty else { return [[]] }
        let pageSize = LaunchpadGridConfig.itemsPerPage
        var result: [[LaunchpadEntry]] = []
        result.reserveCapacity((entries.count + pageSize - 1) / pageSize)
        var index = 0
        while index < entries.count {
            let end = min(index + pageSize, entries.count)
            result.append(Array(entries[index..<end]))
            index = end
        }
        return result
    }

    func location(ofEntryID id: String) -> (page: Int, index: Int)? {
        for (p, page) in pages.enumerated() {
            if let idx = page.firstIndex(where: { $0.id == id }) {
                return (p, idx)
            }
        }
        return nil
    }

    func folder(withID id: String) -> FolderItem? {
        for page in pages {
            for entry in page {
                if case .folder(let folder) = entry, folder.id == id {
                    return folder
                }
            }
        }
        return nil
    }

    /// Inserts an entry at (page, index), cascading any overflow past page capacity to subsequent pages.
    mutating func insertEntry(_ entry: LaunchpadEntry, atPage page: Int, index: Int) {
        while pages.count <= page {
            pages.append([])
        }
        let clampedIndex = max(0, min(index, pages[page].count))
        pages[page].insert(entry, at: clampedIndex)

        // Cascade overflow if the page exceeds capacity
        var current = page
        while current < pages.count && pages[current].count > LaunchpadGridConfig.itemsPerPage {
            let overflow = pages[current].removeLast()
            let next = current + 1
            if next >= pages.count {
                pages.append([overflow])
            } else {
                pages[next].insert(overflow, at: 0)
            }
            current = next
        }
    }

    @discardableResult
    mutating func removeEntry(withID id: String) -> LaunchpadEntry? {
        guard let loc = location(ofEntryID: id) else { return nil }
        return pages[loc.page].remove(at: loc.index)
    }

    /// Merges a dragged app into a target entry (creating a new folder if target is an app,
    /// or appending into the target folder if it is already a folder).
    @discardableResult
    mutating func mergeApp(_ draggedApp: AppItem, ontoEntryID targetID: String) -> FolderItem? {
        guard let targetLoc = location(ofEntryID: targetID) else { return nil }
        switch pages[targetLoc.page][targetLoc.index] {
        case .app(let targetApp):
            guard targetApp.id != draggedApp.id else { return nil }
            let newFolder = FolderItem(name: "新建文件夹", apps: [targetApp, draggedApp])
            pages[targetLoc.page][targetLoc.index] = .folder(newFolder)
            return newFolder
        case .folder(var folder):
            if !folder.apps.contains(where: { $0.id == draggedApp.id }) {
                folder.apps.append(draggedApp)
                pages[targetLoc.page][targetLoc.index] = .folder(folder)
            }
            return folder
        }
    }

    /// Merges multiple dragged apps (in order) into a target entry:
    /// - Target is an App -> creates a new folder containing `[targetApp] + draggedApps`
    /// - Target is a Folder -> appends all non-duplicate `draggedApps` into that folder
    @discardableResult
    mutating func mergeApps(_ draggedApps: [AppItem], ontoEntryID targetID: String) -> FolderItem? {
        guard !draggedApps.isEmpty, let targetLoc = location(ofEntryID: targetID) else { return nil }
        switch pages[targetLoc.page][targetLoc.index] {
        case .app(let targetApp):
            var combined: [AppItem] = [targetApp]
            var seen = Set<String>([targetApp.id])
            for app in draggedApps where seen.insert(app.id).inserted {
                combined.append(app)
            }
            guard combined.count >= 2 else { return nil }
            let newFolder = FolderItem(name: "新建文件夹", apps: combined)
            pages[targetLoc.page][targetLoc.index] = .folder(newFolder)
            return newFolder
        case .folder(var folder):
            var seen = Set(folder.apps.map(\.id))
            for app in draggedApps where seen.insert(app.id).inserted {
                folder.apps.append(app)
            }
            pages[targetLoc.page][targetLoc.index] = .folder(folder)
            return folder
        }
    }

    /// Inserts multiple apps in exact relative order starting at `(startPage, startIndex)`,
    /// automatically wrapping/cascading overflow past page capacity onto subsequent pages.
    mutating func insertAppsInOrder(_ apps: [AppItem], atPage startPage: Int, index startIndex: Int) {
        guard !apps.isEmpty else { return }
        var curPage = max(0, startPage)
        var curIndex = max(0, startIndex)
        let pageCap = LaunchpadGridConfig.itemsPerPage
        for app in apps {
            if curIndex >= pageCap {
                curPage += 1
                curIndex = 0
            }
            insertEntry(.app(app), atPage: curPage, index: curIndex)
            curIndex += 1
        }
        pruneEmptyPages()
    }

    mutating func updateFolder(_ updated: FolderItem, dissolveIfSingle: Bool = false) {
        guard let loc = location(ofEntryID: updated.id) else { return }
        if updated.apps.isEmpty {
            pages[loc.page].remove(at: loc.index)
        } else if dissolveIfSingle && updated.apps.count == 1 {
            pages[loc.page][loc.index] = .app(updated.apps[0])
        } else {
            pages[loc.page][loc.index] = .folder(updated)
        }
    }

    /// Dissolves a folder in place, releasing all of its apps back into the grid in original order
    /// and cascading any overflow past page capacity cleanly onto subsequent pages.
    @discardableResult
    mutating func dissolveFolder(withID id: String) -> Bool {
        guard let loc = location(ofEntryID: id),
              case .folder(let folder) = pages[loc.page][loc.index] else {
            return false
        }

        pages[loc.page].remove(at: loc.index)

        var curPage = loc.page
        var curIndex = loc.index
        let pageCap = LaunchpadGridConfig.itemsPerPage
        for app in folder.apps {
            if curIndex >= pageCap {
                curPage += 1
                curIndex = 0
            }
            insertEntry(.app(app), atPage: curPage, index: curIndex)
            curIndex += 1
        }

        pruneEmptyPages()
        return true
    }

    /// Groups multiple selected top-level apps into a newly created folder positioned at the
    /// first selected app's slot, preserving grid order.
    @discardableResult
    mutating func groupAppsIntoNewFolder(appIDs: Set<String>) -> FolderItem? {
        guard !appIDs.isEmpty else { return nil }

        var orderedApps: [AppItem] = []
        var anchorLocation: (page: Int, index: Int)?

        for (p, page) in pages.enumerated() {
            for (idx, entry) in page.enumerated() {
                if case .app(let item) = entry, appIDs.contains(item.id) {
                    if anchorLocation == nil {
                        anchorLocation = (p, idx)
                    }
                    orderedApps.append(item)
                }
            }
        }

        guard let anchor = anchorLocation, !orderedApps.isEmpty else { return nil }

        let newFolder = FolderItem(name: "新建文件夹", apps: orderedApps)
        pages[anchor.page][anchor.index] = .folder(newFolder)

        // Remove the remaining grouped apps from their original slots
        let remainingIDs = Set(orderedApps.dropFirst().map(\.id))
        if !remainingIDs.isEmpty {
            for p in pages.indices {
                pages[p].removeAll { entry in
                    if case .app(let item) = entry {
                        return remainingIDs.contains(item.id)
                    }
                    return false
                }
            }
        }

        pruneEmptyPages()
        return newFolder
    }

    /// Removes the given app IDs from top-level slots (and inside folders if present).
    mutating func removeApps(withIDs ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for p in pages.indices {
            var rebuilt: [LaunchpadEntry] = []
            rebuilt.reserveCapacity(pages[p].count)
            for entry in pages[p] {
                switch entry {
                case .app(let item):
                    if !ids.contains(item.id) {
                        rebuilt.append(.app(item))
                    }
                case .folder(var folder):
                    folder.apps.removeAll { ids.contains($0.id) }
                    if !folder.apps.isEmpty {
                        rebuilt.append(.folder(folder))
                    }
                }
            }
            pages[p] = rebuilt
        }
        pruneEmptyPages()
    }

    /// Removes empty pages while keeping at least one page.
    mutating func pruneEmptyPages() {
        pages.removeAll { $0.isEmpty }
        if pages.isEmpty {
            pages = [[]]
        }
    }
}
