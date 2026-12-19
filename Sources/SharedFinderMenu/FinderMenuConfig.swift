import Darwin
import Foundation

public enum NewFileTemplateKind: String, CaseIterable, Codable, Sendable {
    case txt
    case docx
    case xlsx
    case pptx
    case md

    public var menuTitle: String {
        switch self {
        case .txt: return "文本文档 (.txt)"
        case .docx: return "Word 文档 (.docx)"
        case .xlsx: return "Excel 表格 (.xlsx)"
        case .pptx: return "PowerPoint 演示文稿 (.pptx)"
        case .md: return "Markdown 文档 (.md)"
        }
    }

    public var flatMenuTitle: String {
        switch self {
        case .txt: return "新建文本文档 (.txt)"
        case .docx: return "新建 Word 文档 (.docx)"
        case .xlsx: return "新建 Excel 表格 (.xlsx)"
        case .pptx: return "新建 PowerPoint 演示文稿 (.pptx)"
        case .md: return "新建 Markdown 文档 (.md)"
        }
    }

    public var defaultBaseName: String {
        switch self {
        case .txt: return "新建文本文档"
        case .docx: return "新建文档"
        case .xlsx: return "新建表格"
        case .pptx: return "新建演示文稿"
        case .md: return "新建文档"
        }
    }

    public var fileExtension: String {
        rawValue
    }

    public var templateResourceName: String? {
        switch self {
        case .docx, .xlsx, .pptx:
            return "blank"
        case .txt, .md:
            return nil
        }
    }

    public var symbolName: String {
        switch self {
        case .txt: return "doc.text"
        case .docx: return "doc.richtext"
        case .xlsx: return "tablecells"
        case .pptx: return "rectangle.on.rectangle"
        case .md: return "doc.plaintext"
        }
    }
}

/// Shared Finder Sync context menu configuration synced between PurePad
/// and the sandboxed Finder Sync Extension via `~/Library/Application Support/PurePad/finder_menu_config.json`
/// + DistributedNotificationCenter.
public struct FinderMenuConfig: Codable, Equatable, Sendable {
    public static let extensionBundleIdentifier = "com.purepad.app.FinderSync"
    public static let didChangeNotification = Notification.Name("com.purepad.app.finderMenuConfigChanged")

    public var isEnabled: Bool
    public var enableTxt: Bool
    public var enableDocx: Bool
    public var enableXlsx: Bool
    public var enablePptx: Bool
    public var enableMarkdown: Bool
    public var enableCopyPath: Bool
    public var flattenNewFileMenu: Bool
    public var monitoredDirectories: [String]

    public init(
        isEnabled: Bool = false,
        enableTxt: Bool = true,
        enableDocx: Bool = true,
        enableXlsx: Bool = true,
        enablePptx: Bool = true,
        enableMarkdown: Bool = false,
        enableCopyPath: Bool = true,
        flattenNewFileMenu: Bool = false,
        monitoredDirectories: [String] = FinderMenuConfig.defaultMonitoredDirectories()
    ) {
        self.isEnabled = isEnabled
        self.enableTxt = enableTxt
        self.enableDocx = enableDocx
        self.enableXlsx = enableXlsx
        self.enablePptx = enablePptx
        self.enableMarkdown = enableMarkdown
        self.enableCopyPath = enableCopyPath
        self.flattenNewFileMenu = flattenNewFileMenu
        self.monitoredDirectories = monitoredDirectories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        self.enableTxt = try container.decodeIfPresent(Bool.self, forKey: .enableTxt) ?? true
        self.enableDocx = try container.decodeIfPresent(Bool.self, forKey: .enableDocx) ?? true
        self.enableXlsx = try container.decodeIfPresent(Bool.self, forKey: .enableXlsx) ?? true
        self.enablePptx = try container.decodeIfPresent(Bool.self, forKey: .enablePptx) ?? true
        self.enableMarkdown = try container.decodeIfPresent(Bool.self, forKey: .enableMarkdown) ?? false
        self.enableCopyPath = try container.decodeIfPresent(Bool.self, forKey: .enableCopyPath) ?? true
        self.flattenNewFileMenu = try container.decodeIfPresent(Bool.self, forKey: .flattenNewFileMenu) ?? false
        self.monitoredDirectories = try container.decodeIfPresent([String].self, forKey: .monitoredDirectories)
            ?? FinderMenuConfig.defaultMonitoredDirectories()
    }

    public func isEnabled(_ kind: NewFileTemplateKind) -> Bool {
        switch kind {
        case .txt: return enableTxt
        case .docx: return enableDocx
        case .xlsx: return enableXlsx
        case .pptx: return enablePptx
        case .md: return enableMarkdown
        }
    }

    public mutating func setEnabled(_ enabled: Bool, for kind: NewFileTemplateKind) {
        switch kind {
        case .txt: enableTxt = enabled
        case .docx: enableDocx = enabled
        case .xlsx: enableXlsx = enabled
        case .pptx: enablePptx = enabled
        case .md: enableMarkdown = enabled
        }
    }

    public var enabledNewFileKinds: [NewFileTemplateKind] {
        NewFileTemplateKind.allCases.filter { isEnabled($0) }
    }

    /// Returns the real POSIX user home directory even inside an App Sandbox container.
    public static func realUserHomePath() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    public static func defaultMonitoredDirectories() -> [String] {
        [realUserHomePath()]
    }

    /// Stored alongside `layout.json` in `~/Library/Application Support/PurePad/`.
    public static func sharedConfigURL() -> URL {
        URL(fileURLWithPath: realUserHomePath(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/PurePad/finder_menu_config.json", isDirectory: false)
    }

    public static func load() -> FinderMenuConfig {
        let url = sharedConfigURL()
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(FinderMenuConfig.self, from: data) {
            return decoded
        }
        return FinderMenuConfig()
    }

    public func saveAndNotify() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }

        let url = Self.sharedConfigURL()
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)

        DistributedNotificationCenter.default().postNotificationName(
            Self.didChangeNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
