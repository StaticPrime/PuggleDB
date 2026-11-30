import AppKit
import PuggleDBKit

/// Colors SQL from the tokens a kind’s syntax reads in it (`RelationalSyntax.tokens`): keywords, names, strings,
/// numbers, comments, functions, types, parameters and variables, in the colors the rest of PuggleDB gives values.
///
/// Each place SQL is shown has its style: the console’s editor, a filter bar’s field, SQL to read in a tab or a
/// review, and the short previews of the administration tools. A kind’s client commands (T-SQL’s `GO`) are colored as
/// keywords, and variables as parameters.
enum RelationalSQLColoring {
    /// Where the SQL is shown.
    enum Style {
        /// The console’s editor: keywords in bold.
        case editor
        /// A filter bar’s field and the changes’ preview: keywords in bold, parameters in the dates’ color.
        case field
        /// SQL to read in a tab or a review: keywords not bold, comments dimmed.
        case text
        /// An administration tool’s preview: keywords in bold, functions and types in the code colors.
        case preview
    }

    /// The color a token takes; nil leaves it in the text’s color.
    static func color(_ kind: RelationalTokenKind, style: Style) -> NSColor? {
        switch (style, kind) {
        case (_, .keyword), (_, .directive): Theme.keyNS
        case (_, .string): Theme.stringNS
        case (_, .number): Theme.numberNS
        case (_, .operator), (_, .punctuation): Theme.punctuationNS
        case (.editor, .comment), (.field, .comment): Theme.nullNS
        case (.text, .comment), (.preview, .comment): .tertiaryLabelColor
        case (.preview, .function): Theme.codeNS
        case (_, .function): Theme.accentNS
        case (.preview, .type): Theme.dateNS
        case (_, .type): Theme.objectIdNS
        case (.field, .parameter), (.field, .variable): Theme.dateNS
        case (_, .parameter), (_, .variable): Theme.boolNS
        case (.editor, .quotedIdentifier), (.text, .quotedIdentifier), (.text, .identifier): Theme.textPrimaryNS
        case (_, .identifier), (_, .quotedIdentifier): nil
        }
    }

    /// Whether keywords are set in the code font’s semibold weight.
    static func boldsKeywords(_ style: Style) -> Bool {
        style != .text
    }

    /// The text’s own color, under the tokens’.
    static func baseColor(_ style: Style) -> NSColor {
        style == .preview ? .labelColor : Theme.textPrimaryNS
    }

    /// Colors all of `storage`’s text in `font`, and underlines `problem` (a zero-length one marks the character before
    /// it, so a problem at the end still shows).
    static func apply(to storage: NSTextStorage, syntax: any RelationalSyntax, style: Style, font: NSFont, problem: NSRange? = nil) {
        let all = NSRange(location: 0, length: storage.length)
        let bold = Theme.codeFont(font.pointSize, .semibold)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: baseColor(style)], range: all)
        for token in syntax.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
            guard let color = color(token.kind, style: style) else { continue }
            storage.addAttribute(.foregroundColor, value: color, range: token.range)
            if boldsKeywords(style), token.kind == .keyword || token.kind == .directive { storage.addAttribute(.font, value: bold, range: token.range) }
        }
        if let problem, storage.length > 0, problem.location <= storage.length {
            let length = min(problem.length, storage.length - problem.location)
            let marked = length > 0 ? NSRange(location: problem.location, length: length)
                : NSRange(location: max(min(problem.location, storage.length) - 1, 0), length: 1)
            storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                   .underlineColor: Theme.dangerNS], range: marked)
        }
        storage.endEditing()
    }

    /// Statements as a script: each ending with a semicolon, one after another.
    static func script(_ statements: [String]) -> String {
        statements.map { $0.hasSuffix(";") ? $0 : $0 + ";" }.joined(separator: "\n")
    }
}
