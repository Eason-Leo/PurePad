import Foundation

struct AppItem: Identifiable, Hashable, Codable, Sendable {
    /// Stable identifier used for matching across launches and persistence.
    let id: String
    let bundleIdentifier: String?
    let path: String
    let displayName: String
    let bundleName: String
    let searchTokens: [String]

    var url: URL {
        URL(fileURLWithPath: path)
    }

    init(
        id: String,
        bundleIdentifier: String?,
        path: String,
        displayName: String,
        bundleName: String
    ) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.path = path
        self.displayName = displayName
        self.bundleName = bundleName
        self.searchTokens = Self.buildSearchTokens(displayName: displayName, bundleName: bundleName)
    }

    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        let terms = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return terms.allSatisfy { term in
            searchTokens.contains { $0.contains(term) }
        }
    }

    /// Computes a relevance score so exact prefix matches rank first when hitting Return.
    func matchScore(for query: String) -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return 0 }
        let lowerDisplay = displayName.lowercased()
        let lowerBundle = bundleName.lowercased()
        if lowerDisplay == q || lowerBundle == q { return 100 }
        if lowerDisplay.hasPrefix(q) || lowerBundle.hasPrefix(q) { return 80 }
        if searchTokens.contains(where: { $0.hasPrefix(q) }) { return 60 }
        if lowerDisplay.contains(q) || lowerBundle.contains(q) { return 40 }
        return 20
    }

    private static func buildSearchTokens(displayName: String, bundleName: String) -> [String] {
        var tokens: [String] = []
        let d = displayName.lowercased()
        let b = bundleName.lowercased()
        tokens.append(d)
        if b != d {
            tokens.append(b)
        }
        // Add compact forms without spaces for easier matching (e.g. "appstore")
        let dCompact = d.replacingOccurrences(of: " ", with: "")
        if dCompact != d { tokens.append(dCompact) }
        let bCompact = b.replacingOccurrences(of: " ", with: "")
        if bCompact != b && bCompact != dCompact { tokens.append(bCompact) }

        // If displayName contains non-ASCII characters (e.g. Chinese), add Latin pinyin & initials
        if d.unicodeScalars.contains(where: { !$0.isASCII }) {
            if let latin = displayName
                .applyingTransform(.toLatin, reverse: false)?
                .applyingTransform(.stripDiacritics, reverse: false)?
                .lowercased() {
                let words = latin.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                let fullPinyin = words.joined()
                let initials = words.compactMap { $0.first }.map(String.init).joined()
                if !fullPinyin.isEmpty { tokens.append(fullPinyin) }
                if !initials.isEmpty { tokens.append(initials) }
            }
        }
        return tokens
    }
}
