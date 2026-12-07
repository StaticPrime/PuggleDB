import Foundation

/// Parameter Info for a call in an Amazon Redshift script: the call as it's written, each argument's place in it, the
/// argument the cursor is on, and a sentence about what it does.
public struct RedshiftSQLSignatureHelp: Hashable, Sendable {
    /// The function's or procedure's name: a built-in function's as Redshift's documentation writes it (`DATEADD`), one
    /// of the database's own as its catalog does.
    public var name: String
    /// The call on one line: `DATEADD(datepart, interval, date) → TIMESTAMP`, `f_discount(price numeric, rate real) →
    /// numeric`.
    public var label: String
    /// Each argument's UTF-16 range in `label`, in order.
    public var parameterRanges: [NSRange]
    /// The argument the cursor is on, as an index into `parameterRanges`; nil when the call has more arguments than the
    /// function or procedure takes.
    public var activeParameter: Int?
    /// One sentence about what it does: a built-in function's, or the comment on one of the database's own; nil when it
    /// has none.
    public var summary: String?

    public init(name: String, label: String, parameterRanges: [NSRange], activeParameter: Int?, summary: String?) {
        self.name = name
        self.label = label
        self.parameterRanges = parameterRanges
        self.activeParameter = activeParameter
        self.summary = summary
    }
}

/// Finds the call the cursor is in, to one of Redshift's built-in functions or to one of the database's own functions
/// and procedures (`CALL name(`), as the completion catalog has them.
public enum RedshiftSQLSignatures {
    /// Parameter Info for the innermost call around `cursor` (a UTF-16 offset) to a function or procedure it knows; nil
    /// outside one.
    ///
    /// A bare name is a built-in function's first, then one of the catalog's in the search path's schemas, then in any
    /// schema; `schema.name` and `database.schema.name` are the catalog's. Of a function's overloads, the one with the
    /// fewest arguments that still has a place for the argument the cursor is on. `caseSensitive`: the session keeps
    /// quoted names' case (`enable_case_sensitive_identifier`).
    public static func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog = RelationalCompletionCatalog(),
                                     caseSensitive: Bool = false) -> RedshiftSQLSignatureHelp? {
        let source = RedshiftSQLSource(text)
        let code = source.tokens.filter { $0.kind != .comment && $0.end <= cursor }
        var open: [(callee: Callee?, commas: Int)] = []
        for (index, token) in code.enumerated() {
            if source.isMark(token, "(") {
                open.append((callee(before: index, in: code, source: source, caseSensitive: caseSensitive), 0))
            } else if source.isMark(token, ")") {
                _ = open.popLast()
            } else if source.isMark(token, ","), !open.isEmpty {
                open[open.count - 1].commas += 1
            } else if source.isMark(token, ";") {
                open.removeAll()
            }
        }
        for call in open.reversed() {
            guard let callee = call.callee else { continue }
            if let help = help(for: callee, commas: call.commas, catalog: catalog) { return help }
        }
        return nil
    }

    /// What a parenthesis may call: the name before it as Redshift resolves it, in its parts.
    struct Callee: Hashable, Sendable {
        /// `[name]`, `[schema, name]` or `[database, schema, name]`.
        var parts: [String]
        /// The name follows CALL: a procedure's.
        var isProcedure: Bool
        /// The name was written in double quotes, so it's never a built-in function's.
        var isQuoted: Bool
    }

    /// The name before the parenthesis at `index`, when one comes right before it; nil after anything else, and after
    /// the words that put a table's or a new routine's name there (`INTO t (`, `CREATE FUNCTION f (`).
    static func callee(before index: Int, in code: [RedshiftSQLSource.Token], source: RedshiftSQLSource, caseSensitive: Bool) -> Callee? {
        var position = index - 1
        guard position >= 0, let last = source.name(code[position], caseSensitive: caseSensitive) else { return nil }
        let isQuoted = code[position].kind == .quoted
        var parts = [last]
        while parts.count < 3, position >= 2, source.isMark(code[position - 1], "."),
              let part = source.name(code[position - 2], caseSensitive: caseSensitive) {
            parts.insert(part, at: 0)
            position -= 2
        }
        let before = position > 0 ? source.word(code[position - 1]) : nil
        if let before, ["into", "table", "references", "view", "function", "procedure", "exists"].contains(before) { return nil }
        return Callee(parts: parts, isProcedure: before == "call", isQuoted: isQuoted)
    }

    /// Parameter Info for a call to `callee` with `commas` commas before the cursor; nil when it names nothing known.
    static func help(for callee: Callee, commas: Int, catalog: RelationalCompletionCatalog) -> RedshiftSQLSignatureHelp? {
        if !callee.isProcedure, !callee.isQuoted, callee.parts.count == 1, let function = RedshiftSQLFunctions.byName[callee.parts[0]] {
            return RedshiftSQLSignatureHelp(name: function.name, label: function.signature, parameterRanges: parameterRanges(function.parameters, after: function.name),
                                            activeParameter: activeParameter(commas: commas, parameters: function.parameters), summary: function.summary)
        }
        let name = callee.parts[callee.parts.count - 1]
        let schema = callee.parts.count >= 2 ? callee.parts[callee.parts.count - 2] : nil
        let database = callee.parts.count == 3 ? callee.parts[0] : nil
        let candidates = catalog.routines.filter { routine in
            (routine.kind == .procedure) == callee.isProcedure && matches(routine.name, name)
                && schema.map { matches(routine.schema, $0) } ?? true
                && database.map { matches(routine.database, $0) } ?? true
        }
        guard !candidates.isEmpty else { return nil }
        // A bare name is looked up in the search path's schemas in order, then anywhere.
        func rank(_ routine: RelationalRoutine) -> Int {
            guard schema == nil else { return 0 }
            return catalog.defaultSchemas.firstIndex { matches(routine.schema, $0) } ?? catalog.defaultSchemas.count
        }
        let best = candidates.map { (routine: $0, parameters: arguments($0.arguments), rank: rank($0)) }
            .sorted { ($0.rank, $0.parameters.count) < ($1.rank, $1.parameters.count) }
        let nearest = best.filter { $0.rank == best[0].rank }
        let chosen = nearest.first { $0.parameters.count > commas } ?? nearest.max { $0.parameters.count < $1.parameters.count } ?? best[0]
        let routine = chosen.routine
        let label = routine.name + "(" + chosen.parameters.joined(separator: ", ") + ")" + (routine.result.isEmpty ? "" : " → " + routine.result)
        return RedshiftSQLSignatureHelp(name: routine.name, label: label, parameterRanges: parameterRanges(chosen.parameters, after: routine.name),
                                        activeParameter: commas < chosen.parameters.count ? commas : nil, summary: routine.comment)
    }

    /// Whether a catalog's name is the one written: the same scalars, or the same ignoring case (Redshift folds names
    /// written without quotes).
    private static func matches(_ catalogName: String, _ written: String) -> Bool {
        RedshiftSQLNames.same(catalogName, written) || catalogName.caseInsensitiveCompare(written) == .orderedSame
    }

    /// A routine's arguments as its catalog writes them (`price numeric(10,2), rate real`), one by one: split at the
    /// commas outside parentheses.
    static func arguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        for character in text {
            switch character {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case "," where depth == 0:
                result.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty || !result.isEmpty { result.append(last) }
        return result
    }

    /// The UTF-16 range of each parameter in a label that starts `name(` and lists them apart by `, `.
    static func parameterRanges(_ parameters: [String], after name: String) -> [NSRange] {
        var location = (name + "(").utf16.count
        return parameters.map { parameter in
            defer { location += parameter.utf16.count + 2 }
            return NSRange(location: location, length: parameter.utf16.count)
        }
    }

    /// The argument `commas` commas in: past the last parameter, the one that repeats (`expression…`) again and again.
    static func activeParameter(commas: Int, parameters: [String]) -> Int? {
        if commas < parameters.count { return commas }
        return parameters.lastIndex { $0.hasSuffix("…") || $0.hasSuffix("…]") }
    }
}
