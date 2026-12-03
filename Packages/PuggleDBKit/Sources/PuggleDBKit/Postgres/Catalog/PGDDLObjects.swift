import Foundation

extension PGDDLWriter {
    // MARK: Indexes, triggers and constraints

    static func index(_ name: String, on table: PGRelationRef, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.index, [table.qualifiedName, name]).first else {
            throw PGError.missing("The index “\(name)” on \(table.qualifiedName)")
        }
        var script: Script = [[indexDefinition(row) + ";"]]
        if row.bool("clustered") { script.append(["ALTER TABLE \(table.qualifiedName) CLUSTER ON \(quote(name));"]) }
        script.append(comment(on: "INDEX " + qualified(table.schema, name), row.optional("comment")))
        return script
    }

    static func trigger(_ name: String, on table: PGRelationRef, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.trigger, [table.qualifiedName, name]).first else {
            throw PGError.missing("The trigger “\(name)” on \(table.qualifiedName)")
        }
        return [[try row.text("definition") + ";"] + triggerState(row.optional("enabled"), trigger: name, on: table.qualifiedName),
                comment(on: "TRIGGER \(quote(name)) ON \(table.qualifiedName)", row.optional("comment"))]
    }

    static func constraint(_ name: String, on table: PGRelationRef, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.constraint, [table.qualifiedName, name]).first else {
            throw PGError.missing("The constraint “\(name)” on \(table.qualifiedName)")
        }
        return [["ALTER TABLE \(table.qualifiedName) ADD CONSTRAINT \(quote(name)) \(try row.text("definition"));"],
                comment(on: "CONSTRAINT \(quote(name)) ON \(table.qualifiedName)", row.optional("comment"))]
    }

    // MARK: Functions

    static func function(_ oid: UInt32, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.function, [String(oid)]).first else {
            throw PGError.missing("The function", code: "42883")
        }
        let kind = row.optional("kind") ?? "f"
        let signature = try row.text("qualified_name") + "(" + (row.optional("identity_arguments") ?? "") + ")"
        let word = kind == "p" ? "PROCEDURE" : kind == "a" ? "AGGREGATE" : "FUNCTION"
        let create: String
        if kind == "a" {
            create = try await aggregate(row, oid: oid, connection)
        } else {
            create = withoutTerminator(try row.text("definition")) + ";"
        }
        return [[create], ["ALTER \(word) \(signature) OWNER TO \(quote(try row.text("owner")));"],
                comment(on: "\(word) \(signature)", row.optional("comment"))]
    }

    /// CREATE AGGREGATE from `pg_aggregate` (the server has no function that writes one).
    static func aggregate(_ function: PGCatalogRow, oid: UInt32, _ connection: any PostgresConnection) async throws -> String {
        guard let row = try await rows(connection, PGDDLSQL.aggregate, [String(oid)]).first else {
            throw PGError.missing("The aggregate", code: "42883")
        }
        var options = ["SFUNC = " + (try row.text("transition")), "STYPE = " + (try row.text("state_type"))]
        if let space = row.int("state_space"), space != 0 { options.append("SSPACE = \(space)") }
        if let final = row.optional("final") {
            options.append("FINALFUNC = " + final)
            if row.bool("final_extra") { options.append("FINALFUNC_EXTRA") }
        }
        if let modify = row.optional("final_modify"), modify != (row.optional("kind") == "n" ? "r" : "w") {
            options.append("FINALFUNC_MODIFY = " + (modify == "r" ? "READ_ONLY" : modify == "s" ? "SHAREABLE" : "READ_WRITE"))
        }
        if let combine = row.optional("combine") { options.append("COMBINEFUNC = " + combine) }
        if let serialize = row.optional("serialize") { options.append("SERIALFUNC = " + serialize) }
        if let deserialize = row.optional("deserialize") { options.append("DESERIALFUNC = " + deserialize) }
        if let initial = row.optional("initial") { options.append("INITCOND = " + PGValues.literal(initial)) }
        if let transition = row.optional("moving_transition") {
            options.append("MSFUNC = " + transition)
            if let inverse = row.optional("moving_inverse") { options.append("MINVFUNC = " + inverse) }
            if let type = row.optional("moving_state_type") { options.append("MSTYPE = " + type) }
            if let space = row.int("moving_state_space"), space != 0 { options.append("MSSPACE = \(space)") }
            if let final = row.optional("moving_final") {
                options.append("MFINALFUNC = " + final)
                if row.bool("moving_final_extra") { options.append("MFINALFUNC_EXTRA") }
            }
            if let initial = row.optional("moving_initial") { options.append("MINITCOND = " + PGValues.literal(initial)) }
        }
        if let sortOperator = row.optional("sort_operator") {
            // regoperator reads "public.>(integer,integer)": SORTOP wants the operator alone, schema-qualified.
            let operatorName = sortOperator.prefix { $0 != "(" }
            options.append("SORTOP = " + (operatorName.contains(".") ? "OPERATOR(\(operatorName))" : String(operatorName)))
        }
        switch function.optional("parallel") {
        case "s": options.append("PARALLEL = SAFE")
        case "r": options.append("PARALLEL = RESTRICTED")
        default: break
        }
        if row.optional("kind") == "h" { options.append("HYPOTHETICAL") }
        let arguments = function.optional("arguments") ?? ""
        return "CREATE AGGREGATE \(try function.text("qualified_name"))(\(arguments.isEmpty ? "*" : arguments)) (\n    "
            + options.joined(separator: ",\n    ") + "\n);"
    }

    // MARK: Types

    static func type(_ oid: UInt32, _ connection: any PostgresConnection, version: Int) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.type(version: version), [String(oid)]).first else {
            throw PGError.missing("The type")
        }
        let name = try row.text("qualified_name")
        if row.bool("is_array") || row.optional("category") == "A" {
            throw PGError(PGNotice(severity: "ERROR", code: "42809",
                                   message: "“\(name)” is an array type: its element type’s definition makes it."))
        }
        let kind = try row.text("kind")
        if kind == "c", row.optional("relation_kind") != "c" {
            throw PGError(PGNotice(severity: "ERROR", code: "42809",
                                   message: "“\(name)” is a table’s row type: the table’s definition makes it."))
        }
        let owner = "OWNER TO " + quote(try row.text("owner"))
        switch kind {
        case "e":
            let labels = row.array("labels").map(PGValues.literal).joined(separator: ", ")
            return [["CREATE TYPE \(name) AS ENUM (\(labels));"], ["ALTER TYPE \(name) \(owner);"],
                    comment(on: "TYPE " + name, row.optional("comment"))]
        case "c":
            var attributes: [String] = []
            for attribute in try await rows(connection, PGDDLSQL.typeAttributes, [String(oid)]) {
                var line = "    " + quote(try attribute.text("name")) + " " + (try attribute.text("type"))
                if let collation = attribute.optional("collation") { line += " COLLATE " + collation }
                attributes.append(line)
            }
            let body = attributes.isEmpty ? "()" : "(\n" + attributes.joined(separator: ",\n") + "\n)"
            return [["CREATE TYPE \(name) AS \(body);"], ["ALTER TYPE \(name) \(owner);"], comment(on: "TYPE " + name, row.optional("comment"))]
        case "r":
            var options = ["SUBTYPE = " + (try row.text("subtype"))]
            if let opclass = row.optional("subtype_opclass") { options.append("SUBTYPE_OPCLASS = " + opclass) }
            if let collation = row.optional("range_collation") { options.append("COLLATION = " + collation) }
            if let canonical = row.optional("canonical") { options.append("CANONICAL = " + canonical) }
            if let difference = row.optional("subtype_diff") { options.append("SUBTYPE_DIFF = " + difference) }
            if let multirange = row.optional("multirange"), let multirangeName = row.optional("multirange_name"),
               multirangeName != defaultMultirangeName(try row.text("name")) {
                options.append("MULTIRANGE_TYPE_NAME = " + multirange)
            }
            return [["CREATE TYPE \(name) AS RANGE (\n    " + options.joined(separator: ",\n    ") + "\n);"], ["ALTER TYPE \(name) \(owner);"],
                    comment(on: "TYPE " + name, row.optional("comment"))]
        case "d":
            return try await domain(row, name: name, oid: oid, owner: owner, connection)
        case "b":
            return [[baseType(row, name: name)], ["ALTER TYPE \(name) \(owner);"], comment(on: "TYPE " + name, row.optional("comment"))]
        default:
            throw PGError(PGNotice(severity: "ERROR", code: "42809", message: "“\(name)” is a pseudo-type, which has no definition."))
        }
    }

    /// The name the server gives a range's multirange: "range" in the name becomes "multirange", or "_multirange" is
    /// added.
    static func defaultMultirangeName(_ range: String) -> String {
        if let position = range.range(of: "range") {
            return String(range[..<position.lowerBound]) + "multi" + String(range[position.lowerBound...])
        }
        return range + "_multirange"
    }

    static func domain(_ row: PGCatalogRow, name: String, oid: UInt32, owner: String, _ connection: any PostgresConnection) async throws -> Script {
        var create = "CREATE DOMAIN \(name) AS \(try row.text("base_type"))"
        if let collation = row.optional("collation") { create += "\n    COLLATE " + collation }
        if let value = row.optional("default_value") { create += "\n    DEFAULT " + value }
        let constraints = try await rows(connection, PGDDLSQL.domainConstraints, [String(oid)])
        var later: [String] = []
        var comments = comment(on: "DOMAIN " + name, row.optional("comment"))
        let namedNotNull = constraints.first { $0.optional("kind") == "n" }
        if row.bool("not_null") {
            create += namedNotNull.map { "\n    CONSTRAINT \(quote((try? $0.text("name")) ?? "")) NOT NULL" } ?? "\n    NOT NULL"
        }
        for constraint in constraints where constraint.optional("kind") == "c" {
            let constraintName = quote(try constraint.text("name"))
            let definition = try constraint.text("definition")
            if constraint.optional("validated") == "f" {
                later.append("ALTER DOMAIN \(name) ADD CONSTRAINT \(constraintName) \(definition);")
            } else {
                create += "\n    CONSTRAINT \(constraintName) \(definition)"
            }
            comments += comment(on: "CONSTRAINT \(constraintName) ON DOMAIN \(name)", constraint.optional("comment"))
        }
        return [[create + ";"], later, ["ALTER DOMAIN \(name) \(owner);"], comments]
    }

    /// CREATE TYPE for a base type from its functions and storage (its I/O functions must exist first).
    static func baseType(_ row: PGCatalogRow, name: String) -> String {
        var options: [String] = []
        if let input = row.optional("input") { options.append("INPUT = " + input) }
        if let output = row.optional("output") { options.append("OUTPUT = " + output) }
        let functions = [("receive", "RECEIVE"), ("send", "SEND"), ("typmod_in", "TYPMOD_IN"), ("typmod_out", "TYPMOD_OUT"), ("analyze", "ANALYZE")]
        for (key, label) in functions {
            if let value = row.optional(key) { options.append("\(label) = \(value)") }
        }
        let length = row.int("length") ?? -1
        options.append("INTERNALLENGTH = " + (length < 0 ? "VARIABLE" : String(length)))
        if row.bool("by_value") { options.append("PASSEDBYVALUE") }
        switch row.optional("alignment") {
        case "c": options.append("ALIGNMENT = char")
        case "s": options.append("ALIGNMENT = int2")
        case "d": options.append("ALIGNMENT = double")
        default: options.append("ALIGNMENT = int4")
        }
        switch row.optional("storage") {
        case "e": options.append("STORAGE = external")
        case "x": options.append("STORAGE = extended")
        case "m": options.append("STORAGE = main")
        default: options.append("STORAGE = plain")
        }
        if let category = row.optional("category"), category != "U" { options.append("CATEGORY = " + PGValues.literal(category)) }
        if row.bool("preferred") { options.append("PREFERRED = true") }
        if let value = row.optional("default_value") { options.append("DEFAULT = " + PGValues.literal(value)) }
        if let element = row.optional("element_type") { options.append("ELEMENT = " + element) }
        if let delimiter = row.optional("delimiter"), delimiter != "," { options.append("DELIMITER = " + PGValues.literal(delimiter)) }
        if row.bool("collatable") { options.append("COLLATABLE = true") }
        return "CREATE TYPE \(name) (\n    " + options.joined(separator: ",\n    ") + "\n);"
    }

    // MARK: Schemas and extensions

    static func schema(_ name: String, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.schema, [name]).first else {
            throw PGError.missing("The schema “\(name)”", code: "3F000")
        }
        return [["CREATE SCHEMA \(quote(name)) AUTHORIZATION \(quote(try row.text("owner")));"],
                comment(on: "SCHEMA " + quote(name), row.optional("comment"))]
    }

    static func extensionDefinition(_ name: String, _ connection: any PostgresConnection) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.extensionNamed, [name]).first else {
            throw PGError.missing("The extension “\(name)”")
        }
        let schema = quote(try row.text("schema"))
        let version = PGValues.literal(try row.text("version"))
        return [["CREATE EXTENSION IF NOT EXISTS \(quote(name)) WITH SCHEMA \(schema) VERSION \(version);"],
                comment(on: "EXTENSION " + quote(name), row.optional("comment"))]
    }

    // MARK: Roles and databases

    static func role(_ name: String, _ connection: any PostgresConnection, version: Int) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.role, [name]).first, let oid = row.optional("oid") else {
            throw PGError.missing("The role “\(name)”")
        }
        let role = quote(name)
        var attributes: [String] = []
        for (key, word) in [("superuser", "SUPERUSER"), ("create_database", "CREATEDB"), ("create_role", "CREATEROLE"), ("inherit", "INHERIT"),
                            ("login", "LOGIN"), ("replication", "REPLICATION"), ("bypass_rls", "BYPASSRLS")] {
            attributes.append((row.bool(key) ? "" : "NO") + word)
        }
        if let limit = row.int("connection_limit"), limit >= 0 { attributes.append("CONNECTION LIMIT \(limit)") }
        if let validUntil = row.optional("valid_until") { attributes.append("VALID UNTIL " + PGValues.literal(validUntil)) }
        var script: Script = [["CREATE ROLE \(role) WITH " + attributes.joined(separator: " ") + ";"]]

        var grants: [String] = []
        let inherits = row.bool("inherit")
        for membership in try await rows(connection, PGDDLSQL.memberships(version: version), [oid]) {
            var options: [String] = []
            if membership.bool("admin") { options.append("ADMIN OPTION") }
            if let inherit = membership.optional("inherit"), (inherit == "t") != inherits {
                options.append("INHERIT " + (inherit == "t" ? "TRUE" : "FALSE"))
            }
            if membership.optional("set") == "f" { options.append("SET FALSE") }
            let with = options.isEmpty ? "" : " WITH " + options.joined(separator: ", ")
            grants.append("GRANT \(quote(try membership.text("role"))) TO \(role)\(with);")
        }
        script.append(grants)

        var settings: [String] = []
        for setting in try await rows(connection, PGDDLSQL.roleSettings, [oid]) {
            let scope = setting.optional("database").map { " IN DATABASE " + quote($0) } ?? ""
            for assignment in setting.array("settings") {
                settings.append("ALTER ROLE \(role)\(scope) SET " + settingAssignment(assignment) + ";")
            }
        }
        script.append(settings)
        script.append(comment(on: "ROLE " + role, row.optional("comment")))
        return script
    }

    /// The settings whose values are lists of names, written as one literal per element.
    private static let listSettings: Set<String> = ["search_path", "temp_tablespaces", "session_preload_libraries", "shared_preload_libraries",
                                                    "local_preload_libraries", "unix_socket_directories"]

    /// "work_mem=64MB" → `work_mem TO '64MB'`; a list setting's elements each as a literal ("search_path=a, \"B\"" →
    /// `search_path TO 'a', 'B'`).
    static func settingAssignment(_ assignment: String) -> String {
        let (name, value) = nameAndValue(assignment)
        guard listSettings.contains(name.lowercased()) else { return settingName(name) + " TO " + PGValues.literal(value) }
        let elements = splitNameList(value)
        return name + " TO " + (elements.isEmpty ? "''" : elements.map(PGValues.literal).joined(separator: ", "))
    }

    /// A setting's name as it is (`DateStyle`, `auto_explain.log_min_duration`), or in quotes when it holds anything but
    /// letters, digits, `_`, `$` and dots: before PostgreSQL 14 a setting of one's own could be named anything.
    private static func settingName(_ name: String) -> String {
        let isPlain = name.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "$" || $0 == "."
        }
        return isPlain ? name : quote(name)
    }

    /// A comma-separated list of names, double-quoted ones unquoted.
    static func splitNameList(_ text: String) -> [String] {
        var elements: [String] = []
        var current = String.UnicodeScalarView()
        var inQuotes = false
        var scalars = text.unicodeScalars[...]
        while let scalar = scalars.popFirst() {
            if scalar == "\"" {
                if inQuotes, scalars.first == "\"" {
                    current.append("\"")
                    scalars.removeFirst()
                } else {
                    inQuotes.toggle()
                }
            } else if scalar == ",", !inQuotes {
                elements.append(String(current).trimmingCharacters(in: .whitespaces))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        let last = String(current).trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !elements.isEmpty { elements.append(last) }
        return elements
    }

    static func database(_ name: String, _ connection: any PostgresConnection, version: Int) async throws -> Script {
        guard let row = try await rows(connection, PGDDLSQL.database(version: version), [name]).first else {
            throw PGError.missing("The database “\(name)”", code: "3D000")
        }
        let database = quote(name)
        var options = ["TEMPLATE = template0", "ENCODING = " + PGValues.literal(try row.text("encoding"))]
        switch row.optional("locale_provider") {
        case "i":
            options.append("LOCALE_PROVIDER = icu")
            if let locale = row.optional("locale") { options.append("ICU_LOCALE = " + PGValues.literal(locale)) }
            if let rules = row.optional("icu_rules") { options.append("ICU_RULES = " + PGValues.literal(rules)) }
        case "b":
            options.append("LOCALE_PROVIDER = builtin")
            if let locale = row.optional("locale") { options.append("BUILTIN_LOCALE = " + PGValues.literal(locale)) }
        default:
            if version >= 150_000 { options.append("LOCALE_PROVIDER = libc") }
        }
        options.append("LC_COLLATE = " + PGValues.literal(try row.text("lc_collate")))
        options.append("LC_CTYPE = " + PGValues.literal(try row.text("lc_ctype")))
        if let tablespace = row.optional("tablespace"), tablespace != "pg_default" { options.append("TABLESPACE = " + quote(tablespace)) }
        if let limit = row.int("connection_limit"), limit >= 0 { options.append("CONNECTION LIMIT = \(limit)") }
        if row.bool("is_template") { options.append("IS_TEMPLATE = true") }
        if row.optional("allow_connections") == "f" { options.append("ALLOW_CONNECTIONS = false") }
        var script: Script = [["CREATE DATABASE \(database) WITH\n    " + options.joined(separator: "\n    ") + ";"],
                              ["ALTER DATABASE \(database) OWNER TO \(quote(try row.text("owner")));"]]
        script.append(row.array("settings").map { "ALTER DATABASE \(database) SET " + settingAssignment($0) + ";" })
        script.append(comment(on: "DATABASE " + database, row.optional("comment")))
        return script
    }
}
