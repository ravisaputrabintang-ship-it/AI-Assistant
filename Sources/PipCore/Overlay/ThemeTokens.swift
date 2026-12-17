import Foundation

/// RGB color component triple (0...1), kept framework-free in PipCore so SwiftUI, AppKit,
/// WinUI, and mobile clients can share identical design tokens.
public struct PipRGB: Equatable, Sendable, Codable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }
}

/// Complete visual token palette for Pip's Output Panel, Approval Panel, and Control Center.
public struct PipThemePalette: Equatable, Sendable {
    public var background: PipRGB
    public var surface: PipRGB
    public var border: PipRGB
    public var borderWidth: Double
    public var primaryText: PipRGB
    public var secondaryText: PipRGB
    public var accent: PipRGB
    public var accentForeground: PipRGB
    public var badgeFill: PipRGB
    public var badgeText: PipRGB
    public var usesCrownAccent: Bool

    public static func palette(for choice: PipThemeChoice,
                               systemIsDark: Bool,
                               customAccentHex: String = "#3B82F6") -> PipThemePalette {
        switch choice {
        case .pipGold:
            return PipThemePalette(
                background: PipRGB(0.98, 0.79, 0.20),
                surface: PipRGB(0.99, 0.85, 0.36),
                border: PipRGB(0.06, 0.06, 0.06),
                borderWidth: 3.0,
                primaryText: PipRGB(0.06, 0.06, 0.06),
                secondaryText: PipRGB(0.18, 0.16, 0.10, 0.82),
                accent: PipRGB(0.06, 0.06, 0.06),
                accentForeground: PipRGB(0.98, 0.79, 0.20),
                badgeFill: PipRGB(0.06, 0.06, 0.06, 0.12),
                badgeText: PipRGB(0.06, 0.06, 0.06),
                usesCrownAccent: true
            )
        case .dark:
            return darkPalette
        case .light:
            return lightPalette
        case .system:
            return systemIsDark ? darkPalette : lightPalette
        case .custom:
            let accent = rgb(fromHex: customAccentHex) ?? PipRGB(0.23, 0.51, 0.96)
            var base = systemIsDark ? darkPalette : lightPalette
            base.accent = accent
            base.border = PipRGB(accent.r, accent.g, accent.b, 0.55)
            base.borderWidth = 1.5
            let luminance = 0.2126 * accent.r + 0.7152 * accent.g + 0.0722 * accent.b
            base.accentForeground = luminance > 0.6 ? PipRGB(0.07, 0.07, 0.08) : PipRGB(1.0, 1.0, 1.0)
            return base
        }
    }

    /// Parses `#RRGGBB` or `RRGGBB` hex color strings into `PipRGB`.
    public static func rgb(fromHex hex: String) -> PipRGB? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard clean.count == 6, let val = UInt32(clean, radix: 16) else { return nil }
        return PipRGB(
            Double((val >> 16) & 0xFF) / 255.0,
            Double((val >> 8) & 0xFF) / 255.0,
            Double(val & 0xFF) / 255.0
        )
    }

    private static let darkPalette = PipThemePalette(
        background: PipRGB(0.11, 0.12, 0.14, 0.94),
        surface: PipRGB(0.16, 0.17, 0.20, 0.95),
        border: PipRGB(1.0, 1.0, 1.0, 0.14),
        borderWidth: 1.0,
        primaryText: PipRGB(0.96, 0.96, 0.98),
        secondaryText: PipRGB(0.70, 0.72, 0.78),
        accent: PipRGB(0.98, 0.79, 0.20),
        accentForeground: PipRGB(0.08, 0.08, 0.08),
        badgeFill: PipRGB(1.0, 1.0, 1.0, 0.10),
        badgeText: PipRGB(0.92, 0.93, 0.96),
        usesCrownAccent: false
    )

    private static let lightPalette = PipThemePalette(
        background: PipRGB(0.98, 0.98, 0.99, 0.95),
        surface: PipRGB(0.93, 0.94, 0.96, 0.96),
        border: PipRGB(0.0, 0.0, 0.0, 0.12),
        borderWidth: 1.0,
        primaryText: PipRGB(0.09, 0.10, 0.12),
        secondaryText: PipRGB(0.38, 0.40, 0.46),
        accent: PipRGB(0.11, 0.45, 0.95),
        accentForeground: PipRGB(1.0, 1.0, 1.0),
        badgeFill: PipRGB(0.0, 0.0, 0.0, 0.07),
        badgeText: PipRGB(0.18, 0.20, 0.24),
        usesCrownAccent: false
    )
}
