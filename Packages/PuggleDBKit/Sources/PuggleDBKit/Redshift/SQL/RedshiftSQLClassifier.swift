import Foundation

/// Amazon Redshift's tokens for coloring: keywords, names (bare, `#temporary` and quoted), functions (a known function's
/// name before its parenthesis), types (a column's, a cast's, a typed literal's, a function's RETURNS), strings
/// (dollar-quoted bodies among them), numbers, parameters (`$1`, `:name`), operators, punctuation and comments.
enum RedshiftSQLClassifier {
    static func tokens(in script: RedshiftSQLScript) -> [RelationalToken] {
        zip(script.source.tokens, kinds(in: script)).map { RelationalToken(kind: $1, range: $0.range) }
    }

    /// Each token's kind, in the source's order.
    static func kinds(in script: RedshiftSQLScript) -> [RelationalTokenKind] {
        let source = script.source
        let tokens = source.tokens
        var result: [RelationalTokenKind] = []
        result.reserveCapacity(tokens.count)
        var previous: (token: RedshiftSQLSource.Token, kind: RelationalTokenKind)?
        /// For each open parenthesis: whether it's a cast's (CAST, TRY_CAST or CONVERT), so a type follows its AS or
        /// starts it.
        var open: [Bool] = []
        for (index, token) in tokens.enumerated() {
            let kind: RelationalTokenKind
            switch token.kind {
            case .comment:
                result.append(.comment)
                continue
            case .string: kind = .string
            case .number: kind = .number
            case .parameter: kind = .parameter
            case .operator: kind = .operator
            case .punctuation: kind = .punctuation
            case .quoted: kind = .quotedIdentifier
            case .word:
                let word = source.word(token) ?? ""
                let next = tokens[(index + 1)...].first { $0.kind != .comment }
                let nearDot = source.isMark(next, ".") || previous.map { source.isMark($0.token, ".") } ?? false
                if RedshiftSQLVocabulary.typeNames.contains(word), !nearDot, isTypePlace(after: previous, before: next, open: open, source: source) {
                    kind = .type
                } else if previous?.kind == .type, RedshiftSQLVocabulary.typeFollowers.contains(word) {
                    kind = .type
                } else if source.isMark(next, "("), RedshiftSQLFunctions.isFunction(word) {
                    kind = .function
                } else if RedshiftSQLVocabulary.keywords.contains(word), !nearDot {
                    kind = .keyword
                } else {
                    kind = .identifier
                }
            }
            if source.isMark(token, "(") {
                open.append(previous.map { ["cast", "try_cast", "convert"].contains(source.word($0.token) ?? "") } ?? false)
            } else if source.isMark(token, ")") {
                _ = open.popLast()
            }
            result.append(kind)
            previous = (token, kind)
        }
        return result
    }

    /// Whether a type name may come here: after a name (a column's or a parameter's), after `::`, after AS in a cast,
    /// first in CONVERT, after RETURNS, or before the string it types (`DATE '2024-03-01'`).
    private static func isTypePlace(after previous: (token: RedshiftSQLSource.Token, kind: RelationalTokenKind)?, before next: RedshiftSQLSource.Token?,
                                    open: [Bool], source: RedshiftSQLSource) -> Bool {
        if let next, next.kind == .string, !source.isDollarQuoted(next) { return true }
        guard let previous else { return false }
        switch previous.kind {
        case .identifier, .quotedIdentifier: return true
        case .operator: return source.isMark(previous.token, "::")
        case .punctuation: return source.isMark(previous.token, "(") && open.last == true
        case .keyword: return source.isWord(previous.token, "returns") || (source.isWord(previous.token, "as") && open.last == true)
        default: return false
        }
    }
}
