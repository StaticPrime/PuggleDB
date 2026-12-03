import Foundation

/// What a server’s own help says about calling its built-in functions: `HELP 'NAME'`, which every account may ask, read
/// from the help tables of the server’s version (so functions newer than PuggleDB’s own list have it too). PuggleDB keeps
/// none of it. Servers whose help tables are empty or missing have nothing to say: `hasTopics` tells.
public enum MySQLFunctionHelp {
    /// The ways a function may be called as the server’s help writes them, each with the first sentence about it; empty
    /// when the help has nothing about a function of that name.
    ///
    /// A function that shares its name with a type or a statement (`DATE`, `REPLACE`) is under a topic of its own, “DATE
    /// FUNCTION”, so up to three topics are asked for, the name’s own first. A name no built-in function can have (one with
    /// spaces or quotes) isn’t asked about.
    public static func signatures(of function: String, session: any RelationalSession) async throws -> [MySQLSignature] {
        guard !function.isEmpty, function.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return [] }
        for topic in topics(for: function) {
            let result = try await session.query("HELP " + MySQLCatalogText.literal(topic), in: "")
            guard let description = description(in: result) else { continue }
            let found = signatures(of: function, description: description)
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Whether the server’s help tables hold anything.
    public static func hasTopics(session: any RelationalSession) async throws -> Bool {
        !(try await session.query("HELP 'contents'", in: "")).rows.isEmpty
    }

    /// The topics a function may be under, in the order to ask for them.
    static func topics(for function: String) -> [String] {
        [function, function + " FUNCTION", function + "()"]
    }

    /// A topic’s text, when the reply is one topic’s (`name`, `description`, `example`) rather than a list of names.
    static func description(in result: RelationalResult) -> String? {
        guard result.rows.count == 1 else { return nil }
        return result.mySQLCatalogRows.first?.optional("description", emptyIsNil: true)
    }

    // MARK: Reading a topic

    /// The ways a function may be called in a topic’s text: the forms that name it in the first paragraph, under “Syntax:”
    /// when it has the heading, then any paragraph that’s a form of its own; each with the topic’s first sentence. Empty
    /// when the topic is about something else (a type, a statement).
    public static func signatures(of function: String, description: String) -> [MySQLSignature] {
        let paragraphs = Self.paragraphs(in: description)
        guard let first = paragraphs.first else { return [] }
        var found = forms(in: first, named: function)
        guard !found.isEmpty else { return [] }
        let rest = paragraphs.dropFirst()
        for paragraph in rest where isForm(paragraph, named: function) { found += forms(in: paragraph, named: function) }
        let summary = rest.lazy.filter { !isForm($0, named: function) }.compactMap { sentence(in: $0) }.first
        var seen: Set<String> = []
        return found.compactMap { MySQLSignature(form: $0, summary: summary) }.filter { seen.insert($0.text).inserted }
    }

    /// A text’s paragraphs, each on one line, without the “Syntax:” heading.
    private static func paragraphs(in text: String) -> [String] {
        var paragraphs: [String] = []
        var lines: [Substring] = []
        func flush() {
            let paragraph = lines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            if !paragraph.isEmpty { paragraphs.append(paragraph) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flush()
            } else if !(paragraphs.isEmpty && lines.isEmpty && trimmed == "Syntax:") {
                lines.append(line)
            }
        }
        flush()
        return paragraphs
    }

    /// The forms of a call in a line that lists them (`SUBSTRING(str,pos), SUBSTRING(str FROM pos)`), those that name the
    /// function.
    static func forms(in line: String, named function: String) -> [String] {
        var forms: [String] = []
        var current = ""
        var depth = 0
        func flush() {
            let form = current.trimmingCharacters(in: .whitespaces)
            current = ""
            let name = form.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
            guard name.caseInsensitiveCompare(function) == .orderedSame, form.dropFirst(name.count).drop(while: { $0 == " " }).first == "(" else { return }
            forms.append(form)
        }
        for character in line {
            switch character {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case "," where depth == 0, "|" where depth == 0:
                flush()
                continue
            default: break
            }
            current.append(character)
        }
        flush()
        return forms
    }

    /// Whether a paragraph is one form of a call rather than a sentence about it.
    private static func isForm(_ paragraph: String, named function: String) -> Bool {
        guard !forms(in: paragraph, named: function).isEmpty, !paragraph.hasSuffix("."), !paragraph.hasSuffix(":") else { return false }
        // “CONCAT() returns…” is about the call.
        return !paragraph.contains(". ") && !paragraph.dropFirst(function.count).hasPrefix("()")
    }

    /// A paragraph’s first sentence, when it’s prose (not a heading, a list’s item or a link).
    private static func sentence(in paragraph: String) -> String? {
        guard let first = paragraph.first, first.isUppercase, !paragraph.hasPrefix("URL:") else { return nil }
        if let end = paragraph.range(of: ". ") { return String(paragraph[..<end.lowerBound]) + "." }
        return paragraph.hasSuffix(".") ? paragraph : nil
    }
}
