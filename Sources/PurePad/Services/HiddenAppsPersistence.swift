import Foundation

/// Persists the list of hidden app IDs to local JSON (`~/Library/Application Support/PurePad/hidden_apps.json`).
/// Hidden apps are omitted from the Launchpad grid while remaining searchable and launchable from the search bar.
final class HiddenAppsPersistence: Sendable {
    private struct PersistedHiddenDocument: Codable {
        let version: Int
        let hiddenAppIds: [String]
    }

    let storageURL: URL
    private let ioQueue = DispatchQueue(label: "com.purepad.app.hiddenAppsPersistence", qos: .utility)

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.storageURL = appSupport
                .appendingPathComponent("PurePad", isDirectory: true)
                .appendingPathComponent("hidden_apps.json", isDirectory: false)
        }
    }

    func load() -> Set<String> {
        ioQueue.sync {
            guard FileManager.default.fileExists(atPath: storageURL.path) else {
                return []
            }
            guard let data = try? Data(contentsOf: storageURL),
                  let doc = try? JSONDecoder().decode(PersistedHiddenDocument.self, from: data) else {
                let backupURL = storageURL.deletingPathExtension().appendingPathExtension("corrupt.json")
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: storageURL, to: backupURL)
                return []
            }
            return Set(doc.hiddenAppIds)
        }
    }

    func saveAsync(_ ids: Set<String>) {
        let sortedIDs = ids.sorted()
        let targetURL = storageURL
        ioQueue.async {
            Self.writeAtomically(sortedIDs, to: targetURL)
        }
    }

    private static func writeAtomically(_ sortedIDs: [String], to targetURL: URL) {
        let doc = PersistedHiddenDocument(version: 1, hiddenAppIds: sortedIDs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(doc) else { return }

        let dir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: targetURL, options: .atomic)
    }
}
