import Foundation

/// How a function or procedure is called: what Parameter Info shows while its arguments are typed.
public struct SQLServerSignature: Hashable, Sendable {
    /// One parameter, as Parameter Info shows it.
    public struct Parameter: Hashable, Sendable {
        /// Its name: `datepart`, `@objname`.
        public var name: String
        /// Its text in the signature: `[style]`, `@id int`, `@since date = NULL`.
        public var text: String
        /// It may be left out.
        public var isOptional: Bool
        /// It may be given again and again (`CONCAT(value, value…)`): the last parameter covers every argument after it.
        public var isRepeating: Bool

        /// Makes a parameter.
        public init(name: String, text: String, isOptional: Bool = false, isRepeating: Bool = false) {
            self.name = name
            self.text = text
            self.isOptional = isOptional
            self.isRepeating = isRepeating
        }
    }

    /// The name as it’s written: `DATEADD`, `sp_help`, `dbo.discount`.
    public var name: String
    public var parameters: [Parameter]
    /// What a function returns (“int”, “the date’s type”); nil for a procedure.
    public var returns: String?
    /// One sentence about what it does; nil when there’s none (a routine of the database).
    public var summary: String?
    /// It’s a procedure: EXEC calls it, without parentheses.
    public var isProcedure: Bool

    /// Makes a signature.
    public init(name: String, parameters: [Parameter], returns: String? = nil, summary: String? = nil, isProcedure: Bool = false) {
        self.name = name
        self.parameters = parameters
        self.returns = returns
        self.summary = summary
        self.isProcedure = isProcedure
    }

    /// The signature on one line: `DATEADD(datepart, number, date) → the date’s type`, `sp_help [@objname]`.
    public var label: String {
        let list = parameters.map(\.text).joined(separator: ", ")
        if isProcedure { return list.isEmpty ? name : name + " " + list }
        return name + "(" + list + ")" + (returns.map { $0.isEmpty ? "" : " → " + $0 } ?? "")
    }
}

/// Where Parameter Info is: the call being typed, and the parameter the cursor is on.
public struct SQLServerSignatureHelp: Hashable, Sendable {
    public var signature: SQLServerSignature
    /// The parameter the cursor is on, an index into `signature.parameters` (a repeating last parameter takes every
    /// argument after it); nil when the call has more arguments than parameters.
    public var activeParameter: Int?
    /// UTF-16 range of the call’s arguments typed so far: from after `(` (or after a procedure’s name) to the cursor.
    public var range: NSRange

    /// Makes Parameter Info.
    public init(signature: SQLServerSignature, activeParameter: Int?, range: NSRange) {
        self.signature = signature
        self.activeParameter = activeParameter
        self.range = range
    }
}

/// Signatures of SQL Server’s built-in functions and system procedures, and of the database’s own routines, for
/// Parameter Info.
public enum SQLServerSignatures {
    /// SQL Server’s built-in functions people call most, with their parameters and what they return.
    public static let builtInFunctions: [SQLServerSignature] = TSQLVocabulary.functions.map { signature(of: $0, isProcedure: false) }

    /// SQL Server’s system procedures people call most (sp_help, sp_executesql…), with their parameters.
    public static let systemProcedures: [SQLServerSignature] = TSQLVocabulary.systemProcedures.map { signature(of: $0, isProcedure: true) }

    /// The signature of a function or procedure by name (built-in, or one of the catalog’s routines, by its name or
    /// schema-qualified name), in any case; nil when none is known.
    public static func signature(named name: String, catalog: RelationalCompletionCatalog = RelationalCompletionCatalog()) -> SQLServerSignature? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map { part -> String in
            var text = String(part)
            if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()).replacingOccurrences(of: "]]", with: "]") }
            return text
        }
        guard let last = parts.last?.lowercased(), !last.isEmpty else { return nil }
        let schema = parts.count >= 2 ? parts[parts.count - 2].lowercased() : nil
        if let routine = catalog.routines.first(where: { $0.name.lowercased() == last && (schema == nil || schema == "" || $0.schema.lowercased() == schema) }) {
            return signature(of: routine)
        }
        if schema == nil || schema == "sys" || schema == "dbo" {
            if let procedure = TSQLVocabulary.systemProceduresByName[last] { return signature(of: procedure, isProcedure: true) }
        }
        if schema == nil, let function = TSQLVocabulary.functionsByName[last] { return signature(of: function, isProcedure: false) }
        return nil
    }

    /// Parameter Info at `cursor` (UTF-16) in `text`: the innermost function call whose parentheses hold the cursor,
    /// or the procedure an EXEC (or a batch’s first statement) calls; nil anywhere else, or for a routine nothing is
    /// known about. A procedure’s argument named `@name =` makes that parameter the active one.
    public static func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog = RelationalCompletionCatalog()) -> SQLServerSignatureHelp? {
        TSQLSignatureHelp(text: text, cursor: cursor, catalog: catalog).info()
    }

    // MARK: Building

    static func signature(of routine: TSQLVocabulary.Routine, isProcedure: Bool) -> SQLServerSignature {
        let parameters = routine.parameters.map { text -> SQLServerSignature.Parameter in
            let isOptional = text.hasPrefix("[")
            let isRepeating = text.hasSuffix("…") || text.hasSuffix("…]")
            var name = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]…"))
            if let space = name.firstIndex(of: " "), name.hasPrefix("@") { name = String(name[..<space]) }
            return SQLServerSignature.Parameter(name: name, text: text, isOptional: isOptional, isRepeating: isRepeating)
        }
        return SQLServerSignature(name: routine.name, parameters: parameters, returns: isProcedure ? nil : routine.returns, summary: routine.summary,
                                  isProcedure: isProcedure)
    }

    /// A routine of the database: its arguments as the catalog writes them (`@id int, @since date = NULL`).
    static func signature(of routine: RelationalRoutine) -> SQLServerSignature {
        var parameters: [SQLServerSignature.Parameter] = []
        var depth = 0
        var current = ""
        func add() {
            let text = current.trimmingCharacters(in: .whitespaces)
            current = ""
            guard !text.isEmpty else { return }
            let name = text.split(separator: " ").first.map(String.init) ?? text
            parameters.append(SQLServerSignature.Parameter(name: name, text: text, isOptional: text.contains("=")))
        }
        for character in routine.arguments {
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if character == ",", depth == 0 { add() } else { current.append(character) }
        }
        add()
        let isProcedure = routine.kind == .procedure
        let name = routine.schema.isEmpty ? routine.name : TSQLText.quoteIdentifier(routine.schema) + "." + TSQLText.quoteIdentifier(routine.name)
        return SQLServerSignature(name: name, parameters: parameters, returns: isProcedure ? nil : routine.result, summary: routine.comment,
                                  isProcedure: isProcedure)
    }
}

// MARK: Finding the call

/// Finds the call the cursor is in: the work behind `SQLServerSignatures.signatureHelp`.
struct TSQLSignatureHelp {
    private let source: TSQLSource
    private let list: TSQLTokenList
    private let cursor: Int
    private let catalog: RelationalCompletionCatalog

    init(text: String, cursor: Int, catalog: RelationalCompletionCatalog) {
        source = TSQLSource(text)
        list = TSQLTokenList(source)
        self.cursor = min(max(cursor, 0), source.units.count)
        self.catalog = catalog
    }

    func info() -> SQLServerSignatureHelp? {
        // Nothing inside a comment or a string.
        if let token = source.tokens.first(where: { $0.range.location < cursor && (cursor < $0.end || ($0.isUnterminated && cursor == $0.end)) }),
           [.comment, .string, .nationalString].contains(token.kind) {
            return nil
        }
        let before = (0..<list.count).filter { (list.token($0)?.end ?? Int.max) <= cursor }
        guard let last = before.last else { return nil }
        // The batch and the statement the cursor is in.
        guard let batch = list.batches.first(where: { $0.contains(last) }) ?? list.batches.last else { return nil }
        let statement = TSQLStatementParser(list: list).statements(in: batch).flatMap(\.simpleStatements)
            .last { $0.positions.lowerBound <= last } ?? TSQLStatement(kind: .simple, positions: batch, keyword: "")
        let start = statement.positions.lowerBound
        // The innermost parenthesis still open before the cursor.
        var open: [Int] = []
        for position in start...last {
            if list.isMark(position, "(") { open.append(position) } else if list.isMark(position, ")") { _ = open.popLast() }
        }
        for parenthesis in open.reversed() {
            guard let name = calledName(endingAt: parenthesis - 1), let signature = SQLServerSignatures.signature(named: name, catalog: catalog),
                  !signature.isProcedure else { continue }
            let commas = commaCount(from: parenthesis + 1, through: last)
            let range = NSRange(location: list.token(parenthesis)!.end, length: cursor - list.token(parenthesis)!.end)
            return SQLServerSignatureHelp(signature: signature, activeParameter: active(commas, of: signature), range: range)
        }
        return procedureInfo(statement: statement, last: last, isFirstInBatch: statement.positions.lowerBound == batch.lowerBound)
    }

    /// EXEC procedure arguments, or a batch’s first statement calling a procedure by name.
    private func procedureInfo(statement: TSQLStatement, last: Int, isFirstInBatch: Bool) -> SQLServerSignatureHelp? {
        var position = statement.positions.lowerBound
        if list.isWord(position, "exec") || list.isWord(position, "execute") {
            position += 1
            if list.token(position)?.kind == .variable, list.isMark(position + 1, "=") { position += 2 }
        } else if !isFirstInBatch {
            return nil
        }
        // The procedure’s dotted name.
        var end = position
        while list.isName(end) || list.token(end)?.kind == .word {
            end += 1
            guard list.isMark(end, ".") else { break }
            end += 1
        }
        guard end > position, end <= last + 1, let token = list.token(end - 1), token.end < cursor || last >= end else { return nil }
        let name = list.text(position..<end)
        guard let signature = SQLServerSignatures.signature(named: name, catalog: catalog), signature.isProcedure else { return nil }
        let range = NSRange(location: token.end, length: max(0, cursor - token.end))
        // A named argument: `@objname = …`.
        var argumentStart = end
        var index = end
        var depth = 0
        while index <= last {
            if list.isMark(index, "(") { depth += 1 } else if list.isMark(index, ")") { depth -= 1 }
            if depth == 0, list.isMark(index, ",") { argumentStart = index + 1 }
            index += 1
        }
        if argumentStart <= last, list.token(argumentStart)?.kind == .variable, list.isMark(argumentStart + 1, "=") || argumentStart == last {
            let named = list.text(argumentStart..<(argumentStart + 1)).lowercased()
            if let match = signature.parameters.firstIndex(where: { $0.name.lowercased() == named }) {
                return SQLServerSignatureHelp(signature: signature, activeParameter: match, range: range)
            }
        }
        return SQLServerSignatureHelp(signature: signature, activeParameter: active(commaCount(from: end, through: last), of: signature), range: range)
    }

    /// The dotted name of a call ending at `position` (`DATEADD`, `dbo.discount`), or nil when it isn’t a name.
    private func calledName(endingAt position: Int) -> String? {
        guard let token = list.token(position), token.kind == .word || token.kind == .bracketed else { return nil }
        var start = position
        while list.isMark(start - 1, "."), list.token(start - 2)?.kind == .word || list.token(start - 2)?.kind == .bracketed { start -= 2 }
        return list.text(start..<(position + 1))
    }

    /// The commas at the call’s own level from `start` through `end`.
    private func commaCount(from start: Int, through end: Int) -> Int {
        guard start <= end else { return 0 }
        var depth = 0
        var commas = 0
        var caseDepth = 0
        for position in start...end {
            if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
            if list.isWord(position, "case") { caseDepth += 1 } else if list.isWord(position, "end"), caseDepth > 0 { caseDepth -= 1 }
            if depth == 0, caseDepth == 0, list.isMark(position, ",") { commas += 1 }
        }
        return commas
    }

    private func active(_ commas: Int, of signature: SQLServerSignature) -> Int? {
        if commas < signature.parameters.count { return commas }
        return signature.parameters.last?.isRepeating == true ? signature.parameters.count - 1 : nil
    }
}
