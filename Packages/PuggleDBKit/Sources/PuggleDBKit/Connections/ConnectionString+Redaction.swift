import Foundation

extension ConnectionString {
    public static let redactionMark = "****"

    /// Hides credentials in any text that may contain connection strings, such as an error
    /// message: the password becomes `****` (`mongodb://user:****@host`), and so do the values
    /// of options that carry secrets. Works on malformed strings too, and hides
    /// more rather than less when a string is ambiguous.
    public static func redactingCredentials(in text: String) -> String {
        var output = ""
        var remaining = text[...]
        while let match = remaining.range(of: "mongodb", options: .caseInsensitive) {
            output += remaining[..<match.lowerBound]
            let afterWord = remaining[match.upperBound...]
            guard let schemeEnd = schemeEnd(in: afterWord) else {
                output += remaining[match]
                remaining = afterWord
                continue
            }
            // Only whitespace ends the string: a password or a secret option may hold a quote,
            // < > or `, so stopping at prose punctuation would show what follows it.
            let uriEnd = afterWord[schemeEnd...].firstIndex(where: \.isWhitespace) ?? afterWord.endIndex
            output += remaining[match.lowerBound..<schemeEnd]
            output += redactedURIBody(afterWord[schemeEnd..<uriEnd])
            remaining = afterWord[uriEnd...]
        }
        return output + remaining
    }

    /// The end of `://` or `+srv://` right after the word "mongodb", if present.
    private static func schemeEnd(in text: Substring) -> String.Index? {
        for suffix in ["://", "+srv://"] {
            if let range = text.range(of: suffix, options: [.anchored, .caseInsensitive]) {
                return range.upperBound
            }
        }
        return nil
    }

    /// Everything after the scheme: user info, hosts, path and options.
    private static func redactedURIBody(_ body: Substring) -> String {
        var body = String(body)
        if let passwordRange = passwordRange(in: body) {
            body.replaceSubrange(passwordRange, with: redactionMark)
        }
        return redactingSecretOptions(in: body)
    }

    /// The password's range: after the first `:`, up to the last `@`. A password with an
    /// unencoded `/`, `?` or `@` makes the string ambiguous, so this may also hide hosts, the
    /// database or options, but it never shows any part of a password.
    private static func passwordRange(in body: String) -> Range<String.Index>? {
        guard let at = body.lastIndex(of: "@"), let colon = body[..<at].firstIndex(of: ":") else { return nil }
        return body.index(after: colon)..<at
    }

    private static func redactingSecretOptions(in body: String) -> String {
        guard let queryStart = body.firstIndex(of: "?") else { return body }
        let pairs = body[body.index(after: queryStart)...].split(separator: "&", omittingEmptySubsequences: false)
        let redactedPairs = pairs.map { pair -> String in
            guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
            let key = PercentEncoding.decode(pair[..<equals]).map(ConnectionOption.normalize) ?? ""
            guard secretBearingOptionKeys.contains(key) else { return String(pair) }
            return pair[...equals] + redactionMark
        }
        return body[...queryStart] + redactedPairs.joined(separator: "&")
    }
}
