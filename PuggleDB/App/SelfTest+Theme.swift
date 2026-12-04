#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

extension SelfTest {
    /// Colors as they show in one appearance, and the pairs found under 4.5:1 there (what small text needs).
    private struct ContrastProbe {
        let name: String
        let appearance: NSAppearance
        var low: [String] = []

        /// The appearances checked: light and dark.
        static var both: [ContrastProbe] {
            [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)].compactMap { name, appearance in
                NSAppearance(named: appearance).map { ContrastProbe(name: name, appearance: $0) }
            }
        }

        /// A color as it shows in this appearance, laid over `under` when it's see-through.
        func shown(_ color: Color, over under: [Double]? = nil) -> [Double] { shown(NSColor(color), over: under) }

        func shown(_ color: NSColor, over under: [Double]? = nil) -> [Double] {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            guard let resolved else { return [0, 0, 0] }
            let rgb = [resolved.redComponent, resolved.greenComponent, resolved.blueComponent].map(Double.init)
            guard let under else { return rgb }
            let alpha = Double(resolved.alphaComponent)
            return zip(rgb, under).map { $0 * alpha + $1 * (1 - alpha) }
        }

        /// The canvas, the bars and the panels.
        var grounds: [(String, [Double])] { [("canvas", shown(Theme.canvas)), ("bar", shown(Theme.bar)), ("panel", shown(Theme.surface))] }

        static func luminance(_ rgb: [Double]) -> Double {
            let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }

        mutating func expect(_ what: String, _ text: [Double], on background: [Double]) {
            let (a, b) = (Self.luminance(text), Self.luminance(background))
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            if ratio < 4.5 { low.append("\(what) in \(name): \(ratio.formatted(.number.precision(.fractionLength(2))))") }
        }

        /// Words in `color` on each ground, and on the color's own tint (`tint` of it) over each ground.
        mutating func expectOnTint(_ what: String, _ color: NSColor, tint: Double) {
            for (ground, under) in grounds {
                expect("\(what) on the \(ground)", shown(color), on: shown(color.withAlphaComponent(tint), over: under))
            }
        }
    }

    /// Words in PuggleDB's own colors read at 4.5:1 or more (what small text needs) on what they sit on, in light and dark: the
    /// quietest text on the canvas, the bars and the panels; the blue for words on those and on the blue's own tints (a tool's
    /// name in its capsule, a badge, the row a list has chosen); and white on the red behind “Production”.
    static func checkThemeContrast() {
        var low: [String] = []
        for var probe in ContrastProbe.both {
            for (ground, color) in probe.grounds {
                probe.expect("the quietest text on the \(ground)", probe.shown(Theme.textTertiary), on: color)
                probe.expect("the blue for words on the \(ground)", probe.shown(Theme.accentText), on: color)
                probe.expect("a badge's words on the \(ground)", probe.shown(Theme.accentText), on: probe.shown(Theme.accentText.opacity(0.13), over: color))
            }
            probe.expect("a tool's name in its capsule", probe.shown(Theme.accentText), on: probe.shown(Theme.accent.opacity(0.12), over: probe.shown(Theme.bar)))
            probe.expect("the blue for words on the chosen row", probe.shown(Theme.accentText), on: probe.shown(Theme.selection))
            probe.expect("“Production”", [1, 1, 1], on: probe.shown(Theme.productionFill))
            low += probe.low
        }
        check("the quietest text, the blue for words and “Production” read at 4.5:1 or more on what they sit on, in light and dark",
              low.isEmpty, low.joined(separator: "; "))
        checkStateColorsContrast()
        checkGroupColorsContrast()
        checkColoredWordsContrast()
        checkSelectedRowColors()
    }

    /// The colors that say what state or kind something is read at 4.5:1 or more too, in light and dark: words and icons in
    /// the danger, warning and success colors on the canvas, the bars and the panels and on their own tints (a bar's 8%, a
    /// badge's 14%), the explorer's badges; nulls and comments, also on a list's other rows; words in `onAccent` on the blue
    /// behind them, also under the pointer, and on the colored squares of the Workbench's completions; and Redis's type
    /// badges (key types and search field types) on their tints.
    static func checkStateColorsContrast() {
        var low: [String] = []
        for var probe in ContrastProbe.both {
            for (state, color) in [("danger", Theme.dangerNS), ("warning", Theme.warningNS), ("success", Theme.successNS)] {
                probe.expectOnTint("\(state) words", color, tint: 0)
                probe.expectOnTint("\(state) words on its 8% tint", color, tint: 0.08)
                probe.expectOnTint("\(state) words on its 14% tint", color, tint: 0.14)
            }
            for style in [RelationalExplorerBadge.Style.info, .warning, .critical] {
                probe.expectOnTint("an explorer badge (\(style))", RelationalExplorerBadgeView.color(style), tint: 0.14)
            }
            // A list's rows, on a panel; its other rows' color is see-through in dark, laid over the rows'.
            let alternating = NSColor.alternatingContentBackgroundColors
            let rows = probe.shown(alternating.first ?? .controlBackgroundColor, over: probe.shown(Theme.surface))
            let otherRows = probe.shown(alternating.last ?? .controlBackgroundColor, over: rows)
            for (ground, under) in probe.grounds + [("rows", rows), ("other rows", otherRows)] {
                probe.expect("a null on the \(ground)", probe.shown(Theme.nullNS), on: under)
            }
            probe.expect("onAccent on the blue behind it", probe.shown(Theme.onAccent), on: probe.shown(Theme.accentFill))
            probe.expect("onAccent on the blue under the pointer", probe.shown(Theme.onAccent),
                         on: probe.shown(Theme.accentFill.opacity(0.88), over: probe.shown(Theme.bar)))
            for (kind, fill) in [("command", Theme.accentFillNS), ("keyword", Theme.keyNS), ("key", Theme.stringNS), ("index", Theme.objectIdNS),
                                 ("field", Theme.numberNS)] {
                probe.expect("a completion's \(kind) letter", probe.shown(Theme.onAccentNS), on: probe.shown(fill))
            }
            let keyTypes: [RedisKeyType?] = [.string, .hash, .list, .set, .sortedSet, .stream, .json, .timeSeries, .vectorSet, RedisTypeStyle.arrayType,
                                             .bloomFilter, .graph, RedisKeyType(rawValue: "self-test-type"), nil]
            for type in keyTypes {
                probe.expectOnTint("Redis's \(RedisTypeStyle.label(type)) badge", RedisTypeStyle.colorNS(type), tint: 0.14)
            }
            for type in RedisIndexFieldType.allCases {
                probe.expectOnTint("Redis's \(type.rawValue) field badge", NSColor(RedisSearchStyle.color(type)), tint: 0.14)
            }
            low += probe.low
        }
        check("words and icons in the danger, warning and success colors, nulls, words on the blue and Redis's type badges read at 4.5:1 or more, in light and dark",
              low.isEmpty, low.joined(separator: "; "))
    }

    /// The query builders' group colors (ALL, ANY, NONE), which words take too (Redis's OPTIONAL capsule and a search
    /// plan's steps on their 12–13% tints, the Command Helper's Multiple), read at 4.5:1 or more on the canvas, the bars
    /// and the panels and on their own tints up to 14%, in light and dark.
    static func checkGroupColorsContrast() {
        var low: [String] = []
        for var probe in ContrastProbe.both {
            for (match, color) in [("ALL", Theme.groupAll), ("ANY", Theme.groupAny), ("NONE", Theme.groupNone)] {
                probe.expectOnTint("\(match) words", NSColor(color), tint: 0)
                probe.expectOnTint("\(match) words on its 14% tint", NSColor(color), tint: 0.14)
            }
            low += probe.low
        }
        check("the query builders' group colors (ALL, ANY, NONE) read at 4.5:1 or more as words, plain and on their own tints, in light and dark",
              low.isEmpty, low.joined(separator: "; "))
    }

    /// Words PuggleDB colors by what they are read at 4.5:1 or more, in light and dark, on the canvas, the bars, the
    /// panels and a text view's background, each read back from where it's colored: in the blue for words, SQL's
    /// functions (the editor, a filter's field, SQL to read, a MongoDB SQL tab), Redis's commands, a search's `@fields`,
    /// the shell's and a code field's `$operators` and the result tabs a PostgreSQL console's statement filled; SQL's
    /// comments in SQL to read and a tool's preview, a code field's comments and a MongoDB result's document numbers;
    /// and a code view's line numbers and the Redis CLI's hint. On their own tints too: a console's “No Transaction”
    /// and a search plan's step tags (12%), a query builder's drop target's words, the Aurora badge's words on its
    /// capsule (before macOS 26) and a new row's “New” in a SQL table.
    static func checkColoredWordsContrast() {
        let font = Theme.codeFont(12)
        func color(of word: String, in text: NSAttributedString) -> NSColor? {
            let range = (text.string as NSString).range(of: word)
            guard range.location != NSNotFound else { return nil }
            return text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        let operators = NSTextStorage(string: "{ qty: { $gt: 1 } } // note")
        ShellHighlighter.highlight(operators, font: font)
        let entry = PostgresLogEntry(time: Date(), text: "SELECT 1", status: .succeeded("SELECT 1"), resultTitles: ["Result 1"])
        let words: [(String, NSColor?)] = [
            ("SQL's functions in the editor", RelationalSQLColoring.color(.function, style: .editor)),
            ("SQL's functions in a filter's field", RelationalSQLColoring.color(.function, style: .field)),
            ("SQL's functions in SQL to read", RelationalSQLColoring.color(.function, style: .text)),
            ("SQL's comments in SQL to read", RelationalSQLColoring.color(.comment, style: .text)),
            ("SQL's comments in a tool's preview", RelationalSQLColoring.color(.comment, style: .preview)),
            ("SQL's functions in a MongoDB SQL tab", SQLEditor.Coordinator.color(.function)),
            ("Redis's commands", RedisCommandSyntax.color(.command)),
            ("a search's @fields", color(of: "@title", in: RedisSearchSyntaxColors.attributed("FT.SEARCH idx \"@title:hello\"", font: font))),
            ("the shell's query operators", ShellEditor.Coordinator.color(.queryOperator)),
            ("a code field's $operators", color(of: "$gt", in: operators)),
            ("a code field's comments", color(of: "// note", in: operators)),
            ("a MongoDB result's document numbers", color(of: "/* 1 */", in: ResultsJSONController.attributedText(of: [BSONDocument()], firstNumber: 1).0)),
            ("a code view's line numbers", LineNumberRuler.numberColor),
            ("the Redis CLI's hint", RedisCLIInputTextView.hintColor),
            ("a PostgreSQL console's result tabs", color(of: "Result 1", in: PostgresConsoleOutputView.render(entry, first: true))),
        ]
        var low = words.filter { $0.1 == nil }.map { "\($0.0): not colored" }
        for var probe in ContrastProbe.both {
            let grounds = probe.grounds + [("text view", probe.shown(NSColor.textBackgroundColor))]
            for case let (what, color?) in words {
                for (ground, under) in grounds { probe.expect("\(what) on the \(ground)", probe.shown(color), on: under) }
            }
            probe.expectOnTint("“No Transaction” on its 12% tint", NSColor(Theme.textSecondary), tint: 0.12)
            probe.expect("a query builder's drop target's words", probe.shown(Theme.accentText), on: probe.shown(Theme.dropTarget, over: probe.shown(Theme.surface)))
            for (step, color) in [("a group's", NSColor(Theme.groupAll)), ("a TAG", NSColor(Theme.groupAny)), ("a NUMERIC", Theme.numberNS),
                                  ("a VECTOR", Theme.binaryNS), ("a term's", Theme.stringNS)] {
                probe.expectOnTint("\(step) plan step tag on its 12% tint", color, tint: 0.12)
            }
            let tints = MySQLAuroraBadge.capsuleTints
            for (badge, color, tint) in [("Writer", Theme.accentText, tints.writer), ("Reader", Theme.textSecondary, tints.other),
                                         ("Waking Up", Theme.warning, tints.other)] {
                probe.expectOnTint("the Aurora badge's \(badge) on its capsule", NSColor(color), tint: tint)
            }
            // A new row's “New” in a SQL table, on the row's green over a list's rows and over its other rows.
            let alternating = NSColor.alternatingContentBackgroundColors
            let rows = probe.shown(alternating.first ?? .controlBackgroundColor, over: probe.shown(Theme.surface))
            for (ground, under) in [("rows", rows), ("other rows", probe.shown(alternating.last ?? .controlBackgroundColor, over: rows))] {
                probe.expect("a new row's “New” on the \(ground)", probe.shown(RelationalGridStyle.newRowTextNS),
                             on: probe.shown(RelationalGridStyle.newRowNS.withAlphaComponent(RelationalGridRowView.tint), over: under))
            }
            low += probe.low
        }
        check("words colored by what they are (SQL's functions and comments, Redis's commands and @fields, $operators, a code field's comments, result tabs, document and line numbers, the CLI's hint) read at 4.5:1 or more, and so do “No Transaction”, a search plan's tags, a drop target's words, the Aurora badge's words and a new row's “New” on their tints, in light and dark",
              low.isEmpty, low.joined(separator: "; "))
    }

    /// A MongoDB result's words turn white on a selected row's blue and back again, as a SQL table's do, and a value being
    /// edited keeps the color its editing gave it; and an unavailable row in a SQL window's explorer (an invisible index,
    /// a disabled check) is dimmed in the system's secondary gray rather than its tertiary one, too faint to read.
    static func checkSelectedRowColors() {
        let cell = ValueCellView(identifier: NSUserInterfaceItemIdentifier("SelfTestValueCell"), showsIcon: false)
        cell.show(text: "\"pug\"", color: Theme.stringNS, monospaced: true)
        cell.backgroundStyle = .emphasized
        let selected = cell.textField?.textColor
        cell.backgroundStyle = .normal
        let unselected = cell.textField?.textColor
        cell.textField?.isEditable = true
        cell.textField?.textColor = .labelColor
        cell.backgroundStyle = .emphasized
        let editing = cell.textField?.textColor
        cell.textField?.isEditable = false
        check("a MongoDB result's value turns white on a selected row's blue and back, as a SQL table's does, and keeps its color while it's edited",
              selected == .alternateSelectedControlTextColor && unselected == Theme.stringNS && editing == .labelColor,
              "selected: \(String(describing: selected)); unselected: \(String(describing: unselected)); edited: \(String(describing: editing))")
        let row = RelationalExplorerCellView()
        row.showNode(RelationalExplorerNode(id: "self-test-index", kind: "index", title: "idx_hidden", symbol: "list.bullet", isDimmed: true),
                     count: nil, isLoading: false)
        check("an unavailable row in a SQL window's explorer is dimmed in the system's secondary gray, not its tertiary one, too faint to read",
              row.label.textColor == .secondaryLabelColor && row.icon.contentTintColor == .secondaryLabelColor, String(describing: row.label.textColor))
    }
}
#endif
