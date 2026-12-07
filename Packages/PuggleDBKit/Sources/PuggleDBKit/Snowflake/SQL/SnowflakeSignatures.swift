import Foundation

/// Parameter Info for a call to one of Snowflake's functions: the call as it's written, each argument's place in it, the
/// argument the cursor is on, and a sentence about the function.
public struct SnowflakeSignatureHelp: Hashable, Sendable {
    /// The function's name, in capitals.
    public var name: String
    /// The call on one line: `DATEADD(date_or_time_part, value, date_or_time_expr) → the expression's type`.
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

/// Finds the call the cursor is in and what Snowflake's function list says about it.
public enum SnowflakeSignatures {
    /// Parameter Info for the innermost call to a built-in function around `cursor` (a UTF-16 offset); nil outside one.
    public static func signatureHelp(in text: String, cursor: Int) -> SnowflakeSignatureHelp? {
        let source = SnowflakeSource(text)
        var open: [(name: String?, commas: Int)] = []
        var previous: SnowflakeSource.Token?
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
            guard let name = call.name, let function = SnowflakeFunctions.byName[name] else { continue }
            let ranges = parameterRanges(of: function)
            return SnowflakeSignatureHelp(name: function.name, label: function.signature, parameterRanges: ranges,
                                          activeParameter: activeParameter(commas: call.commas, function: function), summary: function.summary)
        }
        return nil
    }

    /// The UTF-16 range of each parameter in the function's signature.
    static func parameterRanges(of function: SnowflakeFunctions.Function) -> [NSRange] {
        var location = (function.name + "(").utf16.count
        return function.parameters.map { parameter in
            defer { location += parameter.utf16.count + 2 }
            return NSRange(location: location, length: parameter.utf16.count)
        }
    }

    /// The argument `commas` commas in: past the last parameter, the one that repeats (`expr…`) again and again.
    static func activeParameter(commas: Int, function: SnowflakeFunctions.Function) -> Int? {
        if commas < function.parameters.count { return commas }
        return function.parameters.lastIndex { $0.hasSuffix("…") || $0.hasSuffix("…]") }
    }
}
