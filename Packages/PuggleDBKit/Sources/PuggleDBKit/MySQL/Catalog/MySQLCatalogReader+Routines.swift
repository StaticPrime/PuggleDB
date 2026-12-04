import Foundation

extension MySQLCatalogReader {
    // MARK: Routines

    /// A database’s procedures and functions by name, with their arguments ("IN customer_id int, OUT total bigint")
    /// and what functions return. A procedure and a function may share a name; their `routineID` ("PROCEDURE",
    /// "FUNCTION") tells them apart.
    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        try await routineInfos(in: database, session: session).map(\.routine)
    }

    /// A database’s procedures and functions (or only `kind`’s) with what MySQL keeps about each, read in two queries.
    public func routineInfos(in database: String, kind: RelationalRoutine.Kind? = nil, session: any RelationalSession) async throws -> [MySQLRoutineInfo] {
        let type = kind.map { $0 == .procedure ? "PROCEDURE" : "FUNCTION" }
        let rows = try await session.query(MySQLCatalogSQL.routines(in: database, type: type), in: database).mySQLCatalogRows
        guard !rows.isEmpty else { return [] }
        let parameterRows = try await session.query(MySQLCatalogSQL.parameters(in: database, type: type), in: database).mySQLCatalogRows
        let parameters = Self.parametersByRoutine(parameterRows)
        return rows.compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let type = (row.optional("routine_type") ?? "PROCEDURE").uppercased()
            return Self.routineInfo(row, database: database, parameters: Self.parameters(of: name, kind: type, in: parameters))
        }
    }

    /// One routine with what MySQL keeps about it. One that isn’t there throws MySQL’s “doesn’t exist” error (1305).
    public func routineInfo(_ routine: RelationalRoutine, session: any RelationalSession) async throws -> MySQLRoutineInfo {
        let type = routine.kind == .procedure ? "PROCEDURE" : "FUNCTION"
        guard let row = try await session.query(MySQLCatalogSQL.routines(in: routine.database, type: type, name: routine.name), in: routine.database)
            .mySQLCatalogRows.first else {
            throw MySQLCatalogErrors.missing("The \(routine.kind == .procedure ? "procedure" : "function") “\(routine.name)”", number: 1305, code: "42000")
        }
        let parameterRows = try await session.query(MySQLCatalogSQL.parameters(in: routine.database, routine: routine.name, type: type),
                                                    in: routine.database).mySQLCatalogRows
        return Self.routineInfo(row, database: routine.database, parameters: Self.parameters(of: routine.name, kind: type, in: Self.parametersByRoutine(parameterRows)))
    }

    /// A routine’s parameters in order (a function’s return value left out), for Execute Procedure and Script As.
    public func parameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [MySQLRoutineParameter] {
        try await routineInfo(routine, session: session).parameters
    }

    /// Parameter rows grouped by "TYPE\0name" in UTF-8 (MySQL keeps canonically equivalent names apart), return values
    /// included at position 0.
    static func parametersByRoutine(_ rows: [MySQLCatalogRow]) -> [[UInt8]: [MySQLRoutineParameter]] {
        var grouped: [[UInt8]: [MySQLRoutineParameter]] = [:]
        for row in rows {
            guard let routine = row.optional("routine") else { continue }
            let type = (row.optional("routine_type") ?? "PROCEDURE").uppercased()
            grouped[Array((type + "\u{0}" + routine).utf8), default: []].append(
                MySQLRoutineParameter(position: row.int("position") ?? 0, mode: row.optional("mode"), name: row.optional("name"),
                                      type: row.optional("type") ?? ""))
        }
        return grouped
    }

    /// A routine’s parameters among `parametersByRoutine(_:)`’s, by its type (PROCEDURE or FUNCTION) and name.
    static func parameters(of routine: String, kind: String, in grouped: [[UInt8]: [MySQLRoutineParameter]]) -> [MySQLRoutineParameter] {
        grouped[Array((kind + "\u{0}" + routine).utf8)] ?? []
    }

    /// A routine from its row of `MySQLCatalogSQL.routines` and its parameters (with the return value).
    static func routineInfo(_ row: MySQLCatalogRow, database: String, parameters all: [MySQLRoutineParameter]) -> MySQLRoutineInfo {
        let name = row.optional("name") ?? ""
        let isProcedure = (row.optional("routine_type") ?? "PROCEDURE").uppercased() == "PROCEDURE"
        let parameters = all.filter { !$0.isReturnValue }.sorted { $0.position < $1.position }
        let returns = isProcedure ? nil : (row.optional("returns") ?? all.first(where: \.isReturnValue)?.type)
        let arguments = parameters.map { parameter in
            [isProcedure ? parameter.mode : nil, parameter.name, parameter.type].compactMap { $0 }.joined(separator: " ")
        }.joined(separator: ", ")
        let routine = RelationalRoutine(database: database, schema: "", name: name, routineID: isProcedure ? "PROCEDURE" : "FUNCTION",
                                        kind: isProcedure ? .procedure : .function, arguments: arguments, result: returns ?? "",
                                        language: row.optional("language") ?? "SQL", comment: row.optional("comment", emptyIsNil: true))
        return MySQLRoutineInfo(routine: routine, parameters: parameters, returns: returns, definer: row.optional("definer") ?? "",
                                securityType: row.optional("security_type") ?? "DEFINER", dataAccess: row.optional("data_access") ?? "CONTAINS SQL",
                                isDeterministic: row.bool("is_deterministic"), sqlMode: row.optional("sql_mode") ?? "", created: row.optional("created"),
                                lastAltered: row.optional("last_altered"))
    }

    // MARK: Events

    /// A database’s events by name, with their schedules and state.
    public func events(in database: String, session: any RelationalSession) async throws -> [MySQLEventInfo] {
        try await session.query(MySQLCatalogSQL.events(in: database), in: database).mySQLCatalogRows.compactMap { Self.event($0, database: database) }
    }

    /// One event. One that isn’t there throws MySQL’s “doesn’t exist” error (1539). A body `information_schema` gives with a
    /// “?” is read whole from `SHOW CREATE EVENT`: it keeps bodies in utf8mb3, an emoji as “?”.
    public func event(named name: String, in database: String, session: any RelationalSession) async throws -> MySQLEventInfo {
        guard let row = try await session.query(MySQLCatalogSQL.events(in: database, name: name), in: database).mySQLCatalogRows.first,
              var event = Self.event(row, database: database) else {
            throw MySQLCatalogErrors.missing("The event “\(name)”", number: 1539)
        }
        if event.body.unicodeScalars.contains("?"),
           let statement = try? await show("EVENT", database: database, name: event.name, what: "the event “\(event.name)”", session: session),
           let body = MySQLStoredProgramText.eventBody(statement.text, sqlMode: statement.sqlMode ?? event.sqlMode) {
            event.body = body
        }
        return event
    }

    /// An event from its row of `MySQLCatalogSQL.events`.
    static func event(_ row: MySQLCatalogRow, database: String) -> MySQLEventInfo? {
        guard let name = row.optional("name") else { return nil }
        let schedule: MySQLEventSchedule
        if (row.optional("event_type") ?? "").uppercased() == "ONE TIME" {
            schedule = .at(row.optional("execute_at") ?? "")
        } else {
            schedule = .every(value: row.optional("interval_value") ?? "1", field: row.optional("interval_field") ?? "DAY", starts: row.optional("starts"),
                              ends: row.optional("ends"))
        }
        return MySQLEventInfo(database: database, name: name, definer: row.optional("definer") ?? "", timeZone: row.optional("time_zone") ?? "SYSTEM",
                              schedule: schedule, status: row.optional("status") ?? "ENABLED",
                              preservesOnCompletion: (row.optional("on_completion") ?? "").uppercased() == "PRESERVE",
                              comment: row.optional("comment", emptyIsNil: true), body: row.optional("body") ?? "", lastExecuted: row.optional("last_executed"),
                              sqlMode: row.optional("sql_mode") ?? "")
    }
}
