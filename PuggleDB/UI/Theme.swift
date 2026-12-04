import AppKit
import PuggleDBKit
import SwiftUI

/// PuggleDB's colors, each with a light and a dark version, and the fonts the window uses.
///
/// The window itself is a standard macOS window (sidebar, toolbar, tabs); these are the colors PuggleDB adds: its
/// blue, the panels the results and the query builder sit on, and a color for each kind of value.
enum Theme {
    /// A color that follows the window's appearance.
    nonisolated static func dynamic(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: dynamicNS(light: light, dark: dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha))
    }

    /// Nonisolated, like the colors it makes: SwiftUI resolves colors on its own threads too (its animation thread, as a
    /// view animates in), so the provider must not be tied to the main actor, whose check would stop the app there.
    nonisolated static func dynamicNS(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? hexNS(dark, darkAlpha) : hexNS(light, lightAlpha)
        }
    }

    nonisolated static func hexNS(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func hex(_ hex: UInt32, _ alpha: CGFloat = 1) -> Color { Color(nsColor: hexNS(hex, alpha)) }

    // MARK: Surfaces

    /// Behind the panels: the tab area's background.
    static let canvas = dynamic(light: 0xF4F6F9, dark: 0x1C1D20)
    static let canvasNS = dynamicNS(light: 0xF4F6F9, dark: 0x1C1D20)
    /// The panels the results, the query bar and the query builder sit on.
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x242528)
    static let surfaceNS = dynamicNS(light: 0xFFFFFF, dark: 0x242528)
    /// A panel's header strip and the bars inside a tab.
    static let bar = dynamic(light: 0xF8F9FB, dark: 0x2A2B2F)
    static let divider = dynamic(light: 0xE0E4E9, dark: 0x3A3B40)
    static let dividerNS = dynamicNS(light: 0xE0E4E9, dark: 0x3A3B40)
    static let hover = dynamic(light: 0x1D1F21, dark: 0xE4E6E8, lightAlpha: 0.06, darkAlpha: 0.08)
    static let pressed = dynamic(light: 0x1D1F21, dark: 0xE4E6E8, lightAlpha: 0.12, darkAlpha: 0.14)
    /// Text fields drawn by PuggleDB (the query bar's).
    static let field = dynamic(light: 0xFFFFFF, dark: 0x1E1F22)
    static let fieldBorder = dynamic(light: 0xD5DAE0, dark: 0x45474D)

    // MARK: Text and icons

    static let textPrimary = dynamic(light: 0x1D1F21, dark: 0xE4E6E8)
    static let textSecondary = dynamic(light: 0x50565D, dark: 0xB0B5BB)
    /// The quietest text, which still says something (a hint under a field, a count, a placeholder): at least 4.5:1 on the
    /// canvas, the bars and the panels in both appearances.
    static let textTertiary = dynamic(light: 0x6A7077, dark: 0x8F959C)
    static let icon = dynamic(light: 0x50565D, dark: 0xB0B5BB)

    // MARK: Accents

    /// PuggleDB's blue, from the logo.
    static let accent = dynamic(light: 0x0A8AC9, dark: 0x3DC3F2)
    static let accentNS = dynamicNS(light: 0x0A8AC9, dark: 0x3DC3F2)
    /// PuggleDB's blue for words (a tool's name in its capsule, a badge, a link): darker in light, so it reads at 4.5:1 or
    /// more on the canvas, the bars, the panels and the blue's own tints; the same as `accent` in dark.
    static let accentText = dynamic(light: 0x066A9C, dark: 0x3DC3F2)
    static let accentTextNS = dynamicNS(light: 0x066A9C, dark: 0x3DC3F2)
    /// PuggleDB's blue behind words and icons in `onAccent` (a prominent button, a step's number, a count of new tips):
    /// darker in light, so white reads at 4.5:1 or more on it, also under the pointer; the same as `accent` in dark.
    static let accentFill = dynamic(light: 0x066A9C, dark: 0x3DC3F2)
    static let accentFillNS = dynamicNS(light: 0x066A9C, dark: 0x3DC3F2)
    /// Text and icons on `accentFill`.
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x00263A)
    static let onAccentNS = dynamicNS(light: 0xFFFFFF, dark: 0x00263A)
    /// The pill behind what's chosen, and the update banner.
    static let selection = dynamic(light: 0xD8EFFB, dark: 0x0B3A55)
    static let onSelection = dynamic(light: 0x04324D, dark: 0xCDEBFB)
    /// The danger, success and warning colors, for words and icons too: in light, dark enough to read at 4.5:1 or more on
    /// the canvas, the bars and the panels and on their own tints (up to a badge's 14%).
    static let danger = dynamic(light: 0xBC201E, dark: 0xF28B82)
    static let dangerNS = dynamicNS(light: 0xBC201E, dark: 0xF28B82)
    /// The red behind the white “Production” of a production connection: one red in both appearances, 5.8:1 with white.
    static let productionFill = dynamic(light: 0xC5221F, dark: 0xC5221F)
    static let success = dynamic(light: 0x157232, dark: 0x81C995)
    static let successNS = dynamicNS(light: 0x157232, dark: 0x81C995)
    static let warning = dynamic(light: 0x945300, dark: 0xF6C26B)
    static let warningNS = dynamicNS(light: 0x945300, dark: 0xF6C26B)
    /// A drop target the pointer is over, while something is dragged.
    static let dropTarget = dynamic(light: 0x0A8AC9, dark: 0x3DC3F2, lightAlpha: 0.12, darkAlpha: 0.18)

    // MARK: The query builder

    /// A field's chip (its name), an operator's and a value's.
    static let fieldChip = dynamic(light: 0xE3F2FC, dark: 0x103A52)
    static let onFieldChip = dynamic(light: 0x074E72, dark: 0xBFE6FA)
    /// A group's color (ALL, ANY, NONE): its bar, and words such as Redis's OPTIONAL and a plan's steps. In light, dark
    /// enough to read at 4.5:1 or more on the canvas, the bars and the panels and on its own tint (up to 14%).
    static let groupAll = dynamic(light: 0x086998, dark: 0x3DC3F2)
    static let groupAny = dynamic(light: 0x965200, dark: 0xF6B05C)
    static let groupNone = dynamic(light: 0xBC201E, dark: 0xF28B82)

    // MARK: Values

    /// The color a value is written in, in the tree, the table and the JSON view.
    static func valueColorNS(_ type: BSONType) -> NSColor {
        switch type {
        case .string, .symbol: stringNS
        case .int32, .int64, .double, .decimal128: numberNS
        case .bool: boolNS
        case .date, .timestamp: dateNS
        case .objectId, .dbPointer: objectIdNS
        case .null, .undefined, .minKey, .maxKey: nullNS
        case .binary: binaryNS
        case .regex: regexNS
        case .javascript, .javascriptWithScope: codeNS
        case .document, .array: textPrimaryNS
        }
    }

    static func valueColor(_ type: BSONType) -> Color { Color(nsColor: valueColorNS(type)) }

    static let textPrimaryNS = dynamicNS(light: 0x1D1F21, dark: 0xE4E6E8)
    static let textSecondaryNS = dynamicNS(light: 0x50565D, dark: 0xB0B5BB)
    static let textTertiaryNS = dynamicNS(light: 0x6A7077, dark: 0x8F959C)
    /// Field names in the JSON view.
    static let keyNS = dynamicNS(light: 0x7A2E8E, dark: 0xD9A5EC)
    /// Strings: in light, dark enough to read at 4.5:1 or more on their own 12% tint too (a search plan's steps).
    static let stringNS = dynamicNS(light: 0x0A743B, dark: 0x8ED9A6)
    static let numberNS = dynamicNS(light: 0x1557B0, dark: 0x8CBDFF)
    static let boolNS = dynamicNS(light: 0xA33EA1, dark: 0xF0A6EE)
    static let dateNS = dynamicNS(light: 0xA04E00, dark: 0xF6B26B)
    static let objectIdNS = dynamicNS(light: 0x8A5300, dark: 0xE6BF6E)
    /// Nulls and comments: the quietest text's color.
    static let nullNS = dynamicNS(light: 0x6A7077, dark: 0x8F959C)
    static let binaryNS = dynamicNS(light: 0x5B4BB7, dark: 0xB7ADFF)
    static let regexNS = dynamicNS(light: 0xB3261E, dark: 0xFF9E95)
    static let codeNS = dynamicNS(light: 0x5D4037, dark: 0xD7B8AA)
    /// Punctuation in the JSON view: braces, brackets, colons and commas.
    static let punctuationNS = dynamicNS(light: 0x6A7178, dark: 0x9AA0A7)

    // MARK: Connections

    /// A connection's color, shown as a dot in the sidebar and a stripe on its tabs.
    static func connectionColor(_ color: ConnectionColor?) -> Color? {
        guard let color else { return nil }
        return Color(nsColor: connectionColorNS(color))
    }

    static func connectionColorNS(_ color: ConnectionColor) -> NSColor {
        switch color {
        case .red: dynamicNS(light: 0xE5484D, dark: 0xFF6369)
        case .orange: dynamicNS(light: 0xF76B15, dark: 0xFF8B3E)
        case .yellow: dynamicNS(light: 0xE2A400, dark: 0xFFC53D)
        case .green: dynamicNS(light: 0x30A46C, dark: 0x4CC38A)
        case .teal: dynamicNS(light: 0x12A594, dark: 0x0BD8B6)
        case .blue: dynamicNS(light: 0x0A8AC9, dark: 0x3DC3F2)
        case .purple: dynamicNS(light: 0x8E4EC6, dark: 0xBF7AF0)
        case .pink: dynamicNS(light: 0xD6409F, dark: 0xF279C2)
        case .graphite: dynamicNS(light: 0x8B8D98, dark: 0xA0A2AB)
        }
    }

    // MARK: Fonts

    /// The monospaced font the JSON view, the query bar and values use.
    static func codeFont(_ size: CGFloat = 12, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }
}

extension Font {
    /// The window's fonts: the system font at the sizes PuggleDB's layout is drawn for.
    static func db(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }

    /// The monospaced font for code and values.
    static func code(_ size: CGFloat = 12, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}
