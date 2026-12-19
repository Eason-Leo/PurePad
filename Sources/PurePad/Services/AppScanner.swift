import CoreServices
import Foundation

/// Scans macOS application directories and monitors changes with FSEvents.
final class AppScanner: Sendable {
    static let standardDirectories: [URL] = {
        var dirs: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        // Include Cryptexes system applications (e.g., Safari on modern macOS) if present.
        let cryptexApps = URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true)
        if FileManager.default.fileExists(atPath: cryptexApps.path) {
            dirs.append(cryptexApps)
        }
        return dirs
    }()

    private let selfBundleIdentifier: String?
    private let selfResolvedPath: String

    init() {
        self.selfBundleIdentifier = Bundle.main.bundleIdentifier
        self.selfResolvedPath = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func scanApplications() -> [AppItem] {
        let fm = FileManager.default
        var seenResolvedPaths = Set<String>()
        var seenBundleIDs = Set<String>()
        var discovered: [AppItem] = []

        for root in Self.standardDirectories {
            guard fm.fileExists(atPath: root.path) else { continue }
            collectApps(
                in: root,
                depth: 0,
                maxDepth: 2,
                fm: fm,
                seenResolvedPaths: &seenResolvedPaths,
                seenBundleIDs: &seenBundleIDs,
                results: &discovered
            )
        }

        // Default initial ordering: localized alphabetical (persisted layout reconciliation applies afterward).
        discovered.sort { lhs, rhs in
            lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        return discovered
    }

    private func collectApps(
        in directory: URL,
        depth: Int,
        maxDepth: Int,
        fm: FileManager,
        seenResolvedPaths: inout Set<String>,
        seenBundleIDs: inout Set<String>,
        results: inout [AppItem]
    ) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey]
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for url in children {
            let ext = url.pathExtension.lowercased()
            if ext == "app" {
                if let item = makeAppItem(from: url, fm: fm, seenResolvedPaths: &seenResolvedPaths, seenBundleIDs: &seenBundleIDs) {
                    results.append(item)
                }
                // Never descend inside an .app bundle
                continue
            }

            // Descend into regular subfolders (e.g. /System/Applications/Utilities, /Applications/Adobe Photoshop 2026)
            guard depth < maxDepth else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true {
                collectApps(
                    in: url,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    fm: fm,
                    seenResolvedPaths: &seenResolvedPaths,
                    seenBundleIDs: &seenBundleIDs,
                    results: &results
                )
            }
        }
    }

    private func makeAppItem(
        from url: URL,
        fm: FileManager,
        seenResolvedPaths: inout Set<String>,
        seenBundleIDs: inout Set<String>
    ) -> AppItem? {
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        let resolvedPath = resolvedURL.path

        guard fm.fileExists(atPath: resolvedPath) else { return nil }
        guard resolvedPath != selfResolvedPath else { return nil }
        guard !seenResolvedPaths.contains(resolvedPath) else { return nil }

        let bundle = Bundle(url: resolvedURL)
        let bundleID = bundle?.bundleIdentifier

        if let selfID = selfBundleIdentifier, let bid = bundleID, bid == selfID {
            return nil
        }

        // Deduplicate symlinks / Cryptex mirrors by bundle ID when available
        if let bid = bundleID, !bid.isEmpty {
            if seenBundleIDs.contains(bid) { return nil }
            seenBundleIDs.insert(bid)
        }
        seenResolvedPaths.insert(resolvedPath)

        // Exclude system Launchpad replacement stub if desired? Keep normal apps; only ensure valid Info.plist or executable
        let rawBundleName = url.deletingPathExtension().lastPathComponent
        var displayName = fm.displayName(atPath: url.path)
        if displayName.lowercased().hasSuffix(".app") {
            displayName = String(displayName.dropLast(4))
        }
        if displayName.isEmpty {
            displayName = rawBundleName
        }

        let stableID: String
        if let bid = bundleID, !bid.isEmpty {
            stableID = bid
        } else {
            stableID = resolvedPath
        }

        return AppItem(
            id: stableID,
            bundleIdentifier: bundleID,
            path: url.path,
            displayName: displayName,
            bundleName: rawBundleName
        )
    }
}

/// Watches application directories via macOS FSEvents and notifies on the main actor after a debounce interval.
final class AppDirectoryWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.purepad.app.fsevents", qos: .utility)
    private var debounceWorkItem: DispatchWorkItem?
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        stop()

        let existingPaths = AppScanner.standardDirectories
            .map(\.path)
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !existingPaths.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, _, _, _, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<AppDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.scheduleDebounce()
        }

        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let eventStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            existingPaths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            flags
        ) else {
            return
        }

        stream = eventStream
        FSEventStreamSetDispatchQueue(eventStream, queue)
        FSEventStreamStart(eventStream)
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        queue.sync {
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
        }
    }

    private func scheduleDebounce() {
        debounceWorkItem?.cancel()
        let callback = onChange
        let work = DispatchWorkItem {
            callback()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.7, execute: work)
    }
}
