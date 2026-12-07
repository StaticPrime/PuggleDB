import Foundation

/// Snowflake's tokens for coloring: keywords, names (bare and quoted, stages among them), functions (a known function's
/// name before its parenthesis), types (a column's, a variable's, a cast's, a function's RETURNS), strings (`$$` bodies
/// among them), numbers, parameters (`?`, `:1`, `:name`), variables (`$name`, `$1`, and a block's `:name`), operators,
/// punctuation and comments.
enum SnowflakeTokenClassifier {
    static func tokens(in script: SnowflakeScript) -> [RelationalToken] {
        let source = script.source
        let tokens = source.tokens
        var result: [RelationalToken] = []
        result.reserveCapacity(tokens.count)
        var previous: (token: SnowflakeSource.Token, kind: RelationalTokenKind)?
        /// For each open parenthesis: whether it's a CAST's (or TRY_CAST's), and whether it follows a type, so the words
        /// inside are types too (`VECTOR(FLOAT, 3)`, `ARRAY(NUMBER)`).
        var open: [(isCast: Bool, isType: Bool)] = []
        for (index, token) in tokens.enumerated() {
            let kind: RelationalTokenKind
            switch token.kind {
            case .comment:
                result.append(RelationalToken(kind: .comment, range: token.range))
                continue
            case .string: kind = .string
            case .number: kind = .number
            case .bind:
                let text = source.text(of: token)
                let isNamed = text.hasPrefix(":") && !(text.dropFirst().first?.isNumber ?? false)
                kind = isNamed && script.inBlock.indices.contains(index) && script.inBlock[index] ? .variable : .parameter
            case .variable, .stageColumn: kind = .variable
            case .stage: kind = .identifier
            case .operator: kind = .operator
            case .punctuation: kind = .punctuation
            case .quoted: kind = .quotedIdentifier
            case .word:
                let word = source.word(token) ?? ""
                let next = tokens[(index + 1)...].first { $0.kind != .comment }
                if SnowflakeVocabulary.typeNames.contains(word), isTypePlace(after: previous, open: open, source: source) {
                    kind = .type
                } else if source.isMark(next, "("), SnowflakeFunctions.isFunction(word) {
                    kind = .function
                } else if SnowflakeVocabulary.keywords.contains(word) {
                    kind = .keyword
                } else {
                    kind = .identifier
                }
            }
            if source.isMark(token, "(") {
                open.append((previous.map { source.isWord($0.token, "cast") || source.isWord($0.token, "try_cast") } ?? false, previous?.kind == .type))
            } else if source.isMark(token, ")") {
                _ = open.popLast()
            }
            result.append(RelationalToken(kind: kind, range: token.range))
            previous = (token, kind)
        }
        return result
    }

    /// Whether a type name may come here: after a name (a column's, a variable's, a parameter's), after `::`, after AS
    /// inside a cast, after RETURNS, after another type word (`DOUBLE PRECISION`), or inside a type's parentheses.
    private static func isTypePlace(after previous: (token: SnowflakeSource.Token, kind: RelationalTokenKind)?, open: [(isCast: Bool, isType: Bool)],
                                    source: SnowflakeSource) -> Bool {
        guard let previous else { return false }
        switch previous.kind {
        case .type, .identifier, .quotedIdentifier: return true
        case .operator: return source.isMark(previous.token, "::")
        case .punctuation: return (source.isMark(previous.token, "(") || source.isMark(previous.token, ",")) && open.last?.isType == true
        case .keyword:
            if source.isWord(previous.token, "returns") { return true }
            return source.isWord(previous.token, "as") && open.last?.isCast == true
        default: return false
        }
    }
}
