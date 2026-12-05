import Foundation

/// SQLite's tokens for coloring: keywords, names (bare and quoted), functions (a known function's name before its
/// parenthesis), types (a column's declared type, a CAST's), strings and blobs, numbers, parameters, operators,
/// punctuation and comments.
enum SQLiteTokenClassifier {
    static func tokens(in source: SQLiteSource) -> [RelationalToken] {
        var result: [RelationalToken] = []
        result.reserveCapacity(source.tokens.count)
        let tokens = source.tokens
        var previous: (token: SQLiteSource.Token, kind: RelationalTokenKind)?
        /// For each open parenthesis: whether it's a CAST's.
        var casts: [Bool] = []
        for (index, token) in tokens.enumerated() {
            let kind: RelationalTokenKind
            switch token.kind {
            case .comment:
                result.append(RelationalToken(kind: .comment, range: token.range))
                continue
            case .string, .blob: kind = .string
            case .number: kind = .number
            case .parameter: kind = .parameter
            case .operator: kind = .operator
            case .punctuation: kind = .punctuation
            case .quoted: kind = .quotedIdentifier
            case .word:
                let word = source.word(token) ?? ""
                let next = tokens[(index + 1)...].first { $0.kind != .comment }
                if source.isMark(next, "("), SQLiteFunctions.isFunction(word) {
                    kind = .function
                } else if SQLiteVocabulary.typeNames.contains(word), isTypePlace(after: previous, casts: casts, source: source) {
                    kind = .type
                } else if SQLiteVocabulary.keywords.contains(word) {
                    kind = .keyword
                } else {
                    kind = .identifier
                }
            }
            if source.isMark(token, "(") {
                casts.append(previous.map { source.isWord($0.token, "cast") } ?? false)
            } else if source.isMark(token, ")") {
                _ = casts.popLast()
            }
            result.append(RelationalToken(kind: kind, range: token.range))
            previous = (token, kind)
        }
        return result
    }

    /// Whether a type name may come here: after a column's name, after AS inside a CAST, or after another type word
    /// (`DOUBLE PRECISION`, `UNSIGNED BIG INT`).
    private static func isTypePlace(after previous: (token: SQLiteSource.Token, kind: RelationalTokenKind)?, casts: [Bool], source: SQLiteSource) -> Bool {
        guard let previous else { return false }
        switch previous.kind {
        case .type: return true
        case .identifier, .quotedIdentifier: return true
        case .keyword: return source.isWord(previous.token, "as") && casts.last == true
        default: return false
        }
    }
}
