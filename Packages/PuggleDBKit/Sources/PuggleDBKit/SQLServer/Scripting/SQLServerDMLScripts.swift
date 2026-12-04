import Foundation

// MARK: Public types

/// A procedure’s parameter, as the Execute Procedure sheet lists it.
public struct SQLServerProcedureParameter: Hashable, Sendable, Identifiable {
    /// "@customer_id".
    public var name: String
    /// The type as T-SQL writes it: "int", "nvarchar(50)", "[dbo].[OrderLines]".
    public var typeName: String
    /// An OUTPUT parameter, whose value comes back after the call.
    public var isOutput: Bool
    /// A table-valued parameter (READONLY): it takes rows, declared as a table variable.
    public var isReadOnly: Bool
    /// The procedure declares a default, so the parameter may be left out.
    public var hasDefault: Bool
    /// The default as the procedure writes it ("NULL", "N'all'"), when it has one.
    public var defaultValue: String?

    /// The parameter’s name, which is unique in its procedure.
    public var id: String { name }

    /// A parameter as the sheet lists it.
    public init(name: String, typeName: String, isOutput: Bool = false, isReadOnly: Bool = false, hasDefault: Bool = false, defaultValue: String? = nil) {
        self.name = name
        self.typeName = typeName
        self.isOutput = isOutput
        self.isReadOnly = isReadOnly
        self.hasDefault = hasDefault
        self.defaultValue = defaultValue
    }

    /// The type’s name without its size, for literals: "nvarchar" for "nvarchar(50)".
    var baseType: String { SQLServerScriptText.baseType(typeName) }
}

/// What a parameter gets when a procedure runs.
public enum SQLServerProcedureArgument: Hashable, Sendable {
    /// A value, written as its type needs (`42`, `N'text'`, `0x0A`); an output parameter starts with it.
    case value(String)
    case null
    /// Left out, so the procedure’s default applies.
    case `default`
}

// MARK: Templates and object actions

/// The SQL of Script As SELECT, INSERT, UPDATE, DELETE and EXECUTE (templates whose `<name, type, default>` parameters
/// Specify Values fills in), Select Top, and Execute Procedure from parameter values.
enum SQLServerDMLScripts {
    typealias Column = SQLServerTableDefinition.Column

    /// Reads a table’s or view’s columns.
    static func columns(of object: RelationalObjectRef, isView: Bool, context: SQLServerScriptContext, session: any RelationalSession) async throws -> [Column] {
        try await SQLServerTableDefinition.read(isView ? .view : .table, schema: object.schema, name: object.name, database: object.database, parts: [],
                                                context: context, session: session).columns
    }

    /// The columns a SELECT names: what `SELECT *` returns (hidden period columns, a graph table’s own columns and
    /// dropped ledger columns left out, sparse columns left to their column set), graph pseudo-columns by their names.
    static func selectableColumns(_ columns: [Column], isEdge: Bool) -> [String] {
        let hasColumnSet = columns.contains(where: \.isColumnSet)
        return columns.compactMap { column in
            if column.isDroppedLedgerColumn || column.isHidden { return nil }
            if column.isGraphColumn { return column.isGraphPseudoColumn ? pseudoName(column, isEdge: isEdge) : nil }
            if hasColumnSet, column.isSparse { return nil }
            return SQLServerScriptText.quote(column.name)
        }
    }

    /// The columns an INSERT writes: not computed, row version, identity or generated-always columns; a column set’s
    /// sparse columns rather than the set; an edge’s `$from_id` and `$to_id`.
    static func insertableColumns(_ columns: [Column], isEdge: Bool) -> [Column] {
        columns.filter { column in
            if column.isGraphColumn { return isEdge && (column.graphType == 5 || column.graphType == 8) }
            return !column.isComputed && !column.isRowVersion && !column.isIdentity && column.generatedAlwaysType == 0 && !column.isColumnSet
                && !column.isDroppedLedgerColumn
        }
    }

    static func pseudoName(_ column: Column, isEdge: Bool) -> String {
        switch column.graphType {
        case 2: isEdge ? "$edge_id" : "$node_id"
        case 5: "$from_id"
        default: "$to_id"
        }
    }

    static func name(_ column: Column, isEdge: Bool) -> String {
        column.isGraphColumn ? pseudoName(column, isEdge: isEdge) : SQLServerScriptText.quote(column.name)
    }

    // MARK: Script As

    static func select(_ object: SQLServerQualifiedName, columns: [Column], isEdge: Bool) -> String {
        let names = selectableColumns(columns, isEdge: isEdge)
        let list = names.isEmpty ? " *" : "\n    " + names.joined(separator: ",\n    ")
        return "SELECT\(list)\nFROM \(object.sql);"
    }

    static func insert(_ object: SQLServerQualifiedName, columns: [Column], isEdge: Bool) -> String {
        let writable = insertableColumns(columns, isEdge: isEdge)
        guard !writable.isEmpty else { return "INSERT INTO \(object.sql)\nDEFAULT VALUES;" }
        let names = writable.map { name($0, isEdge: isEdge) }
        let values = writable.map { SQLServerScriptLiterals.templateParameter($0.isGraphColumn ? pseudoName($0, isEdge: isEdge) : $0.name, type: $0.isGraphColumn ? "nvarchar(1000)" : $0.sqlType) }
        return "INSERT INTO \(object.sql) (\n    " + names.joined(separator: ",\n    ") + "\n)\nVALUES (\n    " + values.joined(separator: ",\n    ") + "\n);"
    }

    static func update(_ object: SQLServerQualifiedName, columns: [Column]) -> String {
        let writable = insertableColumns(columns, isEdge: false)
        let assignments = writable.map {
            SQLServerScriptText.quote($0.name) + " = " + SQLServerScriptLiterals.templateParameter($0.name, type: $0.sqlType)
        }
        return "UPDATE \(object.sql)\nSET\n    " + assignments.joined(separator: ",\n    ") + "\nWHERE " + searchConditions + ";"
    }

    static func delete(_ object: SQLServerQualifiedName) -> String {
        "DELETE FROM \(object.sql)\nWHERE " + searchConditions + ";"
    }

    static let searchConditions = SQLServerScriptLiterals.templateParameter("Search Conditions", type: "")

    /// EXECUTE for a procedure: a variable per parameter, then the call naming each, outputs marked.
    static func execute(_ module: SQLServerModuleDefinition) -> String {
        var lines = ["DECLARE @RC int;"]
        for parameter in module.arguments {
            lines.append("DECLARE \(parameter.name) \(parameter.sqlType);")
        }
        lines.append("")
        lines.append(SQLServerScriptText.comment("Set the parameters’ values here."))
        lines.append("")
        let arguments = module.arguments.map { "\($0.name) = \($0.name)" + ($0.isOutput ? " OUTPUT" : "") }
        lines.append("EXECUTE @RC = \(module.qualifiedName.sql)" + (arguments.isEmpty ? ";" : "\n    " + arguments.joined(separator: ",\n    ") + ";"))
        return lines.joined(separator: "\n")
    }

    /// SELECT for a function: a scalar function’s value, or a table-valued function’s rows.
    static func selectFunction(_ module: SQLServerModuleDefinition) -> String {
        let arguments = module.arguments.map { SQLServerScriptLiterals.templateParameter($0.name, type: $0.sqlType) }.joined(separator: ", ")
        if module.isTableFunction { return "SELECT *\nFROM \(module.qualifiedName.sql)(\(arguments));" }
        return "SELECT \(module.qualifiedName.sql)(\(arguments));"
    }

    // MARK: Select Top

    /// `SELECT TOP (n) [a], [b] FROM [db].[s].[t];`, the database named except on Azure SQL Database (where each
    /// connection holds one); nil rows selects them all.
    static func selectTop(_ object: RelationalObjectRef, columns: [Column], isEdge: Bool, rows: Int?, namesDatabase: Bool) -> String {
        let names = selectableColumns(columns, isEdge: isEdge)
        let top = rows.map { "TOP (\(max($0, 0))) " } ?? ""
        let from = (namesDatabase ? SQLServerScriptText.quote(object.database) + "." : "") + SQLServerScriptText.qualified(object)
        let list = names.isEmpty ? "*" : names.joined(separator: ", ")
        return "SELECT \(top)\(list)\nFROM \(from);"
    }

    // MARK: Execute Procedure

    /// A procedure’s parameters with the defaults its text declares (the catalog keeps a T-SQL procedure’s defaults only
    /// in its text).
    static func parameters(of module: SQLServerModuleDefinition) -> [SQLServerProcedureParameter] {
        let declared = module.definition.map(declaredDefaults) ?? [:]
        return module.arguments.map { parameter in
            let textDefault = declared[parameter.name.lowercased()]
            let hasDefault = parameter.hasDefault || textDefault != nil
            let defaultValue = textDefault ?? (parameter.hasDefault ? SQLServerScriptLiterals.parameterDefault(parameter.defaultValue, baseType: parameter.baseType) : nil)
            return SQLServerProcedureParameter(name: parameter.name, typeName: parameter.sqlType, isOutput: parameter.isOutput,
                                               isReadOnly: parameter.isReadOnly, hasDefault: hasDefault, defaultValue: defaultValue)
        }
    }

    /// The batch that runs a procedure with values: output parameters declared (with any value given) and selected
    /// after, table-valued ones declared for rows, defaults left out, and the return value selected last. A procedure’s
    /// argument takes no expression, so a value a literal can’t hold in one piece goes in a variable declared first,
    /// named apart from the parameters the batch declares.
    static func execute(procedure: SQLServerQualifiedName, parameters: [SQLServerProcedureParameter], arguments: [String: SQLServerProcedureArgument]) -> String {
        var lines = ["DECLARE @return_value int;"]
        var call: [String] = []
        var outputs: [String] = []
        var variables = SQLServerScriptText.variables(avoiding: parameters.map(\.name) + ["@return_value"])
        for parameter in parameters {
            let argument = arguments[parameter.name] ?? arguments[parameter.name.lowercased()] ?? (parameter.hasDefault ? .default : .null)
            if parameter.isReadOnly {
                lines.append("DECLARE \(parameter.name) \(parameter.typeName);")
                lines.append(SQLServerScriptText.comment("Add the rows for \(parameter.name) here: INSERT INTO \(parameter.name) VALUES (…);"))
                call.append("\(parameter.name) = \(parameter.name)")
                continue
            }
            if parameter.isOutput {
                var declaration = "DECLARE \(parameter.name) \(parameter.typeName)"
                if case .value(let text) = argument { declaration += " = " + SQLServerScriptLiterals.value(text, baseType: parameter.baseType) }
                lines.append(declaration + ";")
                call.append("\(parameter.name) = \(parameter.name) OUTPUT")
                outputs.append("\(parameter.name) AS \(SQLServerScriptText.quote(parameter.name))")
                continue
            }
            switch argument {
            case .default: continue
            case .null: call.append("\(parameter.name) = NULL")
            case .value(let text):
                call.append("\(parameter.name) = " + (SQLServerScriptText.splits(text) ? variables.text(text) : SQLServerScriptLiterals.value(text, baseType: parameter.baseType)))
            }
        }
        // Each DECLARE ends with a line break, which the lines’ own takes the place of.
        if !variables.declarations.isEmpty { lines.append(String(variables.declarations.dropLast())) }
        lines.append("")
        lines.append("EXEC @return_value = \(procedure.sql)" + (call.isEmpty ? ";" : "\n    " + call.joined(separator: ",\n    ") + ";"))
        lines.append("")
        if !outputs.isEmpty { lines.append("SELECT " + outputs.joined(separator: ", ") + ";") }
        lines.append("SELECT @return_value AS [Return Value];")
        return lines.joined(separator: "\n")
    }

    /// The defaults a module’s header declares, by lower-cased parameter name: `@since date = NULL` gives
    /// "@since": "NULL". Strings, comments and parentheses are skipped; the parameter list ends at AS or WITH outside
    /// parentheses.
    static func declaredDefaults(_ definition: String) -> [String: String] {
        guard let header = SQLServerScriptModuleHeader.parse(definition) else { return [:] }
        let tokens = headerTokens(String(definition[header.nameRange.upperBound...]))
        var defaults: [String: String] = [:]
        var index = 0
        var depth = 0
        var current: String?
        while index < tokens.count {
            let token = tokens[index]
            let upper = token.uppercased()
            if token == "(" { depth += 1 } else if token == ")" { depth -= 1 }
            if depth <= 0, upper == "AS" || upper == "WITH" || upper == "RETURNS" || upper == "FOR" { break }
            if depth <= 1, token.hasPrefix("@") {
                current = token.lowercased()
            } else if depth <= 1, token == "=", let name = current {
                var value: [String] = []
                var inner = 0
                index += 1
                while index < tokens.count {
                    let next = tokens[index]
                    let nextUpper = next.uppercased()
                    if next == "(" { inner += 1 }
                    if next == ")" {
                        if inner == 0 { index -= 1; break }
                        inner -= 1
                    }
                    if inner == 0, next == "," || ["OUTPUT", "OUT", "READONLY", "AS", "WITH"].contains(nextUpper) { index -= 1; break }
                    value.append(next)
                    index += 1
                }
                defaults[name] = value.joined(separator: " ").replacingOccurrences(of: "- ", with: "-")
                current = nil
            }
            index += 1
        }
        return defaults
    }

    /// Words, numbers, strings, `@names` and punctuation of a module header, comments skipped; scalar by scalar, as the
    /// server reads them.
    private static func headerTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        let scalars = Array(text.unicodeScalars)
        var index = 0
        func token(from start: Int) -> String { String(String.UnicodeScalarView(scalars[start..<index])) }
        func isWordPart(_ scalar: Unicode.Scalar) -> Bool { scalar == "." || SQLServerModuleHeader.Scanner.isWordPart(scalar) }
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.properties.isWhitespace {
                index += 1
            } else if scalar == "-", index + 1 < scalars.count, scalars[index + 1] == "-" {
                while index < scalars.count, scalars[index] != "\n", scalars[index] != "\r" { index += 1 }
            } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                var depth = 0
                while index < scalars.count {
                    if scalars[index] == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                        depth += 1
                        index += 2
                    } else if scalars[index] == "*", index + 1 < scalars.count, scalars[index + 1] == "/" {
                        depth -= 1
                        index += 2
                        if depth == 0 { break }
                    } else {
                        index += 1
                    }
                }
            } else if scalar == "'" || ((scalar == "N" || scalar == "n") && index + 1 < scalars.count && scalars[index + 1] == "'") {
                let start = index
                index += scalar == "'" ? 1 : 2
                while index < scalars.count {
                    if scalars[index] == "'" {
                        if index + 1 < scalars.count, scalars[index + 1] == "'" { index += 2; continue }
                        index += 1
                        break
                    }
                    index += 1
                }
                tokens.append(token(from: start))
            } else if scalar == "[" {
                let start = index
                index += 1
                while index < scalars.count {
                    if scalars[index] == "]" {
                        if index + 1 < scalars.count, scalars[index + 1] == "]" { index += 2; continue }
                        index += 1
                        break
                    }
                    index += 1
                }
                tokens.append(token(from: start))
            } else if isWordPart(scalar), scalar != "$" {
                let start = index
                while index < scalars.count, isWordPart(scalars[index]) { index += 1 }
                tokens.append(token(from: start))
            } else {
                tokens.append(String(scalar))
                index += 1
            }
        }
        return tokens
    }
}
