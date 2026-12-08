import Foundation

/// One token of an expression's text, with where it is in UTF-16 offsets.
struct DynamoDBExpressionToken: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// A bare name: a letter, then letters, digits and underscores.
        case identifier
        /// `#` and letters, digits and underscores: an ExpressionAttributeNames key.
        case namePlaceholder
        /// `:` and letters, digits and underscores: an ExpressionAttributeValues key.
        case valuePlaceholder
        /// Digits: only a list index takes them.
        case integer
        case openParenthesis
        case closeParenthesis
        case openBracket
        case closeBracket
        case comma
        case dot
        case comparator(DynamoDBComparator)
        case plus
        case minus
        /// A character no token starts with.
        case unexpected
        /// The end of the text.
        case end
    }

    var kind: Kind
    /// The token's text; "<EOF>" at the end, as DynamoDB's messages write it.
    var text: String
    /// Where the token is, in UTF-16 offsets.
    var range: Range<Int>

    /// Whether the token is the bare word `word`, in any case (keywords are case-insensitive).
    func isKeyword(_ word: String) -> Bool {
        kind == .identifier && text.caseInsensitiveCompare(word) == .orderedSame
    }
}

/// Splits an expression's text into tokens. White space between tokens is skipped. Names, placeholders and numbers are
/// ASCII; anything else becomes an `unexpected` token for the parser to report.
enum DynamoDBExpressionLexer {
    static func tokens(_ text: String) -> [DynamoDBExpressionToken] {
        let scalars = Array(text.unicodeScalars)
        // The UTF-16 offset each scalar starts at, and one past the end.
        var offsets: [Int] = []
        offsets.reserveCapacity(scalars.count + 1)
        var offset = 0
        for scalar in scalars {
            offsets.append(offset)
            offset += scalar.utf16.count
        }
        offsets.append(offset)

        var tokens: [DynamoDBExpressionToken] = []
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if isSpace(scalar) {
                index += 1
                continue
            }
            let start = index
            let (kind, end) = token(at: start, in: scalars)
            var unicode = String.UnicodeScalarView()
            unicode.append(contentsOf: scalars[start..<end])
            tokens.append(DynamoDBExpressionToken(kind: kind, text: String(unicode), range: offsets[start]..<offsets[end]))
            index = end
        }
        tokens.append(DynamoDBExpressionToken(kind: .end, text: "<EOF>", range: offset..<offset))
        return tokens
    }

    /// The kind of the token starting at `start`, and the index just past it.
    private static func token(at start: Int, in scalars: [Unicode.Scalar]) -> (DynamoDBExpressionToken.Kind, Int) {
        func next(_ scalar: Unicode.Scalar) -> Bool { start + 1 < scalars.count && scalars[start + 1] == scalar }
        func wordEnd(from index: Int) -> Int {
            var end = index
            while end < scalars.count, isWordCharacter(scalars[end]) { end += 1 }
            return end
        }
        switch scalars[start] {
        case "(": return (.openParenthesis, start + 1)
        case ")": return (.closeParenthesis, start + 1)
        case "[": return (.openBracket, start + 1)
        case "]": return (.closeBracket, start + 1)
        case ",": return (.comma, start + 1)
        case ".": return (.dot, start + 1)
        case "+": return (.plus, start + 1)
        case "-": return (.minus, start + 1)
        case "=": return (.comparator(.equal), start + 1)
        case "<":
            if next(">") { return (.comparator(.notEqual), start + 2) }
            if next("=") { return (.comparator(.lessOrEqual), start + 2) }
            return (.comparator(.less), start + 1)
        case ">":
            if next("=") { return (.comparator(.greaterOrEqual), start + 2) }
            return (.comparator(.greater), start + 1)
        case let prefix where prefix == "#" || prefix == ":":
            let end = wordEnd(from: start + 1)
            guard end > start + 1 else { return (.unexpected, start + 1) }
            return (prefix == "#" ? .namePlaceholder : .valuePlaceholder, end)
        case let scalar where isLetter(scalar):
            return (.identifier, wordEnd(from: start))
        case let scalar where isDigit(scalar):
            var end = start
            while end < scalars.count, isDigit(scalars[end]) { end += 1 }
            return (.integer, end)
        default:
            return (.unexpected, start + 1)
        }
    }

    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    static func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
        isLetter(scalar) || isDigit(scalar) || scalar == "_"
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
    }

    /// Whether `key` is a well-formed placeholder: `prefix` and one or more letters, digits and underscores.
    static func isPlaceholder(_ key: String, prefix: Unicode.Scalar) -> Bool {
        let scalars = Array(key.unicodeScalars)
        return scalars.count > 1 && scalars[0] == prefix && scalars.dropFirst().allSatisfy(isWordCharacter)
    }
}
