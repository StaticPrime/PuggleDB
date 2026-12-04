import Foundation

extension PGDumpJob {
    /// Runs the dump with `services` standing in for the catalog and the DDL writer. `now` dates the script's header.
    func run(session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             services: PGTransferServices, now: Date = Date()) async throws -> TransferReport {
        var runner = PGDumpRunner(job: self, session: session, stop: stop, progress: progress, services: services, now: now)
        return try await runner.run()
    }
}

extension PGDumpJob.Scope: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, database, schemas, relations
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "database": self = .database(try container.decode(String.self, forKey: .database))
        case "schemas": self = .schemas(database: try container.decode(String.self, forKey: .database), try container.decode([String].self, forKey: .schemas))
        case "relations": self = .relations(try container.decode([PGRelationRef].self, forKey: .relations))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A dump scope this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .database(let database):
            try container.encode("database", forKey: .kind)
            try container.encode(database, forKey: .database)
        case .schemas(let database, let schemas):
            try container.encode("schemas", forKey: .kind)
            try container.encode(database, forKey: .database)
            try container.encode(schemas, forKey: .schemas)
        case .relations(let relations):
            try container.encode("relations", forKey: .kind)
            try container.encode(relations, forKey: .relations)
        }
    }
}

/// Writes one dump.
struct PGDumpRunner {
    let job: PGDumpJob
    let session: any PostgresSession
    let stop: TransferStopSignal
    let services: PGTransferServices
    let now: Date
    var reporter: ProgressReporter
    var report = TransferReport()

    /// Rows in each INSERT statement of a dump written as INSERTs.
    static let rowsPerInsert = 100

    init(job: PGDumpJob, session: any PostgresSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         services: PGTransferServices, now: Date) {
        self.job = job
        self.session = session
        self.stop = stop
        self.services = services
        self.now = now
        reporter = ProgressReporter(send: progress)
    }

    mutating func run() async throws -> TransferReport {
        guard job.includesDefinitions || job.includesRows else { throw TransferError("Choose definitions, rows or both to dump.") }
        let database = try PGDumpPlanner.database(of: job.scope)
        let clock = ContinuousClock()
        let start = clock.now
        reporter.reportNow()
        let sink = try ExportSink.file(job.file)
        do {
            let finished = try await PGConnections.with(session, database: database) { connection -> Bool in
                // One snapshot for every table's rows, so they agree with one another.
                _ = try await connection.execute("BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY", parameters: [])
                do {
                    var planner = PGDumpPlanner(job: job, session: session, connection: connection, services: services)
                    let plan = try await planner.plan()
                    for issue in planner.issues { report.record(issue) }
                    let finished = try await write(plan, to: sink, on: connection)
                    _ = try? await connection.execute("COMMIT", parameters: [])
                    return finished
                } catch {
                    await PGConnections.rollBack(connection)
                    throw error
                }
            }
            if finished {
                _ = try sink.finish()
                report.output = job.file
            } else {
                sink.discard()
                report.wasStopped = true
            }
        } catch {
            sink.discard()
            throw error
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    // MARK: Writing

    /// Writes the script in the dump's order. False when it was stopped first.
    private mutating func write(_ plan: PGDumpPlan, to sink: ExportSink, on connection: any PostgresConnection) async throws -> Bool {
        var script = PGDumpScript(sink: sink, drops: job.includesDrops)
        try script.header(database: plan.database, server: session.serverVersion.short, searchPath: plan.searchPath, date: now)
        let dumpedTables = Set(plan.tables.map(\.ref))

        if job.includesDefinitions {
            for name in plan.schemasIfMissing { try script.statement("CREATE SCHEMA IF NOT EXISTS " + PostgresSQL.quoteIdentifier(name) + ";") }
            for schema in plan.schemas where schema.name != "public" {
                let name = PostgresSQL.quoteIdentifier(schema.name)
                try script.section("Schema " + schema.name)
                try script.drop("DROP SCHEMA IF EXISTS " + name + " CASCADE;")
                try script.statement("CREATE SCHEMA " + name + ";")
                if let comment = schema.comment { try script.statement("COMMENT ON SCHEMA " + name + " IS " + PGValues.literal(comment) + ";") }
            }
            for extensionItem in plan.extensions {
                try script.section("Extension " + extensionItem.name)
                try script.statement("CREATE EXTENSION IF NOT EXISTS " + PostgresSQL.quoteIdentifier(extensionItem.name) + " WITH SCHEMA "
                                     + PostgresSQL.quoteIdentifier(extensionItem.schema) + ";")
            }
            for (type, statements) in plan.types {
                try script.section("Type " + type.schema + "." + type.name)
                let word = type.kind == .domain ? "DOMAIN" : "TYPE"
                try script.drop("DROP " + word + " IF EXISTS " + PGTransferNames.qualified(type.schema, type.name) + " CASCADE;")
                for statement in statements { try script.statement(statement) }
            }
            for sequence in plan.sequences where !sequence.isIdentity {
                try script.section("Sequence " + sequence.schema + "." + sequence.name)
                try script.drop("DROP SEQUENCE IF EXISTS " + sequence.qualifiedName + " CASCADE;")
                try script.statement("CREATE SEQUENCE " + sequence.qualifiedName + Self.sequenceOptions(sequence, withType: true) + ";")
                if let comment = sequence.comment { try script.statement("COMMENT ON SEQUENCE " + sequence.qualifiedName + " IS " + PGValues.literal(comment) + ";") }
            }
            let deferredDefaults = Set(plan.deferred.compactMap { item -> ScalarName? in
                if case .defaultValue(let table, let column, _) = item { return ScalarName(table.qualifiedName + "." + column) }
                return nil
            })
            for table in plan.tables {
                try script.section("Table " + table.ref.schema + "." + table.ref.name)
                try script.drop("DROP TABLE IF EXISTS " + table.name + " CASCADE;")
                try script.statement(Self.createTable(table, plan: plan, deferredDefaults: deferredDefaults))
                for sequence in plan.sequences where !sequence.isIdentity && sequence.ownedBy?.table == table.ref {
                    let column = PostgresSQL.quoteIdentifier(sequence.ownedBy?.column ?? "")
                    try script.statement("ALTER SEQUENCE " + sequence.qualifiedName + " OWNED BY " + table.name + "." + column + ";")
                }
                if let comment = table.details.relation.comment { try script.statement("COMMENT ON TABLE " + table.name + " IS " + PGValues.literal(comment) + ";") }
                for column in table.details.columns {
                    guard let comment = column.comment else { continue }
                    try script.statement("COMMENT ON COLUMN " + table.name + "." + PostgresSQL.quoteIdentifier(column.name) + " IS " + PGValues.literal(comment) + ";")
                }
            }
        }

        if job.includesRows {
            reporter.progress.expectedDocuments = try await expectedRows(plan)
            reporter.reportNow()
            for table in plan.tables where table.holdsRows {
                if stop.isStopped { return false }
                reporter.progress.item = table.ref.qualifiedName
                reporter.report()
                guard try await may("SELECT", table.name, sequence: false, on: connection) else {
                    report.record(TransferIssue(location: table.ref.qualifiedName, message: "Its rows weren’t dumped: this role may not read the table."))
                    continue
                }
                guard let rows = try await writeRows(of: table, to: &script, on: connection) else { return false }
                report.documents += rows
                report.parts.append(TransferReport.Part(name: table.ref.qualifiedName, documents: rows))
            }
            try await writeSequenceValues(plan, to: &script, on: connection)
        }

        guard job.includesDefinitions else { return true }
        let deferredConstraints = Set(plan.deferred.compactMap { item -> ScalarName? in
            if case .constraint(let table, let constraint) = item { return ScalarName(table.name + "/" + constraint.name) }
            return nil
        })
        let deferredIndexes = Set(plan.deferred.compactMap { item -> ScalarName? in
            if case .index(let table, let index) = item { return ScalarName(table.name + "/" + index.name) }
            return nil
        })
        var wroteSection = false
        for table in plan.tables {
            let inherited = plan.inherited[table.ref] ?? []
            for constraint in PGTableDefinition.keyAndCheckConstraints(table.details)
            where !inherited.contains(ScalarName(constraint.name)) && !deferredConstraints.contains(ScalarName(table.name + "/" + constraint.name)) {
                if !wroteSection {
                    try script.section("Keys and checks")
                    wroteSection = true
                }
                try script.statement(PGTableDefinition.addConstraint(constraint.name, definition: constraint.definition, to: table.name, isPartitioned: table.isPartitioned))
                try writeComment(on: constraint, of: table, to: &script)
            }
        }
        wroteSection = false
        for table in plan.tables {
            let inherited = plan.inherited[table.ref] ?? []
            for constraint in table.details.constraints where constraint.kind == .foreignKey && !inherited.contains(ScalarName(constraint.name)) {
                guard let target = constraint.foreignKey?.table,
                      dumpedTables.contains(PGRelationRef(database: plan.database, schema: target.schema, name: target.name)) else {
                    report.record(TransferIssue(
                        location: table.ref.qualifiedName,
                        message: "The foreign key \(TransferText.quoted(constraint.name)) refers to a table that isn’t in the dump, so it was left out."
                    ))
                    continue
                }
                if !wroteSection {
                    try script.section("Foreign keys")
                    wroteSection = true
                }
                try script.statement(PGTableDefinition.addConstraint(constraint.name, definition: constraint.definition, to: table.name, isPartitioned: table.isPartitioned))
                try writeComment(on: constraint, of: table, to: &script)
            }
        }
        wroteSection = false
        for table in plan.tables {
            let inherited = plan.inherited[table.ref] ?? []
            for index in PGTableDefinition.standaloneIndexes(table.details)
            where !inherited.contains(ScalarName(index.name)) && !deferredIndexes.contains(ScalarName(table.name + "/" + index.name)) {
                if !wroteSection {
                    try script.section("Indexes")
                    wroteSection = true
                }
                try writeIndex(index, schema: table.ref.schema, isPartitioned: table.isPartitioned, to: &script)
            }
        }
        for item in plan.late {
            switch item {
            case .view(let details):
                try writeView(details, to: &script)
            case .function(let function, let statements):
                try script.section(Self.functionWord(function.kind).capitalized + " " + function.schema + "." + function.signature)
                let signature = PGTransferNames.qualified(function.schema, function.name) + "(" + function.arguments + ")"
                try script.drop("DROP " + Self.functionWord(function.kind) + " IF EXISTS " + signature + " CASCADE;")
                for statement in statements { try script.statement(statement) }
            }
        }
        if !plan.deferred.isEmpty { try script.section("Parts that call functions") }
        for item in plan.deferred {
            switch item {
            case .defaultValue(let table, let column, let expression):
                try script.statement("ALTER TABLE ONLY " + table.qualifiedName + " ALTER COLUMN " + PostgresSQL.quoteIdentifier(column) + " SET DEFAULT " + expression + ";")
            case .constraint(let table, let constraint):
                try script.statement(PGTableDefinition.addConstraint(constraint.name, definition: constraint.definition, to: table.name, isPartitioned: table.isPartitioned))
            case .index(let table, let index):
                try writeIndex(index, schema: table.ref.schema, isPartitioned: table.isPartitioned, to: &script)
            }
        }
        wroteSection = false
        var triggerSources: [(PGRelationRef, [PGTrigger], Set<ScalarName>)] = plan.tables.map { ($0.ref, $0.details.triggers, plan.inherited[$0.ref] ?? []) }
        for item in plan.late {
            if case .view(let details) = item { triggerSources.append((details.relation.ref, details.triggers, [])) }
        }
        for (ref, triggers, inherited) in triggerSources {
            for trigger in triggers where !inherited.contains(ScalarName(trigger.name)) {
                if !wroteSection {
                    try script.section("Triggers")
                    wroteSection = true
                }
                try script.statement(trigger.definition.hasSuffix(";") ? trigger.definition : trigger.definition + ";")
                if !trigger.isEnabled {
                    try script.statement("ALTER TABLE " + ref.qualifiedName + " DISABLE TRIGGER " + PostgresSQL.quoteIdentifier(trigger.name) + ";")
                }
            }
        }
        if job.includesOwnersAndPrivileges { try writeOwnersAndPrivileges(plan, to: &script) }
        try script.footer()
        return true
    }

    static func sequenceOptions(_ sequence: PGDumpPlan.Sequence, withType: Bool) -> String {
        var text = ""
        if withType, !sequence.dataType.isEmpty, sequence.dataType != "bigint" { text += " AS " + sequence.dataType }
        text += " START WITH " + sequence.start + " INCREMENT BY " + sequence.increment + " MINVALUE " + sequence.minimum + " MAXVALUE " + sequence.maximum
            + " CACHE " + sequence.cache + (sequence.cycles ? " CYCLE" : "")
        return text
    }

    /// CREATE TABLE with the table's columns, or for a partition, `PARTITION OF` its parent; a partitioned table's key
    /// after its columns. Identity columns keep their sequences' settings; defaults that call the dump's functions come
    /// later.
    static func createTable(_ table: PGDumpPlan.Table, plan: PGDumpPlan, deferredDefaults: Set<ScalarName>) -> String {
        let suffix = table.partitionKey.map { " PARTITION BY " + $0 } ?? ""
        if let partition = table.partitionOf {
            return "CREATE TABLE " + table.name + " PARTITION OF " + partition.parent + " " + partition.bound + suffix + ";"
        }
        let columns = table.details.columns.map { column -> String in
            var text = PGTableDefinition.column(column, defaultExpression: deferredDefaults.contains(ScalarName(table.name + "." + column.name)) ? "" : nil)
            if column.identity != .none,
               let sequence = plan.sequences.first(where: { $0.isIdentity && $0.ownedBy?.table == table.ref && ScalarName.same($0.ownedBy?.column ?? "", column.name) }) {
                let marker = " AS IDENTITY"
                // The clause is the last but NOT NULL: the column's quoted name may hold the words too.
                if let range = text.range(of: marker, options: .backwards) {
                    text.replaceSubrange(range, with: marker + " (" + sequenceOptions(sequence, withType: false).trimmingCharacters(in: .whitespaces) + ")")
                }
            }
            return text
        }
        return PGTableDefinition.createTable(table.name, columns: columns, suffix: suffix)
    }

    private func writeComment(on constraint: PGConstraint, of table: PGDumpPlan.Table, to script: inout PGDumpScript) throws {
        guard let comment = constraint.comment else { return }
        try script.statement("COMMENT ON CONSTRAINT " + PostgresSQL.quoteIdentifier(constraint.name) + " ON " + table.name + " IS " + PGValues.literal(comment) + ";")
    }

    private func writeIndex(_ index: PGIndex, schema: String, isPartitioned: Bool, to script: inout PGDumpScript) throws {
        var definition = index.definition
        // A partitioned table's index without ONLY is made on its partitions too.
        if isPartitioned { definition = PGDDLWriter.withoutOnly(definition) }
        try script.statement(definition.hasSuffix(";") ? definition : definition + ";")
        if let comment = index.comment {
            try script.statement("COMMENT ON INDEX " + PGTransferNames.qualified(schema, index.name) + " IS " + PGValues.literal(comment) + ";")
        }
    }

    private func writeView(_ details: PGTableDetails, to script: inout PGDumpScript) throws {
        let ref = details.relation.ref
        let isMaterialized = details.relation.kind == .materializedView
        let word = isMaterialized ? "MATERIALIZED VIEW" : "VIEW"
        try script.section((isMaterialized ? "Materialized view " : "View ") + ref.schema + "." + ref.name)
        try script.drop("DROP " + word + " IF EXISTS " + ref.qualifiedName + " CASCADE;")
        var definition = (details.viewDefinition ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while definition.hasSuffix(";") { definition = String(definition.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        try script.statement("CREATE " + word + " " + ref.qualifiedName + " AS\n" + definition + (isMaterialized ? "\nWITH DATA;" : ";"))
        if let comment = details.relation.comment { try script.statement("COMMENT ON " + word + " " + ref.qualifiedName + " IS " + PGValues.literal(comment) + ";") }
        for column in details.columns {
            guard let comment = column.comment else { continue }
            try script.statement("COMMENT ON COLUMN " + ref.qualifiedName + "." + PostgresSQL.quoteIdentifier(column.name) + " IS " + PGValues.literal(comment) + ";")
        }
        if isMaterialized {
            for index in details.indexes { try writeIndex(index, schema: ref.schema, isPartitioned: false, to: &script) }
        }
    }

    static func functionWord(_ kind: PGFunction.Kind) -> String {
        switch kind {
        case .procedure: "PROCEDURE"
        case .aggregate: "AGGREGATE"
        case .function, .window: "FUNCTION"
        }
    }

    // MARK: Rows

    private func expectedRows(_ plan: PGDumpPlan) async throws -> Int? {
        var total = 0
        for table in plan.tables where table.holdsRows {
            guard let rows = try await PGRowEstimates.rows(of: table.ref, session: session) else { return nil }
            total += rows
        }
        return total
    }

    /// One table's rows: a `COPY … FROM stdin` block of the server's own text, or INSERT statements. Nil when the dump
    /// was stopped first.
    private mutating func writeRows(of table: PGDumpPlan.Table, to script: inout PGDumpScript, on connection: any PostgresConnection) async throws -> Int? {
        let columns = table.details.columns.filter { $0.generatedExpression == nil }
        let list = PGTransferNames.columnList(columns.map(\.name))
        try script.section("Rows of " + table.ref.schema + "." + table.ref.name)
        let base = reporter.progress.documents
        let stop = stop
        let reporterBox = PGTransferBox(reporter)
        defer { reporter = reporterBox.value }
        if !job.rowsAsInserts {
            try script.text("COPY " + table.name + " " + list + " FROM stdin;\n")
            let sinkBox = PGTransferBox(script.sink)
            let counter = PGTransferBox(0)
            let tag: String
            do {
                tag = try await connection.copyOut("COPY " + table.name + " " + list + " TO STDOUT") { chunk in
                    try sinkBox.value.append(chunk)
                    counter.value += chunk.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
                    reporterBox.value.progress.documents = base + counter.value
                    reporterBox.value.report()
                    if stop.isStopped { throw PGTransferStopped() }
                }
            } catch is PGTransferStopped {
                return nil
            }
            try script.text("\\.\n")
            let rows = PGResult(commandTag: tag).rowCount ?? counter.value
            reporterBox.value.progress.documents = base + rows
            return rows
        }
        let overriding = table.details.columns.contains { $0.identity == .always } ? " OVERRIDING SYSTEM VALUE" : ""
        let prefix = "INSERT INTO " + table.name + " " + list + overriding + " VALUES\n  "
        let sinkBox = PGTransferBox(script.sink)
        let written = PGTransferBox(0)
        let select = "SELECT " + columns.map { PostgresSQL.quoteIdentifier($0.name) }.joined(separator: ", ") + " FROM ONLY " + table.name
        do {
            _ = try await connection.stream(select, parameters: [], batchSize: Self.rowsPerInsert, columns: { _ in }, rows: { rows in
                var buffer: [UInt8] = []
                for (offset, row) in rows.enumerated() {
                    buffer += Array((offset == 0 ? prefix : ",\n  ").utf8)
                    let values = columns.enumerated().map { index, column in
                        PGLiterals.value(index < row.count ? row[index] : nil, oid: column.type.oid, typeName: column.type.name)
                    }
                    buffer += Array(("(" + values.joined(separator: ", ") + ")").utf8)
                }
                if !rows.isEmpty { buffer += Array(";\n".utf8) }
                try sinkBox.value.append(buffer)
                written.value += rows.count
                reporterBox.value.progress.documents = base + written.value
                reporterBox.value.report()
                if stop.isStopped { throw PGTransferStopped() }
            })
        } catch is PGTransferStopped {
            return nil
        }
        return written.value
    }

    /// Whether the dump's role may read `privilege` of a relation. Asked first, since a refusal inside the dump's
    /// transaction would end it.
    private func may(_ privilege: String, _ name: String, sequence: Bool, on connection: any PostgresConnection) async throws -> Bool {
        let function = sequence ? "pg_catalog.has_sequence_privilege" : "pg_catalog.has_table_privilege"
        let result = try await connection.query("SELECT " + function + "($1, $2)::text", parameters: [name, privilege])
        return (result.rows.first?.first ?? nil) == "true"
    }

    /// Sets each sequence where it was, after the rows: `setval` with its last value and whether it was used.
    private mutating func writeSequenceValues(_ plan: PGDumpPlan, to script: inout PGDumpScript, on connection: any PostgresConnection) async throws {
        var wroteSection = false
        for sequence in plan.sequences {
            guard try await may("SELECT", sequence.qualifiedName, sequence: true, on: connection) else {
                report.record(TransferIssue(location: sequence.schema + "." + sequence.name, message: "Its value couldn’t be read: this role may not read the sequence."))
                continue
            }
            let result = try await connection.query("SELECT last_value::text, is_called::text FROM " + sequence.qualifiedName)
            guard let row = result.rows.first, let value = row.first ?? nil else { continue }
            let isCalled = (row.count > 1 ? row[1] : nil) == "true"
            let target: String
            if sequence.isIdentity, let owner = sequence.ownedBy {
                target = "pg_catalog.pg_get_serial_sequence(" + PGValues.literal(owner.table.qualifiedName) + ", " + PGValues.literal(owner.column) + ")"
            } else {
                target = PGValues.literal(sequence.qualifiedName)
            }
            if !wroteSection {
                try script.section("Sequence values")
                wroteSection = true
            }
            try script.statement("SELECT pg_catalog.setval(" + target + ", " + value + ", " + (isCalled ? "true" : "false") + ");")
        }
    }

    // MARK: Owners and privileges

    private func writeOwnersAndPrivileges(_ plan: PGDumpPlan, to script: inout PGDumpScript) throws {
        try script.section("Owners and privileges")
        for schema in plan.schemas where schema.name != "public" {
            let name = PostgresSQL.quoteIdentifier(schema.name)
            if !schema.owner.isEmpty { try script.statement("ALTER SCHEMA " + name + " OWNER TO " + PostgresSQL.quoteIdentifier(schema.owner) + ";") }
            if plan.schemaACL.contains(ScalarName(schema.name)) {
                try script.statement("REVOKE ALL ON SCHEMA " + name + " FROM PUBLIC;")
                for grant in plan.schemaGrants[ScalarName(schema.name)] ?? [] { try script.statement(Self.grantStatement(grant, on: "SCHEMA " + name)) }
            }
        }
        for (type, _) in plan.types {
            let word = type.kind == .domain ? "DOMAIN" : "TYPE"
            try writeOwnership(of: type.oid, object: word + " " + PGTransferNames.qualified(type.schema, type.name), plan: plan, to: &script)
        }
        for sequence in plan.sequences where !sequence.isIdentity && sequence.ownedBy == nil {
            try script.statement("ALTER SEQUENCE " + sequence.qualifiedName + " OWNER TO " + PostgresSQL.quoteIdentifier(sequence.owner) + ";")
        }
        for table in plan.tables {
            try writeOwnership(of: table.details.relation.oid, object: "TABLE " + table.name, plan: plan, to: &script)
        }
        for item in plan.late {
            switch item {
            case .view(let details):
                let word = details.relation.kind == .materializedView ? "MATERIALIZED VIEW" : "VIEW"
                try writeOwnership(of: details.relation.oid, object: word + " " + details.relation.ref.qualifiedName, grantWord: "TABLE " + details.relation.ref.qualifiedName,
                                   plan: plan, to: &script)
            case .function(let function, _):
                let signature = PGTransferNames.qualified(function.schema, function.name) + "(" + function.arguments + ")"
                try writeOwnership(of: function.oid, object: Self.functionWord(function.kind) + " " + signature,
                                   grantWord: (function.kind == .procedure ? "PROCEDURE " : "FUNCTION ") + signature, plan: plan, to: &script)
            }
        }
    }

    private func writeOwnership(of oid: UInt32, object: String, grantWord: String? = nil, plan: PGDumpPlan, to script: inout PGDumpScript) throws {
        if let owner = plan.owners[oid], !owner.isEmpty {
            try script.statement("ALTER " + object + " OWNER TO " + PostgresSQL.quoteIdentifier(owner) + ";")
        }
        guard plan.hasACL.contains(oid) else { return }
        let on = grantWord ?? object
        try script.statement("REVOKE ALL ON " + on + " FROM PUBLIC;")
        for grant in plan.grants[oid] ?? [] { try script.statement(Self.grantStatement(grant, on: on)) }
    }

    static func grantStatement(_ grant: PGDumpPlan.Grant, on object: String) -> String {
        let grantee = grant.grantee == "PUBLIC" ? "PUBLIC" : PostgresSQL.quoteIdentifier(grant.grantee)
        return "GRANT " + grant.privilege + " ON " + object + " TO " + grantee + (grant.isGrantable ? " WITH GRANT OPTION" : "") + ";"
    }
}

/// A dump's script as it's written: statements a line or more each, comments naming the sections, and with drops,
/// a DROP before each CREATE.
struct PGDumpScript {
    let sink: ExportSink
    let drops: Bool

    mutating func text(_ text: String) throws {
        try sink.append(text.utf8)
    }

    mutating func statement(_ statement: String) throws {
        try text(statement + "\n")
    }

    mutating func drop(_ statement: String) throws {
        if drops { try self.statement(statement) }
    }

    mutating func section(_ title: String) throws {
        try text("\n--\n-- " + Self.comment(title) + "\n--\n\n")
    }

    /// Text for a `--` comment: its line breaks (a carriage return is one to the server too), which would end the comment
    /// and leave the rest to run as SQL, as spaces.
    static func comment(_ text: String) -> String {
        ScalarText.rewriting(text) { $0 == "\n" || $0 == "\r" ? " " : nil }
    }

    /// What every dump starts with: where it came from, and settings that let it restore anywhere: no time limits,
    /// UTF-8, strings without backslash escapes, function bodies not checked before what they use exists, the search
    /// path the definitions were written for.
    mutating func header(database: String, server: String, searchPath: String, date: Date) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        try text("""
            --
            -- PostgreSQL database dump of \(Self.comment(database)), written by PuggleDB
            -- Server \(server), \(formatter.string(from: date))
            --

            SET statement_timeout = 0;
            SET lock_timeout = 0;
            SET idle_in_transaction_session_timeout = 0;
            SET client_encoding = 'UTF8';
            SET standard_conforming_strings = on;
            SELECT pg_catalog.set_config('search_path', \(PGValues.literal(searchPath)), false);
            SET check_function_bodies = false;
            SET xmloption = content;
            SET client_min_messages = warning;
            SET row_security = off;

            """)
    }

    mutating func footer() throws {
        try text("\n--\n-- The dump ends here.\n--\n")
    }
}
