import Foundation

/// The SQL that makes each kind of object, in Redshift's own words where it gives them:
/// - a table: SHOW TABLE's CREATE TABLE (dg/r_SHOW_TABLE.html);
/// - a view: SHOW VIEW, which gives a regular view's query alone (made into CREATE OR REPLACE VIEW here, with WITH NO
///   SCHEMA BINDING for a late-binding view) and may give a late-binding view's whole statement (kept as it is;
///   dg/r_SHOW_VIEW.html, dg/r_CREATE_VIEW.html). The shared model calls every view a view, so SHOW TABLES' subtype
///   (or SVV_MV_INFO) says which kind it is;
/// - a materialized view: `pg_get_viewdef`, which writes its CREATE MATERIALIZED VIEW
///   (dg/materialized-view-create-sql-command.html), with AUTO REFRESH YES from SVV_MV_INFO when it's left out;
/// - an external table: SHOW EXTERNAL TABLE (dg/r_SHOW_EXTERNAL_TABLE.html);
/// - a procedure: SHOW PROCEDURE with its argument types (dg/r_SHOW_PROCEDURE.html);
/// - a function: CREATE OR REPLACE FUNCTION written from `pg_proc`;
/// - a schema, a database and a table's keys from what the catalog reads.
///
/// SHOW TABLE, SHOW VIEW and SHOW PROCEDURE read the database the connection reaches, so each runs on a connection to
/// the object's database. Every statement ends with ";\n".
enum RedshiftDefinitions {
    static func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        let sql = RedshiftCatalogSQL(session: session)
        switch target {
        case .object(let ref, let kind):
            var redshiftKind = RedshiftObjectKind(relational: kind)
            if redshiftKind == .view { redshiftKind = try await RedshiftCatalogReader.viewKind(of: ref, sql: sql, session: session) }
            return try await objectDefinition(ref, kind: redshiftKind, sql: sql, session: session)
        case .routine(let routine):
            return try await session.withConnection(to: routine.database) { connection in
                routine.kind == .procedure
                    ? try await procedure(routine, sql: sql, on: connection)
                    : try await function(routine, sql: sql, on: connection)
            }
        case .schema(let database, let name):
            return try await schema(name, database: database, sql: sql, session: session)
        case .other(kind: "database", _, _, let name, _):
            return statement("CREATE DATABASE " + sql.name(name))
        case .other(let kind, _, _, let name, let parent?) where RedshiftDefinitions.constraintKinds.contains(kind):
            let facts = try await RedshiftCatalogReader.tableFacts(of: parent, session: session)
            guard let constraint = facts.constraints.first(where: { ScalarName.same($0.name, name) }) else { throw RedshiftCatalogError.unsupported(target) }
            return statement("ALTER TABLE " + sql.qualified(parent) + " ADD CONSTRAINT " + sql.name(constraint.name) + " " + constraint.definition)
        default:
            throw RedshiftCatalogError.unsupported(target)
        }
    }

    /// The explorer's kinds for a table's keys.
    static let constraintKinds: Set<String> = ["primaryKey", "uniqueKey", "foreignKey"]

    /// A table's, view's or external table's statement, on a connection to its database. An external table in the data
    /// catalog Redshift mounts, whose database takes no connections, is read across from the session's own database.
    static func objectDefinition(_ ref: RelationalObjectRef, kind: RedshiftObjectKind, sql: RedshiftCatalogSQL,
                                 session: any RelationalSession) async throws -> String {
        if kind == .externalTable {
            do {
                return try await session.withConnection(to: ref.database) { connection in
                    statement(try await showExternalTable(sql.qualified(ref), on: connection))
                }
            } catch let error as RelationalStatementError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return try await RedshiftCatalogReader.onSessionDatabase(session) { connection in
                    statement(try await showExternalTable(sql.threePart(ref), on: connection))
                }
            }
        }
        return try await session.withConnection(to: ref.database) { connection in
            try await objectDefinition(ref, kind: kind, sql: sql, on: connection)
        }
    }

    /// A table's, view's or materialized view's statement on a connection to its database.
    static func objectDefinition(_ ref: RelationalObjectRef, kind: RedshiftObjectKind, sql: RedshiftCatalogSQL,
                                 on connection: any RelationalConnection) async throws -> String {
        switch kind {
        case .table, .temporaryTable:
            return statement(try await showTable(ref, sql: sql, on: connection))
        case .view, .lateBindingView:
            return viewStatement(try await showView(ref, sql: sql, on: connection), ref: ref, kind: kind, sql: sql)
        case .materializedView:
            let text = try await materializedViewText(ref, sql: sql, on: connection)
            let info = try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.materializedViews(database: ref.database, schema: ref.schema,
                                                                                                                name: ref.name, sql: sql), on: connection)
            let autoRefresh = info?.first.map(RedshiftCatalogRows.materializedView)?.autoRefresh ?? false
            return viewStatement(text, ref: ref, kind: .materializedView, autoRefresh: autoRefresh, sql: sql)
        case .externalTable:
            return statement(try await showExternalTable(sql.qualified(ref), on: connection))
        }
    }

    // MARK: Redshift's own words

    /// SHOW TABLE's CREATE TABLE, as Redshift writes it.
    static func showTable(_ ref: RelationalObjectRef, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> String {
        try await joined(RedshiftCatalogQueries.texts("SHOW TABLE " + sql.qualified(ref), on: connection), ref: ref)
    }

    /// SHOW VIEW's text: a regular view's query, or a late-binding view's whole statement.
    static func showView(_ ref: RelationalObjectRef, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> String {
        try await joined(RedshiftCatalogQueries.texts("SHOW VIEW " + sql.qualified(ref), on: connection), ref: ref)
    }

    /// A materialized view's CREATE MATERIALIZED VIEW from `pg_get_viewdef`; SHOW VIEW's text when that gives nothing.
    static func materializedViewText(_ ref: RelationalObjectRef, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> String {
        if let text = try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.viewDefinition(schema: ref.schema, name: ref.name, sql: sql),
                                                                    on: connection)?.first?.text("definition") {
            return text
        }
        return try await showView(ref, sql: sql, on: connection)
    }

    /// SHOW EXTERNAL TABLE's CREATE EXTERNAL TABLE, without the double quotes Redshift may put around it all.
    static func showExternalTable(_ name: String, on connection: any RelationalConnection) async throws -> String {
        var text = try await RedshiftCatalogQueries.texts("SHOW EXTERNAL TABLE " + name, on: connection).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\""), text.dropFirst().uppercased().hasPrefix("CREATE") {
            text = String(text.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
        }
        guard !text.isEmpty else { throw RedshiftCatalogError(message: "Amazon Redshift gave no definition for “\(name)”.") }
        return text
    }

    /// SHOW PROCEDURE with the procedure's argument types, on a connection to its database.
    static func procedure(_ routine: RelationalRoutine, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> String {
        let name = sql.names(routine.schema, routine.name) + "(" + routine.arguments + ")"
        let text = try await RedshiftCatalogQueries.texts("SHOW PROCEDURE " + name, on: connection).joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RedshiftCatalogError(message: "Amazon Redshift gave no definition for “\(routine.signature)”.")
        }
        return statement(text)
    }

    /// CREATE OR REPLACE FUNCTION from `pg_proc`: the arguments (named when they have names), the result, the
    /// volatility, the code and its language. External functions and a model's functions have no code to show.
    static func function(_ routine: RelationalRoutine, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> String {
        let rows = try await RedshiftCatalogQueries.rows(RedshiftCatalogStatements.functionSource(schema: routine.schema, name: routine.name, sql: sql),
                                                         on: connection)
        let wanted = typeList(routine.arguments)
        guard let row = rows.first(where: { typeList($0.text("argument_type") ?? "") == wanted }) ?? (rows.count == 1 ? rows.first : nil) else {
            throw RedshiftCatalogError(message: "There’s no function “\(routine.signature)” in schema “\(routine.schema)”.")
        }
        let language = (row.text("language") ?? "").lowercased()
        guard language != "exfunc", language != "mlfunc" else {
            throw RedshiftCatalogError(message: "“\(routine.name)” runs outside Redshift, which doesn’t give its definition.")
        }
        let types = RedshiftCatalogNames.items(row.text("argument_type") ?? "")
        let names = (row.text("argument_names") ?? "").split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let arguments = types.enumerated().map { index, type in
            index < names.count && !names[index].isEmpty ? sql.name(names[index]) + " " + type : type
        }
        let volatility = switch row.text("volatility") {
        case "i": "IMMUTABLE"
        case "s": "STABLE"
        default: "VOLATILE"
        }
        let source = row["source"] ?? ""
        var tag = "$$"
        var counter = 0
        while source.contains(tag) {
            counter += 1
            tag = "$body\(counter == 1 ? "" : String(counter))$"
        }
        return "CREATE OR REPLACE FUNCTION " + sql.names(routine.schema, routine.name) + "(" + arguments.joined(separator: ", ") + ")\n"
            + "RETURNS " + (row.text("result_type") ?? routine.result) + "\n" + volatility + "\nAS " + tag + "\n"
            + source.trimmingCharacters(in: .newlines) + "\n" + tag + " LANGUAGE " + (language.isEmpty ? "sql" : language) + ";\n"
    }

    /// A local schema's CREATE SCHEMA with its owner, from SHOW SCHEMAS and `pg_user`. Redshift makes an external or
    /// shared schema from options the catalog reads don't give whole, so those aren't written out.
    static func schema(_ name: String, database: String, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws -> String {
        let schemas = try await RedshiftCatalogReader.schemaInfos(in: database, session: session).items
        guard let schema = schemas.first(where: { ScalarName.same($0.name, name) }) else {
            throw RedshiftCatalogError(message: "There’s no schema “\(name)” in database “\(database)”.")
        }
        guard schema.origin == .local else {
            throw RedshiftCatalogError(message: "Amazon Redshift doesn’t give the options schema “\(name)” was made with, so it isn’t written out.")
        }
        var text = "CREATE SCHEMA " + sql.name(name)
        if RedshiftLiterals.isPlainNumber(schema.ownerID), !schema.ownerID.contains(".") {
            let owner = try await RedshiftCatalogReader.onSessionDatabase(session) { connection in
                try await RedshiftCatalogQueries.optionalRows("SELECT usename FROM pg_user WHERE usesysid = " + schema.ownerID, on: connection)
            }
            if let owner = owner?.first?.text("usename") { text += " AUTHORIZATION " + sql.name(owner) }
        }
        return statement(text)
    }

    // MARK: Writing

    /// A view's statement from SHOW VIEW's or `pg_get_viewdef`'s text: kept as it is when it's a whole CREATE
    /// statement (a late-binding view's, a materialized view's), else made into CREATE OR REPLACE VIEW (CREATE
    /// MATERIALIZED VIEW for a materialized view). A late-binding view ends WITH NO SCHEMA BINDING, and a materialized
    /// view that refreshes on its own says AUTO REFRESH YES.
    static func viewStatement(_ text: String, ref: RelationalObjectRef, kind: RedshiftObjectKind, autoRefresh: Bool = false,
                              sql: RedshiftCatalogSQL) -> String {
        let body = withoutSemicolons(text)
        let binding = kind == .lateBindingView && body.range(of: #"(?i)\swith\s+no\s+schema\s+binding$"#, options: .regularExpression) == nil
            ? "\nWITH NO SCHEMA BINDING" : ""
        if body.lowercased().hasPrefix("create") {
            guard kind == .materializedView, autoRefresh, !body.lowercased().contains("auto refresh"),
                  let match = body.range(of: #"\s(?i:as)\s"#, options: .regularExpression) else {
                return statement(body + binding)
            }
            return statement(String(body[..<match.lowerBound]) + "\nAUTO REFRESH YES" + String(body[match.lowerBound...]))
        }
        if kind == .materializedView {
            return statement("CREATE MATERIALIZED VIEW " + sql.qualified(ref) + (autoRefresh ? "\nAUTO REFRESH YES" : "") + "\nAS\n" + body)
        }
        return statement("CREATE OR REPLACE VIEW " + sql.qualified(ref) + " AS\n" + body + binding)
    }

    /// The text trimmed, ending with ";" and a newline.
    static func statement(_ text: String) -> String {
        withoutSemicolons(text) + ";\n"
    }

    /// The text trimmed, without the semicolons it ends with.
    static func withoutSemicolons(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix(";") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// A SHOW command's rows as one text; Redshift's refusal when there's none.
    private static func joined(_ texts: [String], ref: RelationalObjectRef) throws -> String {
        let text = texts.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RedshiftCatalogError.missing(ref) }
        return text
    }

    /// Argument types to compare: lower case, without spaces around commas.
    private static func typeList(_ text: String) -> [String] {
        RedshiftCatalogNames.items(text).map { $0.lowercased() }
    }
}
