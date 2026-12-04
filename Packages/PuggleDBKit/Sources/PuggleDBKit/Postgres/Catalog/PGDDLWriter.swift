import Foundation

/// Writes the SQL that creates an object as it is now (`PostgresDDL.definition`). Everything is read in one
/// read-only transaction with an empty `search_path`, so the definitions the server writes are schema-qualified and
/// the script runs the same whatever the search path of whoever runs it.
enum PGDDLWriter {
    /// Statements in groups: a blank line between groups, each statement on its own line(s) and ending with ";".
    typealias Script = [[String]]

    static func definition(of object: PGObjectRef, session: any PostgresSession) async throws -> String {
        let version = session.serverVersion.number
        let script: Script
        switch object {
        case .database(let name):
            script = try await reading(session, database: session.profile.initialDatabase) { try await database(name, $0, version: version) }
        case .role(let name):
            script = try await reading(session, database: session.profile.initialDatabase) { try await role(name, $0, version: version) }
        case .schema(let database, let name):
            script = try await reading(session, database: database) { try await schema(name, $0) }
        case .relation(let ref):
            script = try await reading(session, database: ref.database) { try await relation(ref, $0, version: version) }
        case .function(let database, let oid):
            script = try await reading(session, database: database) { try await function(oid, $0) }
        case .type(let database, let oid):
            script = try await reading(session, database: database) { try await type(oid, $0, version: version) }
        case .index(let ref, let name):
            script = try await reading(session, database: ref.database) { try await index(name, on: ref, $0) }
        case .trigger(let ref, let name):
            script = try await reading(session, database: ref.database) { try await trigger(name, on: ref, $0) }
        case .constraint(let ref, let name):
            script = try await reading(session, database: ref.database) { try await constraint(name, on: ref, $0) }
        case .extensionNamed(let database, let name):
            script = try await reading(session, database: database) { try await extensionDefinition(name, $0) }
        }
        return text(script)
    }

    static func text(_ script: Script) -> String {
        script.filter { !$0.isEmpty }.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
    }

    /// Runs `body` on a pooled connection inside `BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY` with
    /// `search_path` empty for the transaction only, and ends the transaction whatever happens.
    static func reading<T: Sendable>(_ session: any PostgresSession, database: String,
                                     _ body: @escaping @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SET LOCAL search_path = ''", parameters: [])
            do {
                let value = try await body(connection)
                _ = try await connection.execute("COMMIT", parameters: [])
                return value
            } catch {
                _ = try? await connection.execute("ROLLBACK", parameters: [])
                throw error
            }
        }
    }

    // MARK: Pieces of SQL

    static func quote(_ name: String) -> String {
        PostgresSQL.quoteIdentifier(name)
    }

    static func qualified(_ schema: String, _ name: String) -> String {
        quote(schema) + "." + quote(name)
    }

    /// `COMMENT ON <what> IS '…';`, or nothing without a comment.
    static func comment(on what: String, _ text: String?) -> [String] {
        guard let text else { return [] }
        return ["COMMENT ON \(what) IS \(PGValues.literal(text));"]
    }

    /// The name and the value of a `name=value` option: what comes before the first equals sign, whatever mark joins it,
    /// and what comes after.
    static func nameAndValue(_ option: String) -> (name: String, value: String) {
        let parts = option.unicodeScalars.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
    }

    /// `name 'value'` pairs from `key=value` options (foreign servers', tables' and columns' options).
    static func optionList(_ options: [String]) -> String {
        options.map(nameAndValue).map { quote($0.name) + " " + PGValues.literal($0.value) }.joined(separator: ", ")
    }

    /// `name='value'` storage parameters (`WITH (…)`), as `reloptions` holds them.
    static func storageParameters(_ options: [String]) -> String {
        options.map(nameAndValue).map { $0.name + "=" + PGValues.literal($0.value) }.joined(separator: ", ")
    }

    /// The text a definition function wrote, without its last semicolon and line break.
    static func withoutTerminator(_ text: String) -> String {
        var result = Substring(text)
        while let last = result.last, last.isWhitespace || last == ";" { result = result.dropLast() }
        return String(result)
    }

    static func rows(_ connection: any PostgresConnection, _ sql: String, _ parameters: [String?] = []) async throws -> [PGCatalogRow] {
        try await connection.query(sql, parameters: parameters).catalogRows
    }

    // MARK: Relations

    static func relation(_ ref: PGRelationRef, _ connection: any PostgresConnection, version: Int) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.relation(version: version), [ref.qualifiedName]).first,
              let oid = row.optional("oid") else {
            throw PGError.missing("“\(ref.qualifiedName)”", code: "42P01")
        }
        let name = qualified(try row.text("schema"), try row.text("name"))
        switch try row.text("kind") {
        case "r", "p", "f":
            return try await table(row, name: name, oid: oid, connection, version: version)
        case "v":
            return try await view(row, name: name, oid: oid, connection, version: version)
        case "m":
            return try await materializedView(row, name: name, oid: oid, connection)
        case "S":
            return try await sequence(oid: oid, connection)
        default:
            throw PGError(PGNotice(severity: "ERROR", code: "42809", message: "“\(ref.qualifiedName)” isn’t a table, view or sequence."))
        }
    }

    /// The bounds of the integer types sequences can count in.
    private static func bounds(of type: String) -> (minimum: Int64, maximum: Int64) {
        switch type {
        case "smallint": (Int64(Int16.min), Int64(Int16.max))
        case "integer": (Int64(Int32.min), Int64(Int32.max))
        default: (Int64.min, Int64.max)
        }
    }

    /// Sequence options that differ from what the server would choose: START WITH, INCREMENT BY, MINVALUE,
    /// MAXVALUE, CACHE, CYCLE. `all` writes every one, the way a sequence's own definition reads.
    static func sequenceOptions(_ row: PGCatalogRow, type: String, all: Bool) -> [String] {
        let increment = row.int64("increment") ?? 1
        let (typeMinimum, typeMaximum) = bounds(of: type)
        let defaultMinimum = increment > 0 ? 1 : typeMinimum
        let defaultMaximum = increment > 0 ? typeMaximum : -1
        let minimum = row.int64("minimum") ?? defaultMinimum
        let maximum = row.int64("maximum") ?? defaultMaximum
        let start = row.int64("start") ?? (increment > 0 ? minimum : maximum)
        var options: [String] = []
        if all || start != (increment > 0 ? minimum : maximum) { options.append("START WITH \(start)") }
        if all || increment != 1 { options.append("INCREMENT BY \(increment)") }
        if minimum != defaultMinimum { options.append("MINVALUE \(minimum)") } else if all { options.append("NO MINVALUE") }
        if maximum != defaultMaximum { options.append("MAXVALUE \(maximum)") } else if all { options.append("NO MAXVALUE") }
        let cache = row.int64("cache") ?? 1
        if all || cache != 1 { options.append("CACHE \(cache)") }
        if row.bool("cycle") { options.append("CYCLE") }
        return options
    }

    static func table(_ relation: PGCatalogRow, name: String, oid: String, _ connection: any PostgresConnection,
                      version: Int) async throws -> Script {
        let kind = try relation.text("kind")
        let isForeign = kind == "f"
        let tableName = try relation.text("name")
        let tableSchema = try relation.text("schema")
        let columns = try await rows(connection, PGDDLSQL.columns, [oid])
        let sequences = try await rows(connection, PGDDLSQL.ownedSequences, [oid])
        let constraints = try await rows(connection, PGDDLSQL.constraints, [oid])
        let indexes = try await rows(connection, PGDDLSQL.indexes, [oid])
        let triggers = try await rows(connection, PGDDLSQL.triggers(version: version), [oid])
        let policies = isForeign ? [] : try await rows(connection, PGDDLSQL.policies, [oid])

        let partitionParent = relation.optional("partition_parent")
        let ofType = relation.optional("of_type")
        let inherits = relation.array("inherits")
        let objectWord = isForeign ? "FOREIGN TABLE" : "TABLE"
        var script: Script = []

        // Serial columns' sequences come first: the columns' defaults name them.
        let serials = sequences.filter { $0.optional("dependency") == "a" }
        var serialStatements: [String] = []
        for sequence in serials {
            serialStatements.append(try createSequence(sequence))
        }
        script.append(serialStatements)

        // The columns: a partition takes its parent's as they are, a typed table its type's with their defaults and NOT
        // NULLs added; an inheriting table lists only its own.
        var elements: [String] = []
        var columnOptions: [String] = []
        for column in columns {
            let columnName = try column.text("name")
            if partitionParent != nil { continue }
            if ofType != nil {
                var options: [String] = []
                if let expression = column.optional("default_expression"), (column.optional("generated") ?? "").isEmpty {
                    options.append("DEFAULT " + expression)
                }
                if column.bool("not_null") { options.append("NOT NULL") }
                if !options.isEmpty { columnOptions.append("    \(quote(columnName)) WITH OPTIONS " + options.joined(separator: " ")) }
                continue
            }
            guard column.optional("is_local") != "f" else { continue }
            var line = "    " + quote(columnName) + " " + (try column.text("type"))
            if isForeign, case let options = column.array("foreign_options"), !options.isEmpty {
                line += " OPTIONS (" + optionList(options) + ")"
            }
            if let collation = column.optional("collation") { line += " COLLATE " + collation }
            let identity = column.optional("identity") ?? ""
            let generated = column.optional("generated") ?? ""
            if identity == "a" || identity == "d" {
                line += " GENERATED " + (identity == "a" ? "ALWAYS" : "BY DEFAULT") + " AS IDENTITY"
                if let sequence = sequences.first(where: { $0.optional("column") == columnName && $0.optional("dependency") == "i" }) {
                    var options = sequenceOptions(sequence, type: try column.text("type"), all: false)
                    let sequenceSchema = try sequence.text("schema")
                    let sequenceName = try sequence.text("name")
                    if sequenceName != "\(tableName)_\(columnName)_seq" || sequenceSchema != tableSchema {
                        options.insert("SEQUENCE NAME " + qualified(sequenceSchema, sequenceName), at: 0)
                    }
                    if !options.isEmpty { line += " (" + options.joined(separator: " ") + ")" }
                }
            } else if !generated.isEmpty, let expression = column.optional("default_expression") {
                line += " GENERATED ALWAYS AS (" + expression + ")" + (generated == "v" ? " VIRTUAL" : " STORED")
            } else if let expression = column.optional("default_expression") {
                line += " DEFAULT " + expression
            }
            if column.bool("not_null") { line += " NOT NULL" }
            elements.append(line)
        }

        // Constraints made here (not inherited, not a partition's copy of its parent's), the validated ones inline.
        var laterConstraints: [String] = []
        var constraintComments: [String] = []
        for constraint in constraints {
            guard constraint.optional("is_local") != "f", !constraint.bool("from_parent"), constraint.optional("kind") != "n" else { continue }
            let constraintName = try constraint.text("name")
            let definition = try constraint.text("definition")
            if constraint.optional("validated") == "f" || partitionParent != nil || ofType != nil {
                laterConstraints.append("ALTER \(objectWord) ONLY \(name) ADD CONSTRAINT \(quote(constraintName)) \(definition);")
            } else {
                elements.append("    CONSTRAINT \(quote(constraintName)) \(definition)")
            }
            constraintComments += comment(on: "CONSTRAINT \(quote(constraintName)) ON \(name)", constraint.optional("comment"))
        }

        var create = "CREATE "
        switch relation.optional("persistence") {
        case "u": create += "UNLOGGED "
        case "t": create += "TEMPORARY "
        default: break
        }
        create += objectWord + " " + name
        if let partitionParent {
            create += " PARTITION OF " + partitionParent + "\n" + (relation.optional("partition_bound") ?? "DEFAULT")
        } else if let ofType {
            create += " OF " + ofType
            if !columnOptions.isEmpty { create += " (\n" + columnOptions.joined(separator: ",\n") + "\n)" }
        } else {
            create += " (\n" + elements.joined(separator: ",\n") + (elements.isEmpty ? "" : "\n") + ")"
        }
        if !inherits.isEmpty { create += "\nINHERITS (" + inherits.joined(separator: ", ") + ")" }
        if let key = relation.optional("partition_key") { create += "\nPARTITION BY " + key }
        if let method = relation.optional("access_method"), method != "heap", kind != "f" { create += "\nUSING " + quote(method) }
        if case let options = relation.array("options"), !options.isEmpty { create += "\nWITH (" + storageParameters(options) + ")" }
        if let tablespace = relation.optional("tablespace") { create += "\nTABLESPACE " + quote(tablespace) }
        if isForeign, let server = relation.optional("foreign_server") {
            create += "\nSERVER " + quote(server)
            if case let options = relation.array("foreign_options"), !options.isEmpty { create += "\nOPTIONS (" + optionList(options) + ")" }
        }
        script.append([create + ";"])
        script.append(["ALTER \(objectWord) \(name) OWNER TO \(quote(try relation.text("owner")));"])

        var after = laterConstraints
        for sequence in serials {
            let sequenceName = qualified(try sequence.text("schema"), try sequence.text("name"))
            after.append("ALTER SEQUENCE \(sequenceName) OWNED BY \(name).\(quote(try sequence.text("column")));")
        }
        script.append(after)

        // Indexes a constraint doesn't make, and that aren't a partition's copy of its parent's.
        var indexStatements: [String] = []
        var indexComments: [String] = []
        for index in indexes where !index.bool("from_constraint") && !index.bool("from_parent") {
            indexStatements.append(indexDefinition(index) + ";")
            indexComments += comment(on: "INDEX " + qualified(tableSchema, try index.text("name")), index.optional("comment"))
        }
        for index in indexes where index.bool("clustered") {
            indexStatements.append("ALTER TABLE \(name) CLUSTER ON \(quote(try index.text("name")));")
        }
        script.append(indexStatements)

        var triggerStatements: [String] = []
        var triggerComments: [String] = []
        for trigger in triggers where !trigger.bool("from_parent") {
            let triggerName = try trigger.text("name")
            triggerStatements.append(try trigger.text("definition") + ";")
            triggerStatements += triggerState(trigger.optional("enabled"), trigger: triggerName, on: name)
            triggerComments += comment(on: "TRIGGER \(quote(triggerName)) ON \(name)", trigger.optional("comment"))
        }
        script.append(triggerStatements)

        var security: [String] = []
        if relation.bool("row_security") { security.append("ALTER TABLE \(name) ENABLE ROW LEVEL SECURITY;") }
        if relation.bool("force_row_security") { security.append("ALTER TABLE \(name) FORCE ROW LEVEL SECURITY;") }
        var policyComments: [String] = []
        for policy in policies {
            let policyName = try policy.text("name")
            security.append(policyDefinition(policy, name: policyName, table: name))
            policyComments += comment(on: "POLICY \(quote(policyName)) ON \(name)", policy.optional("comment"))
        }
        // Foreign tables have none (theirs reads "nothing", and can't be set).
        switch isForeign ? nil : relation.optional("replica_identity") {
        case "n": security.append("ALTER TABLE \(name) REPLICA IDENTITY NOTHING;")
        case "f": security.append("ALTER TABLE \(name) REPLICA IDENTITY FULL;")
        case "i":
            if let index = relation.optional("replica_index") { security.append("ALTER TABLE \(name) REPLICA IDENTITY USING INDEX \(index);") }
        default: break
        }
        script.append(security)

        var comments = comment(on: objectWord + " " + name, relation.optional("comment"))
        for column in columns {
            comments += comment(on: "COLUMN \(name).\(quote(try column.text("name")))", column.optional("comment"))
        }
        for sequence in serials {
            comments += comment(on: "SEQUENCE " + qualified(try sequence.text("schema"), try sequence.text("name")), sequence.optional("comment"))
        }
        script.append(comments + constraintComments + indexComments + triggerComments + policyComments)
        return script
    }

    /// `pg_get_indexdef`'s statement; on a partitioned table without ONLY, so it makes the partitions' indexes too.
    static func indexDefinition(_ row: PGCatalogRow) -> String {
        let definition = row.optional("definition") ?? ""
        return row.optional("kind") == "I" ? withoutOnly(definition) : definition
    }

    /// An index's CREATE INDEX without the ONLY after its ON, by its words: a name holding " ON ONLY " stays as it is.
    static func withoutOnly(_ definition: String) -> String {
        let source = PGSource(definition)
        let tokens = source.tokens.filter { $0.kind != .comment }
        guard let on = tokens.firstIndex(where: { source.isWord($0, "on") }), on + 2 < tokens.count, source.isWord(tokens[on + 1], "only") else {
            return definition
        }
        return String(decoding: source.units[..<tokens[on + 1].range.location] + source.units[tokens[on + 2].range.location...], as: UTF16.self)
    }

    /// ALTER TABLE for a trigger that isn't simply enabled ("O").
    static func triggerState(_ state: String?, trigger: String, on table: String) -> [String] {
        switch state {
        case "D": ["ALTER TABLE \(table) DISABLE TRIGGER \(quote(trigger));"]
        case "R": ["ALTER TABLE \(table) ENABLE REPLICA TRIGGER \(quote(trigger));"]
        case "A": ["ALTER TABLE \(table) ENABLE ALWAYS TRIGGER \(quote(trigger));"]
        default: []
        }
    }

    static func policyDefinition(_ row: PGCatalogRow, name: String, table: String) -> String {
        var statement = "CREATE POLICY \(quote(name)) ON \(table)"
        if row.optional("permissive") == "f" { statement += " AS RESTRICTIVE" }
        switch row.optional("command") {
        case "r": statement += " FOR SELECT"
        case "a": statement += " FOR INSERT"
        case "w": statement += " FOR UPDATE"
        case "d": statement += " FOR DELETE"
        default: break
        }
        let roles = row.array("roles")
        if !roles.isEmpty, roles != ["PUBLIC"] { statement += " TO " + roles.joined(separator: ", ") }
        if let expression = row.optional("using_expression") { statement += " USING (" + expression + ")" }
        if let expression = row.optional("check_expression") { statement += " WITH CHECK (" + expression + ")" }
        return statement + ";"
    }

    // MARK: Views

    static func view(_ relation: PGCatalogRow, name: String, oid: String, _ connection: any PostgresConnection, version: Int) async throws -> Script {
        var options = relation.array("options")
        var checkOption: String?
        if let index = options.firstIndex(where: { $0.hasPrefix("check_option=") }) {
            checkOption = String(options[index].dropFirst("check_option=".count)).uppercased()
            options.remove(at: index)
        }
        var create = "CREATE OR REPLACE " + (relation.optional("persistence") == "t" ? "TEMPORARY " : "") + "VIEW " + name
        if !options.isEmpty { create += " WITH (" + storageParameters(options) + ")" }
        create += " AS\n" + withoutTerminator(relation.optional("view_definition") ?? "")
        if let checkOption { create += "\n  WITH \(checkOption) CHECK OPTION" }
        var script: Script = [[create + ";"], ["ALTER VIEW \(name) OWNER TO \(quote(try relation.text("owner")));"]]

        var defaults: [String] = []
        for row in try await rows(connection, PGDDLSQL.viewDefaults, [oid]) {
            defaults.append("ALTER VIEW \(name) ALTER COLUMN \(quote(try row.text("name"))) SET DEFAULT \(try row.text("default_expression"));")
        }
        script.append(defaults)

        var triggers: [String] = []
        var triggerComments: [String] = []
        for trigger in try await rows(connection, PGDDLSQL.triggers(version: version), [oid]) {
            let triggerName = try trigger.text("name")
            triggers.append(try trigger.text("definition") + ";")
            triggers += triggerState(trigger.optional("enabled"), trigger: triggerName, on: name)
            triggerComments += comment(on: "TRIGGER \(quote(triggerName)) ON \(name)", trigger.optional("comment"))
        }
        script.append(triggers)

        var comments = comment(on: "VIEW " + name, relation.optional("comment"))
        for column in try await rows(connection, PGDDLSQL.columns, [oid]) {
            comments += comment(on: "COLUMN \(name).\(quote(try column.text("name")))", column.optional("comment"))
        }
        script.append(comments + triggerComments)
        return script
    }

    static func materializedView(_ relation: PGCatalogRow, name: String, oid: String, _ connection: any PostgresConnection) async throws -> Script {
        var create = "CREATE MATERIALIZED VIEW " + name
        if let method = relation.optional("access_method"), method != "heap" { create += " USING " + quote(method) }
        if case let options = relation.array("options"), !options.isEmpty { create += " WITH (" + storageParameters(options) + ")" }
        if let tablespace = relation.optional("tablespace") { create += " TABLESPACE " + quote(tablespace) }
        create += " AS\n" + withoutTerminator(relation.optional("view_definition") ?? "")
        create += relation.optional("populated") == "f" ? "\n  WITH NO DATA;" : "\n  WITH DATA;"
        var script: Script = [[create], ["ALTER MATERIALIZED VIEW \(name) OWNER TO \(quote(try relation.text("owner")));"]]

        var indexes: [String] = []
        var indexComments: [String] = []
        for index in try await rows(connection, PGDDLSQL.indexes, [oid]) {
            indexes.append(indexDefinition(index) + ";")
            indexComments += comment(on: "INDEX " + qualified(try relation.text("schema"), try index.text("name")), index.optional("comment"))
            if index.bool("clustered") { indexes.append("ALTER MATERIALIZED VIEW \(name) CLUSTER ON \(quote(try index.text("name")));") }
        }
        script.append(indexes)

        var comments = comment(on: "MATERIALIZED VIEW " + name, relation.optional("comment"))
        for column in try await rows(connection, PGDDLSQL.columns, [oid]) {
            comments += comment(on: "COLUMN \(name).\(quote(try column.text("name")))", column.optional("comment"))
        }
        script.append(comments + indexComments)
        return script
    }

    // MARK: Sequences

    /// CREATE SEQUENCE with every option written out, the way the sequence reads now.
    static func createSequence(_ row: PGCatalogRow) throws -> String {
        let type = try row.text("type")
        var lines = ["CREATE SEQUENCE " + qualified(try row.text("schema"), try row.text("name"))]
        if type != "bigint" { lines.append("    AS " + type) }
        lines += sequenceOptions(row, type: type, all: true).map { "    " + $0 }
        return lines.joined(separator: "\n") + ";"
    }

    static func sequence(oid: String, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.sequence, [oid]).first else {
            throw PGError.missing("The sequence", code: "42P01")
        }
        let name = qualified(try row.text("schema"), try row.text("name"))
        let comments = comment(on: "SEQUENCE " + name, row.optional("comment"))
        if row.optional("dependency") == "i", let table = row.optional("owner_table"), let column = row.optional("owner_column") {
            // An identity column's sequence is made with the column.
            let always = row.optional("identity") == "a"
            var options = ["SEQUENCE NAME " + name]
            options += sequenceOptions(row, type: try row.text("type"), all: false)
            return [["ALTER TABLE \(table) ALTER COLUMN \(quote(column)) ADD GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY ("
                     + options.joined(separator: " ") + ");"], comments]
        }
        var script: Script = [[try createSequence(row)], ["ALTER SEQUENCE \(name) OWNER TO \(quote(try row.text("owner")));"]]
        if row.optional("dependency") == "a", let table = row.optional("owner_table"), let column = row.optional("owner_column") {
            script.append(["ALTER SEQUENCE \(name) OWNED BY \(table).\(quote(column));"])
        }
        script.append(comments)
        return script
    }
}
