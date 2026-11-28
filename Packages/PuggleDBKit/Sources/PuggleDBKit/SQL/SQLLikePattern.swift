/// A LIKE pattern as MongoDB matches it.
///
/// `%` matches any run of characters and `_` any one character; everything else matches itself, case and all. A
/// pattern without wildcards is plain equality. Any other is an anchored regular expression, with the pattern's text
/// escaped: `'pug%'` is `/^pug/`, `'%pug'` is `/pug\z/` (`\z` is the very end, where `$` would also match before a
/// final line break), and a wildcard in the middle is `.*` or `.` with the `s` option, so it matches line breaks too.
///
/// The escape character (a backslash, or the one ESCAPE names) makes the `%`, `_` or escape character after it
/// literal; before anything else it's an ordinary character. A pattern matches text only, as MongoDB's regular
/// expressions do: a number or a date never matches one.
enum SQLLikePattern: Equatable {
    case equal(String)
    case regex(BSONRegex)

    init(_ pattern: String, escape: Character = "\\") {
        enum Segment: Equatable {
            case text(String)
            case anyRun
            case anyOne
        }
        var segments: [Segment] = []
        var characters = Array(pattern)[...]
        func appendText(_ character: Character) {
            if case .text(let text)? = segments.last {
                segments[segments.count - 1] = .text(text + String(character))
            } else {
                segments.append(.text(String(character)))
            }
        }
        while let character = characters.popFirst() {
            if character == escape, let next = characters.first, next == "%" || next == "_" || next == escape {
                appendText(next)
                characters.removeFirst()
            } else if character == "%" {
                if segments.last != .anyRun { segments.append(.anyRun) }
            } else if character == "_" {
                segments.append(.anyOne)
            } else {
                appendText(character)
            }
        }
        guard segments.contains(where: { $0 == .anyRun || $0 == .anyOne }) else {
            if case .text(let text)? = segments.first { self = .equal(text) } else { self = .equal("") }
            return
        }
        let anchoredAtStart = segments.first != .anyRun
        let anchoredAtEnd = segments.last != .anyRun
        var body = ""
        var matchesAnything = false
        for (index, segment) in segments.enumerated() {
            switch segment {
            case .text(let text):
                body += Self.escaped(text)
            case .anyRun:
                if index > 0, index < segments.count - 1 {
                    body += ".*"
                    matchesAnything = true
                }
            case .anyOne:
                body += "."
                matchesAnything = true
            }
        }
        var regex = (anchoredAtStart ? "^" : "") + body + (anchoredAtEnd ? "\\z" : "")
        if regex.isEmpty { regex = "^" }
        self = .regex(BSONRegex(pattern: regex, options: matchesAnything ? "s" : ""))
    }

    /// The text with the characters regular expressions give meaning to escaped.
    static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\^$.|?*+()[]{}".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
