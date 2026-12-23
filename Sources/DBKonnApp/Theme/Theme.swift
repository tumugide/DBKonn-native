import AppKit
import SwiftUI

/// The system's own look, or one of the seven themes carried over from the
/// Tauri app's `global.css`.
struct Theme: Identifiable, Equatable {
    let id: String
    let label: String
    /// `nil` follows the system, switching with it.
    let isDark: Bool?
    let bgBase: Color
    let bgSurface: Color
    let bgOverlay: Color
    let bgHover: Color
    let selection: Color
    let textPrimary: Color
    let textSecondary: Color
    let textMuted: Color
    let accent: Color
    let border: Color
    let danger: Color
    /// SQL highlighting.
    let keyword: Color
    let string: Color
    let number: Color
    let comment: Color
    /// BIOS is monospaced everywhere; the others use the system font for
    /// chrome and monospace only for data and SQL.
    let monospacedChrome: Bool
    /// Panels are translucent and float over the window; see `Glass`.
    var usesGlass = false

    static let all: [Theme] = [macOS, bios, monokai, dark, light, catppuccin, ayuDark, ayuLight]

    static func named(_ id: String) -> Theme { all.first { $0.id == id } ?? macOS }

    /// For `NSApp.appearance`, so alerts, menus and Settings match too.
    var appearance: NSAppearance? {
        isDark.flatMap { NSAppearance(named: $0 ? .darkAqua : .aqua) }
    }

    func uiFont(_ size: CGFloat = 12, weight: Font.Weight = .regular) -> Font {
        monospacedChrome ? .system(size: size, weight: weight, design: .monospaced) : .system(size: size, weight: weight)
    }

    static var dataFont: NSFont { .monospacedSystemFont(ofSize: 12, weight: .regular) }

    // MARK: - Palettes

    /// System colours throughout: they follow light and dark, the accent
    /// colour and Increase Contrast by themselves. SQL is coloured as in Xcode.
    static let macOS = Theme(
        id: "macos", label: "macOS", isDark: nil,
        bgBase: Color(nsColor: .textBackgroundColor), bgSurface: Color(nsColor: .windowBackgroundColor),
        bgOverlay: Color(nsColor: .quaternarySystemFill), bgHover: Color(nsColor: .quaternarySystemFill),
        selection: Color(nsColor: .controlAccentColor).opacity(0.25),
        textPrimary: Color(nsColor: .labelColor), textSecondary: Color(nsColor: .secondaryLabelColor),
        textMuted: Color(nsColor: .secondaryLabelColor),
        accent: Color(nsColor: .controlAccentColor), border: Color(nsColor: .separatorColor),
        danger: Color(light: 0xC9281F, dark: 0xFF6961),
        keyword: Color(light: 0x9B2393, dark: 0xFC5FA3), string: Color(light: 0xC41A16, dark: 0xFC6A5D),
        number: Color(light: 0x1C00CF, dark: 0xD0BF69), comment: Color(light: 0x5D6C79, dark: 0x7F8C98),
        monospacedChrome: false, usesGlass: true)

    static let bios = Theme(
        id: "bios", label: "BIOS", isDark: true,
        bgBase: Color(hex: 0x000000), bgSurface: Color(hex: 0x0A0F0A), bgOverlay: Color(hex: 0x101710),
        bgHover: Color(hex: 0x182018), selection: Color(hex: 0x33FF33).opacity(0.28),
        textPrimary: Color(hex: 0x33FF33), textSecondary: Color(hex: 0x00CC00), textMuted: Color(hex: 0x4C9A4C),
        accent: Color(hex: 0x33FF33), border: Color(hex: 0x1C2E1C), danger: Color(hex: 0xFF5555),
        keyword: Color(hex: 0x33FF33), string: Color(hex: 0xAAFF66), number: Color(hex: 0x66FFCC),
        comment: Color(hex: 0x4C9A4C), monospacedChrome: true)

    static let monokai = Theme(
        id: "monokai", label: "Monokai", isDark: true,
        bgBase: Color(hex: 0x272822), bgSurface: Color(hex: 0x2D2E27), bgOverlay: Color(hex: 0x31322B),
        bgHover: Color(hex: 0x383830), selection: Color(hex: 0xA6E22E).opacity(0.25),
        textPrimary: Color(hex: 0xF8F8F2), textSecondary: Color(hex: 0xA6A68B), textMuted: Color(hex: 0x8F8C76),
        accent: Color(hex: 0xA6E22E), border: Color(hex: 0x3C3D34), danger: Color(hex: 0xF92672),
        keyword: Color(hex: 0xF92672), string: Color(hex: 0xE6DB74), number: Color(hex: 0xAE81FF),
        comment: Color(hex: 0x75715E), monospacedChrome: false)

    static let dark = Theme(
        id: "dark", label: "Dark", isDark: true,
        bgBase: Color(hex: 0x1A1A1A), bgSurface: Color(hex: 0x222222), bgOverlay: Color(hex: 0x252525),
        bgHover: Color(hex: 0x2A2A2A), selection: Color(nsColor: .selectedContentBackgroundColor).opacity(0.6),
        textPrimary: Color(hex: 0xE8E8E8), textSecondary: Color(hex: 0xB0B0B0), textMuted: Color(hex: 0x7A7A7A),
        accent: .accentColor, border: Color(hex: 0x303030), danger: Color(hex: 0xFF6B6B),
        keyword: Color(hex: 0x569CD6), string: Color(hex: 0xCE9178), number: Color(hex: 0xB5CEA8),
        comment: Color(hex: 0x6A9955), monospacedChrome: false)

    static let light = Theme(
        id: "light", label: "Light", isDark: false,
        bgBase: Color(hex: 0xFFFFFF), bgSurface: Color(hex: 0xF7F7F8), bgOverlay: Color(hex: 0xEEF0F2),
        bgHover: Color(hex: 0xE6E8EB), selection: Color(nsColor: .selectedContentBackgroundColor).opacity(0.3),
        textPrimary: Color(hex: 0x1A1A1A), textSecondary: Color(hex: 0x4A4A4A), textMuted: Color(hex: 0x808080),
        accent: .accentColor, border: Color(hex: 0xE2E2E4), danger: Color(hex: 0xD32F2F),
        keyword: Color(hex: 0x0000FF), string: Color(hex: 0xA31515), number: Color(hex: 0x098658),
        comment: Color(hex: 0x008000), monospacedChrome: false)

    static let catppuccin = Theme(
        id: "catppuccin", label: "Catppuccin", isDark: true,
        bgBase: Color(hex: 0x1E1E2E), bgSurface: Color(hex: 0x252537), bgOverlay: Color(hex: 0x2A2A3D),
        bgHover: Color(hex: 0x313244), selection: Color(hex: 0xCBA6F7).opacity(0.25),
        textPrimary: Color(hex: 0xCDD6F4), textSecondary: Color(hex: 0xA6ADC8), textMuted: Color(hex: 0x7D84A3),
        accent: Color(hex: 0xCBA6F7), border: Color(hex: 0x34364A), danger: Color(hex: 0xF38BA8),
        keyword: Color(hex: 0xCBA6F7), string: Color(hex: 0xA6E3A1), number: Color(hex: 0xFAB387),
        comment: Color(hex: 0x6C7086), monospacedChrome: false)

    static let ayuDark = Theme(
        id: "ayu-dark", label: "Ayu Dark", isDark: true,
        bgBase: Color(hex: 0x0B0E14), bgSurface: Color(hex: 0x131721), bgOverlay: Color(hex: 0x1A1F29),
        bgHover: Color(hex: 0x1F2430), selection: Color(hex: 0xFF8A3C).opacity(0.25),
        textPrimary: Color(hex: 0xB3B1AD), textSecondary: Color(hex: 0x8A8986), textMuted: Color(hex: 0x676C71),
        accent: Color(hex: 0xFF8A3C), border: Color(hex: 0x232830), danger: Color(hex: 0xF07178),
        keyword: Color(hex: 0xFF8F40), string: Color(hex: 0xAAD94C), number: Color(hex: 0xD2A6FF),
        comment: Color(hex: 0x626A73), monospacedChrome: false)

    static let ayuLight = Theme(
        id: "ayu-light", label: "Ayu Light", isDark: false,
        bgBase: Color(hex: 0xFFFFFF), bgSurface: Color(hex: 0xFAFAFA), bgOverlay: Color(hex: 0xF0F0F0),
        bgHover: Color(hex: 0xE8E8E8), selection: Color(hex: 0xFF8A3C).opacity(0.2),
        textPrimary: Color(hex: 0x5C6166), textSecondary: Color(hex: 0x8A8986), textMuted: Color(hex: 0xADADAD),
        accent: Color(hex: 0xFF8A3C), border: Color(hex: 0xE5E5E5), danger: Color(hex: 0xE65050),
        keyword: Color(hex: 0xFA8D3E), string: Color(hex: 0x86B300), number: Color(hex: 0xA37ACC),
        comment: Color(hex: 0xADADAD), monospacedChrome: false)
}

extension Color {
    /// Follows the appearance it is drawn in.
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light))
        })
    }

    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }

    /// `#e06c75` — connection colour tags are stored as hex strings.
    init?(hexString: String?) {
        guard var text = hexString?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(hex: value)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.macOS
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// The colour tags offered for connections, from the Tauri app.
let connectionColors = ["#e06c75", "#e5943f", "#e5c07b", "#98c379", "#56b6c2", "#61afef", "#c678dd", "#abb2bf"]
