import Foundation

/// A batch’s T-SQL as the libraries take it: the parameters it uses (`@name`, found outside strings, quoted names and
/// comments), rewritten for libraries that mark parameters by position.
enum SQLServerQueryCodeSQL {
    /// The given parameters the SQL uses, in the order it first uses them, each once, named with their `@`. Names match
    /// whatever their case, as SQL Server’s usual collations compare them.
    static func used(_ sql: String, given: [RelationalParameter]) -> [(name: String, value: String?)] {
        var values: [String: (name: String, value: String?)] = [:]
        for parameter in given {
            guard let raw = parameter.name, !raw.isEmpty else { continue }
            let name = raw.hasPrefix("@") ? raw : "@" + raw
            if values[name.lowercased()] == nil { values[name.lowercased()] = (name, parameter.value) }
        }
        var used: [(name: String, value: String?)] = []
        var seen: Set<String> = []
        let source = SQLServerBuilderTokens(sql)
        for token in source.tokens where token.kind == .variable {
            let key = source.text(of: token).lowercased()
            guard let parameter = values[key], seen.insert(key).inserted else { continue }
            used.append(parameter)
        }
        return used
    }

    /// The SQL with each use of a parameter (by name, any case) replaced by `marker(name)`, and the parameters’ names in
    /// the order the markers take them: a parameter used twice is in it twice.
    static func rewritten(_ sql: String, parameters: [String], marker: (String) -> String) -> (sql: String, order: [String]) {
        let names = Dictionary(parameters.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let source = SQLServerBuilderTokens(sql)
        var result = ""
        var order: [String] = []
        var position = 0
        for token in source.tokens where token.kind == .variable {
            guard let name = names[source.text(of: token).lowercased()] else { continue }
            result += source.text(NSRange(location: position, length: token.range.location - position))
            result += marker(name)
            order.append(name)
            position = token.end
        }
        result += source.text(NSRange(location: position, length: source.text.length - position))
        return (result, order)
    }

    /// Whether running the batch returns rows: it starts with SELECT, or WITH without a statement that changes data, or
    /// runs a procedure (which may).
    static func returnsRows(_ sql: String) -> Bool {
        let list = SQLServerBuilderTokens.List(sql)
        guard let first = list.word(0) else { return false }
        switch first {
        case "select", "exec", "execute": return true
        case "with": return !(0..<list.count).contains { ["insert", "update", "delete", "merge"].contains(list.word($0) ?? "") }
        default: return false
        }
    }

    /// Whether the SQL holds a `GO` line, which only a client splits batches on: sent as it is, the server refuses it.
    static func hasBatchSeparators(_ sql: String) -> Bool {
        sql.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).contains { line in
            let words = line.split(whereSeparator: \.isWhitespace)
            guard let first = words.first, first.lowercased() == "go" else { return false }
            return words.count == 1 || (words.count == 2 && Int(words[1]) != nil) || words[1].hasPrefix("--")
        }
    }
}
