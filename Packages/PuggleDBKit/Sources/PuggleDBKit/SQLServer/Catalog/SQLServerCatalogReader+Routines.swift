import Foundation

/// A procedure’s or function’s parameter, as the explorer and the Execute Procedure sheet show it.
public struct SQLServerParameterInfo: Hashable, Sendable, Codable {
    /// How a parameter passes its value.
    public enum Direction: String, Hashable, Sendable, Codable, CaseIterable {
        case input
        /// OUTPUT: the value can come back, and a value can go in too.
        case inputOutput
        /// A table-valued parameter (READONLY).
        case readOnly
    }

    /// The name with its `@`; empty for a function’s return value.
    public var name: String
    /// Its position, from 1; 0 for a function’s return value.
    public var position: Int
    /// The type as it was declared: a system type (`nvarchar(40)`), an alias or a table type, schema-qualified when
    /// it’s the user’s (`dbo.OrderLines`).
    public var typeName: String
    /// The base type, as the server sends values of it.
    public var type: RelationalColumnType
    /// How it passes its value.
    public var direction: Direction
    /// The default as written (`NULL`, `N'%'`); nil when the parameter has none (it must be given).
    public var defaultValue: String?
    /// Whether a default is known to exist: T-SQL defaults are read from the module’s text, so an encrypted module’s
    /// aren’t known.
    public var hasDefault: Bool

    public init(name: String, position: Int, typeName: String, type: RelationalColumnType, direction: Direction = .input, defaultValue: String? = nil,
                hasDefault: Bool = false) {
        self.name = name
        self.position = position
        self.typeName = typeName
        self.type = type
        self.direction = direction
        self.defaultValue = defaultValue
        self.hasDefault = hasDefault
    }

    /// "@since date = NULL", "@total money OUTPUT", "@lines dbo.OrderLines READONLY".
    public var declaration: String {
        var text = name + " " + typeName
        if let defaultValue { text += " = " + defaultValue }
        switch direction {
        case .input: break
        case .inputOutput: text += " OUTPUT"
        case .readOnly: text += " READONLY"
        }
        return text
    }
}

extension SQLServerCatalogReader {
    /// A schema’s procedures, functions and aggregates by name, their arguments written with defaults (read from a
    /// T-SQL module’s text, or a CLR module’s catalog), OUTPUT and READONLY, and what each returns.
    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        try await routinesWithParameters(filter: "s.name = @schema", parameters: [SQLServerCatalogText.name("@schema", schema)], database: database,
                                         session: session).map(\.routine)
    }

    /// One routine (`ref` names it) with its parameters, the return value first for a function (position 0). One that
    /// isn’t there throws an error like the server’s own.
    public func routine(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> (routine: RelationalRoutine, parameters: [SQLServerParameterInfo]) {
        let found = try await routinesWithParameters(filter: "o.object_id = OBJECT_ID(@name)", parameters: [SQLServerCatalogText.objectName(ref)],
                                                     database: ref.database, session: session)
        guard let first = found.first else { throw SQLServerCatalogErrors.missing("“\(ref.displayName)”") }
        return first
    }

    /// The parameters of a procedure or function, in order, a function’s return value first (position 0).
    public func parameters(of ref: RelationalObjectRef, session: any RelationalSession) async throws -> [SQLServerParameterInfo] {
        try await routine(ref, session: session).parameters
    }

    /// Routines `filter` picks (a condition on `o` and `s`), each with its parameters.
    func routinesWithParameters(filter: String, parameters: [RelationalParameter], database: String, session: any RelationalSession) async throws
        -> [(routine: RelationalRoutine, parameters: [SQLServerParameterInfo])] {
        let features = await SQLServerCatalogFeatures.of(session, in: database)
        let results = try await session.execute(SQLServerCatalogSQL.routines(filter: filter, features: features), parameters: parameters, in: database)
            .filter(\.hasResultSet)
        guard results.count >= 3 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "routines")) }
        return try Self.routines(results[0].catalogRows, parameters: results[1].catalogRows, columns: results[2].catalogRows, database: database)
    }

    /// Routines from the three results of `SQLServerCatalogSQL.routines`.
    static func routines(_ rows: [SQLServerCatalogRow], parameters: [SQLServerCatalogRow], columns: [SQLServerCatalogRow], database: String) throws
        -> [(routine: RelationalRoutine, parameters: [SQLServerParameterInfo])] {
        var parametersByObject: [String: [SQLServerCatalogRow]] = [:]
        for row in parameters { parametersByObject[row.optional("object_id") ?? "", default: []].append(row) }
        var columnsByObject: [String: [SQLServerCatalogRow]] = [:]
        for row in columns { columnsByObject[row.optional("object_id") ?? "", default: []].append(row) }
        return try rows.map { row in
            let id = row.optional("object_id") ?? ""
            let type = row.optional("type") ?? "P"
            let kind: RelationalRoutine.Kind = switch type {
            case "FN", "FS": .function
            case "IF", "TF", "FT": .tableFunction
            case "AF": .aggregate
            default: .procedure
            }
            let language = switch type {
            case "PC", "FS", "FT", "AF", "TA": "CLR"
            case "X": "Extended"
            default: "SQL"
            }
            let defaults = row.optional("header").flatMap(SQLServerModuleHeader.init)?.defaults ?? [:]
            let infos = (parametersByObject[id] ?? []).map { parameter($0, defaults: defaults, isCLR: language == "CLR") }
            var result = ""
            if kind == .function || kind == .aggregate, let returns = infos.first(where: { $0.position == 0 }) {
                result = returns.typeName
            } else if kind == .tableFunction {
                let list = (columnsByObject[id] ?? []).compactMap { column -> String? in
                    guard let name = column.optional("name") else { return nil }
                    return SQLServerCatalogText.quote(name) + " " + declaredType(column)
                }
                result = "TABLE(" + list.joined(separator: ", ") + ")"
            }
            let arguments = infos.filter { $0.position > 0 }.map(\.declaration).joined(separator: ", ")
            let routine = RelationalRoutine(database: database, schema: try row.text("schema_name"), name: try row.text("name"), routineID: id, kind: kind,
                                            arguments: arguments, result: result, language: language, comment: row.optional("comment"))
            return (routine, infos)
        }
    }

    /// A parameter from a row of the routines’ second result; T-SQL defaults come from the module’s header, CLR ones
    /// from the catalog.
    static func parameter(_ row: SQLServerCatalogRow, defaults: [String: String], isCLR: Bool) -> SQLServerParameterInfo {
        let name = row.optional("name") ?? ""
        let position = row.int("parameter_id") ?? 0
        let (type, _) = SQLServerCatalogTypes.columnType(row)
        let direction: SQLServerParameterInfo.Direction = row.bool("is_readonly") ? .readOnly : row.bool("is_output") && position > 0 ? .inputOutput : .input
        var defaultValue: String?
        var hasDefault = false
        if position > 0 {
            if isCLR, row.bool("has_default_value") {
                hasDefault = true
                defaultValue = row.optional("default_value").map { type.category == .text ? SQLServerCatalogText.literal($0) : $0 } ?? "NULL"
            } else if let value = defaults[name.lowercased()] {
                hasDefault = true
                defaultValue = value
            }
        }
        return SQLServerParameterInfo(name: name, position: position, typeName: declaredType(row), type: type, direction: direction,
                                      defaultValue: defaultValue, hasDefault: hasDefault)
    }

    /// The type as it was declared, from a column’s or parameter’s row: a table type or alias by its name (the user’s
    /// schema-qualified), otherwise the system type with its length.
    static func declaredType(_ row: SQLServerCatalogRow) -> String {
        if row.bool("type_is_table") {
            return (row.optional("type_schema").map { $0 + "." } ?? "") + (row.optional("type_name") ?? "")
        }
        let (type, userType) = SQLServerCatalogTypes.columnType(row)
        return userType ?? type.name
    }
}
