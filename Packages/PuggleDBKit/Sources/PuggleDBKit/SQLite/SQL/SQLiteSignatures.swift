import Foundation

/// Parameter Info for a call to one of SQLite's functions: the call as it's written, each argument's place in it, the
/// argument the cursor is on, and a sentence about the function.
public struct SQLiteSignatureHelp: Hashable, Sendable {
    /// The function's name, in lower case.
    public var name: String
    /// The call on one line: `substr(X, START[, LENGTH])`.
    public var label: String
    /// Each argument's UTF-16 range in `label`, in order.
    public var parameterRanges: [NSRange]
    /// The argument the cursor is on, as an index into `parameterRanges`; nil when the call has more arguments than the
    /// function takes.
    public var activeParameter: Int?
    public var summary: String

    public init(name: String, label: String, parameterRanges: [NSRange], activeParameter: Int?, summary: String) {
        self.name = name
        self.label = label
        self.parameterRanges = parameterRanges
        self.activeParameter = activeParameter
        self.summary = summary
    }
}

/// Finds the call the cursor is in and what SQLite's function list says about it.
public enum SQLiteSignatures {
    /// Parameter Info for the innermost call to a built-in function around `cursor` (a UTF-16 offset); nil outside one.
    public static func signatureHelp(in text: String, cursor: Int) -> SQLiteSignatureHelp? {
        let source = SQLiteSource(text)
        var open: [(name: String?, commas: Int)] = []
        var previous: SQLiteSource.Token?
        for token in source.tokens where token.kind != .comment && token.end <= cursor {
            if source.isMark(token, "(") {
                open.append((previous.flatMap { source.word($0) }, 0))
            } else if source.isMark(token, ")") {
                _ = open.popLast()
            } else if source.isMark(token, ","), !open.isEmpty {
                open[open.count - 1].commas += 1
            } else if source.isMark(token, ";") {
                open.removeAll()
            }
            previous = token
        }
        for call in open.reversed() {
            guard let name = call.name, let functions = SQLiteFunctions.byName[name] else { continue }
            let function = functions.first { parameterRanges(in: $0.signature).count > call.commas || $0.signature.contains("...") } ?? functions[functions.count - 1]
            let ranges = parameterRanges(in: function.signature)
            return SQLiteSignatureHelp(name: name, label: function.signature, parameterRanges: ranges,
                                       activeParameter: activeParameter(commas: call.commas, count: ranges.count, function: function), summary: function.summary)
        }
        return nil
    }

    /// The UTF-16 ranges of a signature's arguments: the names between its parentheses.
    static func parameterRanges(in signature: String) -> [NSRange] {
        let units = Array(signature.utf16)
        guard let open = units.firstIndex(of: 40) else { return [] }
        var ranges: [NSRange] = []
        var index = open + 1
        while index < units.count {
            let unit = units[index]
            let isNameUnit = (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || (unit >= 48 && unit <= 57) || unit == 95 || unit == 42
            guard isNameUnit else {
                index += 1
                continue
            }
            let start = index
            while index < units.count, (units[index] >= 65 && units[index] <= 90) || (units[index] >= 97 && units[index] <= 122)
                || (units[index] >= 48 && units[index] <= 57) || units[index] == 95 || units[index] == 42 { index += 1 }
            ranges.append(NSRange(location: start, length: index - start))
        }
        return ranges
    }

    /// The argument `commas` commas in: the last ones again and again for a function whose arguments repeat.
    static func activeParameter(commas: Int, count: Int, function: SQLiteFunctions.Function) -> Int? {
        if commas < count { return commas }
        guard function.signature.contains("...") else { return nil }
        let group = min(SQLiteFunctions.repeatsPairs.contains(function.name) ? 2 : 1, count)
        guard group > 0 else { return nil }
        let first = count - group
        return first + (commas - first) % group
    }
}
