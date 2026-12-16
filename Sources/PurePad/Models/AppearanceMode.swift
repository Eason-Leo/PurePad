import AppKit
import Foundation

/// User-selectable appearance & visual style persisted in UserDefaults.
enum AppearanceMode: String, CaseIterable, Sendable {
    case system
    case light
    case dark
    case classicSequoia

    private static let defaultsKey = "com.purepad.app.appearanceMode"

    var displayTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        case .classicSequoia: return "经典 macOS 15"
        }
    }

    var isClassicSequoia: Bool {
        self == .classicSequoia
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .classicSequoia: return NSAppearance(named: .darkAqua)
        }
    }

    static func loadSaved() -> AppearanceMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = AppearanceMode(rawValue: raw) else {
            return .classicSequoia
        }
        return mode
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}
