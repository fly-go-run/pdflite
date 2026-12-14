import AppKit

enum ReadingTheme: String, CaseIterable, Codable, Identifiable {
    case original, warm, mist, ink

    var id: Self { self }

    var label: String {
        switch self {
        case .original: "原色"
        case .warm: "暖纸"
        case .mist: "雾灰"
        case .ink: "夜墨"
        }
    }

    var paper: NSColor {
        switch self {
        case .original: Self.rgb(0xFFFFFF)
        case .warm: Self.rgb(0xEADDC5)
        case .mist: Self.rgb(0xC6C8C8)
        case .ink: Self.rgb(0x252628)
        }
    }

    var text: NSColor {
        switch self {
        case .original: Self.rgb(0x000000)
        case .warm: Self.rgb(0x27221C)
        case .mist: Self.rgb(0x181A1B)
        case .ink: Self.rgb(0xDDDAD2)
        }
    }

    private static func rgb(_ value: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

struct PageAppearance: Equatable {
    static let original = PageAppearance(theme: .original)
    static let dimRange = 0...35
    let theme: ReadingTheme
    let dim: Int

    init(theme: ReadingTheme, dim: Int = 0) {
        self.theme = theme
        self.dim = theme == .original ? 0 : min(max(0, dim), Self.dimRange.upperBound)
    }
}

/// The manual choice survives automatic mode. Editing a theme in automatic mode changes
/// only the slot for the current appearance, including when the user changes it to 原色.
struct ReadingThemePreferences: Codable, Equatable {
    var automatic = false
    var manual: ReadingTheme = .original
    var light: ReadingTheme = .original
    var dark: ReadingTheme = .mist
    private var dimming: [String: Int] = [:]
    private var lastTint: ReadingTheme = .mist

    func appearance(isDark: Bool) -> PageAppearance {
        let theme = automatic ? (isDark ? dark : light) : manual
        return PageAppearance(theme: theme, dim: dimming[theme.rawValue] ?? 0)
    }

    mutating func select(_ theme: ReadingTheme, isDark: Bool) {
        let current = appearance(isDark: isDark).theme
        if current != .original { lastTint = current }
        if !automatic { manual = theme }
        else if isDark { dark = theme }
        else { light = theme }
    }

    mutating func toggleOriginal(isDark: Bool) {
        let current = appearance(isDark: isDark).theme
        select(current == .original ? lastTint : .original, isDark: isDark)
    }

    mutating func setDim(_ value: Int, for theme: ReadingTheme) {
        guard theme != .original else { return }
        dimming[theme.rawValue] = PageAppearance(theme: theme, dim: value).dim
    }
}
