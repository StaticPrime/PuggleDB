import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let createDatashare = RedshiftStandInRule(
        "sharing.create-datashare",
        sources: ["dg/r_CREATE_DATASHARE.html", "dg/r_SVV_DATASHARES.html"],
        summary: "CREATE DATASHARE name [[SET] PUBLICACCESSIBLE [=] TRUE | FALSE] records a datashare this namespace produces, owned by the user who made it, through the stand-in's own procedure, tagged CREATE DATASHARE. A superuser, the database's owner or a holder of CREATE DATASHARE may make one. It runs inside a transaction block too, which the page doesn't rule out (inferred).")

    static let alterDatashare = RedshiftStandInRule(
        "sharing.alter-datashare",
        sources: ["dg/r_ALTER_DATASHARE.html", "dg/r_SVV_DATASHARE_OBJECTS.html"],
        summary: "ALTER DATASHARE … ADD or REMOVE TABLE, SCHEMA, FUNCTION, ALL TABLES IN SCHEMA or ALL FUNCTIONS IN SCHEMA, SET PUBLICACCESSIBLE and SET INCLUDENEW … FOR SCHEMA change the datashare's record, tagged ALTER DATASHARE. An object's schema goes into the datashare before the object, a function is named with its argument types, and only a superuser sets INCLUDENEW.")

    static let dropDatashare = RedshiftStandInRule(
        "sharing.drop-datashare",
        sources: ["dg/r_DROP_DATASHARE.html"],
        summary: "DROP DATASHARE name drops the datashare with its objects, consumers and grants, tagged DROP DATASHARE: a superuser, its owner, the database's owner or a holder of DROP DATASHARE may drop it.")

    static let datashareGrant = RedshiftStandInRule(
        "sharing.datashare-grant",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_SVV_DATASHARE_CONSUMERS.html", "dg/r_SVV_DATASHARE_PRIVILEGES.html"],
        summary: "GRANT and REVOKE of ALTER or SHARE ON DATASHARE to or from users, roles, groups and PUBLIC, of USAGE ON DATASHARE to or from a namespace or an account, and of EXECUTE ON PROCEDURE … TO or FROM DATASHARE change the datashare's grants, consumers or procedures, tagged GRANT or REVOKE. GRANT names one consumer, REVOKE a list. WITH GRANT OPTION is taken and not kept (inferred). They run inside a transaction block too.")

    static let datasharePrivilege = RedshiftStandInRule(
        "sharing.datashare-privilege",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "A datashare takes only ALTER and SHARE for users, roles, groups and PUBLIC, and only USAGE for a namespace or an account; any other permission, ALL among them, is refused when the statement runs, in PostgreSQL 8.0's words for a privilege an object doesn't have.",
        code: "0LP01", message: "invalid privilege type {privilege} for datashare")

    static let datashareGap = RedshiftStandInRule(
        "sharing.datashare-gap",
        sources: ["dg/r_CREATE_DATASHARE.html", "dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "What a datashare needs another AWS service for, a datashare managed by AWS Data Exchange (MANAGEDBY ADX) and USAGE granted to an account VIA DATA CATALOG (AWS Lake Formation), is refused in the stand-in's own words.",
        isGap: true)

    static let datashareDatabase = RedshiftStandInRule(
        "sharing.datashare-database",
        sources: ["dg/r_CREATE_DATABASE.html", "dg/r_SVV_DATASHARES.html"],
        summary: "CREATE DATABASE name [WITH PERMISSIONS] FROM DATASHARE share OF [ACCOUNT 'account'] NAMESPACE 'namespace' runs only outside a transaction block. It records the database as the one made from a datashare another namespace grants this one, which SVV_DATASHARES gives as the inbound datashare's consumer_database, tagged CREATE DATABASE. A superuser or a user with CREATEDB may make it, and only one database to a datashare: a second is refused while the first is there (the words are the stand-in's).")

    static let externalSchema = RedshiftStandInRule(
        "sharing.external-schema",
        sources: ["dg/r_CREATE_EXTERNAL_SCHEMA.html", "dg/r_SVV_EXTERNAL_SCHEMAS.html", "dg/r_SVV_ALL_SCHEMAS.html"],
        summary: "CREATE EXTERNAL SCHEMA [IF NOT EXISTS] name FROM DATA CATALOG (also when FROM goes straight on to its clauses), HIVE METASTORE, POSTGRES, MYSQL, KINESIS, MSK, KAFKA or REDSHIFT makes an empty schema owned by the user who made it and records its source, its external database and its other clauses for SVV_EXTERNAL_SCHEMAS (eskind 1, 2, 3, 8, 9, 10, 10 and 4), in one step tagged CREATE SCHEMA (inferred). Nothing outside is reached: the catalog, the database, the stream and the IAM role it names aren't checked.")

    static let externalSchemaClause = RedshiftStandInRule(
        "sharing.external-schema-clause",
        sources: ["dg/r_CREATE_EXTERNAL_SCHEMA.html"],
        summary: "Clauses the page rules out for a source are refused when the statement runs: SCHEMA with MYSQL, CREATE EXTERNAL DATABASE IF NOT EXISTS with HIVE METASTORE, and 'SESSION' as IAM_ROLE or CATALOG_ROLE with a source other than DATA CATALOG. The words are the stand-in's.",
        code: "0A000", message: "{clause} can't be used with FROM {source}")

    static let externalTable = RedshiftStandInRule(
        "sharing.external-table",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html", "dg/r_SVV_EXTERNAL_TABLES.html", "dg/r_SVV_EXTERNAL_COLUMNS.html", "dg/r_SHOW_EXTERNAL_TABLE.html"],
        summary: "CREATE EXTERNAL TABLE schema.table (columns) [PARTITIONED BY (columns)] [ROW FORMAT DELIMITED … | ROW FORMAT SERDE '…' [WITH SERDEPROPERTIES (…)]] STORED AS … LOCATION '…' [TABLE PROPERTIES (…)] runs only outside a transaction block and records the table's definition in its external schema, tagged CREATE EXTERNAL TABLE; only the schema's owner or a superuser may. Column types are kept as written, in lower case and without spaces but between words, as SHOW EXTERNAL TABLE gives them. Each file format gets Hive's input format, output format and SerDe, as SHOW EXTERNAL TABLE shows them for PARQUET; the other formats' class names are Hive's own (inferred).")

    static let externalTableSchema = RedshiftStandInRule(
        "sharing.external-table-schema",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html", "dg/r_ALTER_TABLE.html"],
        summary: "An external table named without its external schema is refused when the statement runs: search path isn't supported for external tables, which must be qualified by an external schema name. The words are the stand-in's.",
        code: "3F000", message: "external table {table} must be qualified by an external schema name")

    static let externalTableColumn = RedshiftStandInRule(
        "sharing.external-table-column",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html"],
        summary: "A partition column with a table column's name, or a column named twice, is refused when the statement runs, in PostgreSQL 8.0's words for a column given twice.",
        code: "42701", message: "column \"{column}\" specified more than once")

    static let externalTablePseudocolumn = RedshiftStandInRule(
        "sharing.external-table-pseudocolumn",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html", "dg/r_CREATE_EXTERNAL_TABLE_usage.html"],
        summary: "A column named \"$path\" or \"$size\", the pseudocolumns Redshift gives every external table, is refused when the statement runs, in PostgreSQL 8.0's words for a column named as a system column (inferred).",
        code: "42701", message: "column name \"{column}\" conflicts with a system column name")

    static let externalTableDatabase = RedshiftStandInRule(
        "sharing.external-table-database",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html"],
        summary: "An external table named with a database other than the session's is refused when the statement runs, in PostgreSQL 8.0's words for a name that reaches into another database (inferred: the page lets the name carry its database, and refuses one that doesn't exist).",
        code: "0A000", message: "cross-database references are not implemented: \"{name}\"")

    static let externalTableGap = RedshiftStandInRule(
        "sharing.external-table-gap",
        sources: ["dg/r_CREATE_EXTERNAL_TABLE.html", "dg/r_INSERT_external_table.html"],
        summary: "CREATE EXTERNAL TABLE … AS a query, which writes its rows to Amazon S3, is refused in the stand-in's own words. An external table's data stays in Amazon S3 and is never made up: the stand-in keeps only its definition, so a query or an INSERT that names one finds no such relation.",
        isGap: true)

    static let externalTableAlter = RedshiftStandInRule(
        "sharing.external-table-alter",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_external-table.html", "dg/r_SVV_EXTERNAL_PARTITIONS.html", "dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html"],
        summary: "ALTER TABLE … SET LOCATION, SET FILE FORMAT, SET TABLE PROPERTIES, ADD [IF NOT EXISTS] PARTITION (…) LOCATION … (several partitions at once), DROP PARTITION (…) and PARTITION (…) SET LOCATION run only outside a transaction block, where Redshift names them ALTER EXTERNAL TABLE, and change the external table's record, tagged ALTER TABLE (inferred). SET FILE FORMAT takes AVRO, PARQUET, RCFILE, SEQUENCEFILE and TEXTFILE.")

    static let externalTableDrop = RedshiftStandInRule(
        "sharing.external-table-drop",
        sources: ["dg/r_DROP_TABLE.html", "dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html", "dg/r_CREATE_EXTERNAL_TABLE.html"],
        summary: "DROP TABLE that names schema-qualified tables runs in one step tagged DROP TABLE: the external tables among them go first, which runs only outside a transaction block, where Redshift names it DROP EXTERNAL TABLE; then the rest go as PostgreSQL drops tables. Only the external schema's owner or a superuser drops an external table, as only they make one (inferred from dg/r_CREATE_EXTERNAL_TABLE.html).")

    static let externalDatabaseDrop = RedshiftStandInRule(
        "sharing.external-database-drop",
        sources: ["dg/r_DROP_SCHEMA.html", "dg/r_SVV_EXTERNAL_DATABASES.html"],
        summary: "DROP SCHEMA [IF EXISTS] names DROP EXTERNAL DATABASE [CASCADE | RESTRICT] drops the schemas and the external databases they name, in one step tagged DROP SCHEMA: the tables of every external schema over one of those databases go too, a database with tables only with CASCADE, and a Hive metastore's database is refused.")

    /// The rules of the sharing area: datashares, databases made from them, external schemas and external tables.
    static let sharingRules: [RedshiftStandInRule] = [
        createDatashare, alterDatashare, dropDatashare, datashareGrant, datasharePrivilege, datashareGap, datashareDatabase, externalSchema,
        externalSchemaClause, externalTable, externalTableSchema, externalTableColumn, externalTablePseudocolumn, externalTableDatabase,
        externalTableGap, externalTableAlter, externalTableDrop, externalDatabaseDrop,
    ]

    /// The pseudocolumns every external table has, which no column of one may be named (dg/r_CREATE_EXTERNAL_TABLE.html).
    static let externalPseudocolumns: Set<String> = ["$path", "$size"]

    /// Hive's input format, output format and SerDe for each of STORED AS's and SET FILE FORMAT's formats
    /// (dg/r_CREATE_EXTERNAL_TABLE.html, dg/r_SHOW_EXTERNAL_TABLE.html).
    static let externalFileFormats: [String: (input: String, output: String, serde: String)] = [
        "PARQUET": ("org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat", "org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat",
                    "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe"),
        "TEXTFILE": ("org.apache.hadoop.mapred.TextInputFormat", "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat",
                     "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"),
        "ORC": ("org.apache.hadoop.hive.ql.io.orc.OrcInputFormat", "org.apache.hadoop.hive.ql.io.orc.OrcOutputFormat", "org.apache.hadoop.hive.ql.io.orc.OrcSerde"),
        "RCFILE": ("org.apache.hadoop.hive.ql.io.RCFileInputFormat", "org.apache.hadoop.hive.ql.io.RCFileOutputFormat",
                   "org.apache.hadoop.hive.serde2.columnar.ColumnarSerDe"),
        "SEQUENCEFILE": ("org.apache.hadoop.mapred.SequenceFileInputFormat", "org.apache.hadoop.hive.ql.io.HiveSequenceFileOutputFormat",
                         "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"),
        "AVRO": ("org.apache.hadoop.hive.ql.io.avro.AvroContainerInputFormat", "org.apache.hadoop.hive.ql.io.avro.AvroContainerOutputFormat",
                 "org.apache.hadoop.hive.serde2.avro.AvroSerDe"),
    ]

    /// The formats ALTER TABLE … SET FILE FORMAT takes (dg/r_ALTER_TABLE.html).
    static let alterFileFormats: Set<String> = ["AVRO", "PARQUET", "RCFILE", "SEQUENCEFILE", "TEXTFILE"]

    /// The SerDe of ROW FORMAT DELIMITED and of INPUTFORMAT … OUTPUTFORMAT without a ROW FORMAT: Hive's default.
    static let delimitedSerDe = "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"

    /// SVV_EXTERNAL_SCHEMAS's eskind for the sources the setup's pg_standin.eskind doesn't number itself
    /// (dg/r_SVV_EXTERNAL_SCHEMAS.html).
    static let externalSchemaKinds: [String: Int] = ["HIVE METASTORE": 2, "MYSQL": 8, "KINESIS": 9, "MSK": 10, "KAFKA": 10]
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// Plans the sharing area's statements: datashares and their grants, databases made from datashares, external
    /// schemas and external tables. True when the statement is the area's, planned or refused here; false for every other
    /// statement, which run() goes on to plan.
    mutating func planSharing(context: inout RedshiftStandInRewriteContext) -> Bool {
        let isSharing: Bool
        switch statement.keyword(0) {
        case "CREATE":
            isSharing = planSharingCreate(context: context)
        case "ALTER":
            isSharing = planSharingAlter(context: context)
        case "DROP":
            isSharing = planSharingDrop(context: context)
        case "GRANT", "REVOKE":
            isSharing = isDatashareGrant()
            if isSharing { planDatashareGrant() }
        default:
            isSharing = false
        }
        if isSharing { context.hasWorkInTransaction = true }
        return isSharing
    }

    private mutating func planSharingCreate(context: RedshiftStandInRewriteContext) -> Bool {
        if statement.isWord(1, "DATASHARE") {
            planCreateDatashare()
        } else if statement.isWord(1, "EXTERNAL"), statement.isWord(2, "SCHEMA") {
            planCreateExternalSchema()
        } else if statement.isWord(1, "EXTERNAL"), statement.isWord(2, "TABLE") {
            planCreateExternalTable(context: context)
        } else if statement.isWord(1, "DATABASE"), let from = datashareDatabaseFrom() {
            planCreateDatashareDatabase(from: from, context: context)
        } else {
            return false
        }
        return true
    }

    private mutating func planSharingAlter(context: RedshiftStandInRewriteContext) -> Bool {
        if statement.isWord(1, "DATASHARE") {
            planAlterDatashare()
            return true
        }
        guard statement.isWord(1, "TABLE"), let name = statement.qualifiedName(at: 2), isExternalTableClause(at: name.end) else { return false }
        planAlterExternalTable(name: name, context: context)
        return true
    }

    private mutating func planSharingDrop(context: RedshiftStandInRewriteContext) -> Bool {
        if statement.isWord(1, "DATASHARE") {
            planDropDatashare()
            return true
        }
        if statement.isWord(1, "TABLE") {
            return planDropTables(context: context)
        }
        if statement.isWord(1, "SCHEMA"), let clause = externalDatabaseClause() {
            planDropExternalDatabases(clause: clause)
            return true
        }
        return false
    }

    // MARK: Building blocks

    /// The name at token `index`, folded as Redshift folds names; nil for anything but a name.
    private func sharingName(_ index: Int) -> String? {
        statement.isName(index) ? statement.name(index, caseSensitive: caseSensitive) : nil
    }

    /// A user's, role's or group's name at token `index`: quoted, it keeps its case.
    private func principalName(_ index: Int) -> String? {
        statement.isName(index) ? statement.name(index, caseSensitive: caseSensitive, keepCase: true) : nil
    }

    /// A table or routine name as the backend reads it: each part quoted, the schema's when it's given. A name that
    /// starts with # is a temporary table's, in pg_temp (syntax.temp-names).
    private func backendName(_ parts: [Int]) -> String? {
        var names: [String] = []
        for part in parts {
            guard let name = sharingName(part) else { return nil }
            if parts.count == 1, statement.token(part)?.kind == .word, name.hasPrefix("#") {
                return "pg_temp." + RedshiftStandInSQLText.quotedName(String(name.dropFirst()))
            }
            names.append(RedshiftStandInSQLText.quotedName(name))
        }
        return names.joined(separator: ".")
    }

    /// `[=] TRUE | FALSE` from `start`: the value and the index past it, or nil and the index of the token that isn't one.
    private func sharingFlag(at start: Int) -> (value: Bool?, next: Int) {
        let index = statement.isOperator(start, "=") ? start + 1 : start
        if statement.isWord(index, "TRUE") { return (true, index + 1) }
        if statement.isWord(index, "FALSE") { return (false, index + 1) }
        return (nil, index)
    }

    /// The pieces from `from` to `end` split at commas outside brackets, `<…>` counted too, as nested external types
    /// (`array<struct<a:int, b:varchar(20)>>`) hold commas.
    private func sharingPieces(from: Int, before end: Int) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        var start = from
        var depth = 0
        var index = from
        while index < end {
            if statement.isPunctuation(index, "(") || statement.isPunctuation(index, "["), let close = statement.closing(index), close < end {
                index = close + 1
                continue
            }
            if statement.token(index)?.kind == .operatorSymbol {
                let text = statement.text(index)
                depth += text.filter { $0 == "<" }.count - text.filter { $0 == ">" }.count
            } else if depth <= 0, statement.isPunctuation(index, ",") {
                pieces.append(start..<index)
                start = index + 1
            }
            index += 1
        }
        if start < end || !pieces.isEmpty { pieces.append(start..<end) }
        return pieces
    }

    /// The tokens in `range` as one type: words in lower case, a space only between two words (`decimal(18,9)`,
    /// `double precision`, `array<varchar(20)>`), as SHOW EXTERNAL TABLE writes a column's type.
    private func typeText(_ range: Range<Int>) -> String {
        var text = ""
        var previousIsWord = false
        for index in range {
            guard let token = statement.token(index) else { continue }
            let isWord = token.kind == .word
            if isWord, previousIsWord { text += " " }
            text += isWord ? statement.text(index).lowercased() : statement.text(index)
            previousIsWord = isWord
        }
        return text
    }

    /// `( 'name' = 'value' [, …] )` at `open`: the pairs and the index past `)`. Refuses the text (and gives nil) when
    /// it isn't that.
    private mutating func sharingProperties(at open: Int) -> (pairs: [String: Any?], end: Int)? {
        guard statement.isPunctuation(open, "("), let close = statement.closing(open) else {
            refuseSyntax(at: open)
            return nil
        }
        var pairs: [String: Any?] = [:]
        for piece in statement.commaSeparated(from: open + 1, before: close) {
            guard let key = statement.stringValue(piece.lowerBound) else {
                refuseSyntax(at: piece.lowerBound)
                return nil
            }
            guard statement.isOperator(piece.lowerBound + 1, "="), piece.count == 3 else {
                refuseSyntax(at: piece.lowerBound + 1)
                return nil
            }
            guard let value = literalText(piece.lowerBound + 2) else {
                refuseSyntax(at: piece.lowerBound + 2)
                return nil
            }
            pairs[key] = value
        }
        if pairs.isEmpty {
            refuseSyntax(at: open + 1)
            return nil
        }
        return (pairs, close + 1)
    }

    /// The text of a string or number token; nil for anything else.
    private func literalText(_ index: Int) -> String? {
        if let value = statement.stringValue(index) { return value }
        return statement.token(index)?.kind == .number ? statement.text(index) : nil
    }

    /// `( column = value [, …] )` at `open`, a partition's values: `[[column, value], …]` in the order given, and the
    /// index past `)`. Refuses the text (and gives nil) when it isn't that.
    private mutating func partitionValues(at open: Int) -> (values: [Any?], end: Int)? {
        guard statement.isPunctuation(open, "("), let close = statement.closing(open) else {
            refuseSyntax(at: open)
            return nil
        }
        var values: [Any?] = []
        for piece in statement.commaSeparated(from: open + 1, before: close) {
            guard let column = sharingName(piece.lowerBound) else {
                refuseSyntax(at: piece.lowerBound)
                return nil
            }
            guard statement.isOperator(piece.lowerBound + 1, "=") else {
                refuseSyntax(at: piece.lowerBound + 1)
                return nil
            }
            guard piece.count == 3, let value = literalText(piece.lowerBound + 2) else {
                refuseSyntax(at: piece.lowerBound + 2)
                return nil
            }
            values.append([column, value] as [Any?])
        }
        if values.isEmpty {
            refuseSyntax(at: open + 1)
            return nil
        }
        return (values, close + 1)
    }

    /// The argument types of a routine's signature between `open` and `close`, each without the argument's name: the
    /// backend's to_regprocedure reads types only.
    private func argumentTypes(from open: Int, before close: Int) -> [String] {
        // Words that start a type of more than one word, so a word after them is the type's own.
        let typeStarts: Set<String> = ["DOUBLE", "CHARACTER", "CHAR", "NATIONAL", "NCHAR", "BIT", "TIME", "TIMESTAMP", "INTERVAL"]
        return statement.commaSeparated(from: open + 1, before: close).compactMap { piece in
            guard !piece.isEmpty else { return nil }
            var start = piece.lowerBound
            if piece.count > 1, statement.isName(start), !statement.isWord(start, oneOf: typeStarts), statement.isName(start + 1) {
                start += 1
            }
            return typeText(start..<piece.upperBound)
        }
    }

    /// A routine named with its argument types at `index` (`schema.name(type, …)`): the signature for the backend and the
    /// index past it. Refuses the text (and gives nil) when it isn't one.
    private mutating func routineSignature(at index: Int) -> (signature: String, end: Int)? {
        guard let name = statement.qualifiedName(at: index), name.parts.count <= 2, let backend = backendName(name.parts) else {
            refuseSyntax(at: index)
            return nil
        }
        guard statement.isPunctuation(name.end, "("), let close = statement.closing(name.end) else {
            refuseSyntax(at: name.end)
            return nil
        }
        return (backend + "(" + argumentTypes(from: name.end, before: close).joined(separator: ", ") + ")", close + 1)
    }

    /// `PERFORM pg_standin.function(arguments);`, a statement of a DO block's body.
    private static func perform(_ function: String, _ arguments: [String]) -> String {
        "PERFORM pg_standin.\(function)(" + arguments.joined(separator: ", ") + ");"
    }

    /// A text value for the backend.
    private static func value(_ text: String) -> String {
        RedshiftStandInSQLText.value(text)
    }

    /// A JSON object as a text value for the backend.
    private static func json(_ object: [String: Any?]) -> String {
        RedshiftStandInSQLText.value(RedshiftStandInSQLText.json(object))
    }

    /// Runs `body` as one DO block in the client's statement's place, tagged as Redshift tags the statement.
    private mutating func runSharingBlock(_ body: [String], tag: String, rule: RedshiftStandInRule) {
        plan.action = .replace("DO " + RedshiftStandInSQLText.dollarQuoted("BEGIN " + body.joined(separator: " ") + " END"))
        plan.commandTag = tag
        plan.apply(rule)
    }

    // MARK: Datashares

    private mutating func planCreateDatashare() {
        guard let share = sharingName(2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = 3
        var publiclyAccessible = false
        if statement.isWord(index, "SET") || statement.isWord(index, "PUBLICACCESSIBLE") {
            if statement.isWord(index, "SET") { index += 1 }
            guard statement.isWord(index, "PUBLICACCESSIBLE") else {
                refuseSyntax(at: index)
                return
            }
            let flag = sharingFlag(at: index + 1)
            guard let value = flag.value else {
                refuseSyntax(at: flag.next)
                return
            }
            publiclyAccessible = value
            index = flag.next
        }
        var managedBy: Int?
        if index > 3, statement.isPunctuation(index, ",") {
            guard statement.isWord(index + 1, "MANAGEDBY") else {
                refuseSyntax(at: index + 1)
                return
            }
            index += 1
        }
        if statement.isWord(index, "MANAGEDBY") {
            guard statement.isName(index + 1) else {
                refuseSyntax(at: index + 1)
                return
            }
            managedBy = index
            index += 2
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        if let managedBy {
            gap("datashares managed by AWS Data Exchange (MANAGEDBY ADX)", rule: Rules.datashareGap, at: managedBy)
            return
        }
        runSharingBlock([Self.perform("create_datashare", [Self.value(share), publiclyAccessible ? "true" : "false"])], tag: "CREATE DATASHARE",
                        rule: Rules.createDatashare)
    }

    private mutating func planAlterDatashare() {
        guard let share = sharingName(2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = 3
        var changes: [[String: Any?]] = []
        if statement.isWord(index, "ADD") || statement.isWord(index, "REMOVE") {
            let action = statement.isWord(index, "ADD") ? "add" : "remove"
            index += 1
            let kind: String
            if statement.isWord(index, oneOf: ["TABLE", "SCHEMA", "FUNCTION"]) {
                kind = statement.keyword(index).lowercased()
                index += 1
            } else if statement.isWord(index, "ALL"), statement.isWord(index + 1, oneOf: ["TABLES", "FUNCTIONS"]) {
                guard statement.isWord(index + 2, "IN") else {
                    refuseSyntax(at: index + 2)
                    return
                }
                guard statement.isWord(index + 3, "SCHEMA") else {
                    refuseSyntax(at: index + 3)
                    return
                }
                kind = "all " + statement.keyword(index + 1).lowercased()
                index += 4
            } else {
                refuseSyntax(at: index)
                return
            }
            var objects: [Any?] = []
            for piece in statement.commaSeparated(from: index, before: statement.count) {
                guard !piece.isEmpty else {
                    refuseSyntax(at: piece.lowerBound)
                    return
                }
                switch kind {
                case "table":
                    guard let name = statement.qualifiedName(at: piece.lowerBound), name.parts.count <= 2, let backend = backendName(name.parts) else {
                        refuseSyntax(at: piece.lowerBound)
                        return
                    }
                    guard name.end == piece.upperBound else {
                        refuseSyntax(at: name.end)
                        return
                    }
                    objects.append(backend)
                case "function":
                    guard let routine = routineSignature(at: piece.lowerBound) else { return }
                    guard routine.end == piece.upperBound else {
                        refuseSyntax(at: routine.end)
                        return
                    }
                    objects.append(routine.signature)
                default:
                    guard let schema = sharingName(piece.lowerBound) else {
                        refuseSyntax(at: piece.lowerBound)
                        return
                    }
                    guard piece.count == 1 else {
                        refuseSyntax(at: piece.lowerBound + 1)
                        return
                    }
                    objects.append(schema)
                }
            }
            if objects.isEmpty {
                refuseSyntax(at: index)
                return
            }
            changes.append(["action": action, "object_type": kind, "objects": objects])
        } else {
            // SET PUBLICACCESSIBLE and SET INCLUDENEW … FOR SCHEMA, either or both.
            var setsPublic = false
            var setsNew = false
            while index < statement.count || changes.isEmpty {
                guard statement.isWord(index, "SET") else {
                    refuseSyntax(at: index)
                    return
                }
                if !setsPublic, statement.isWord(index + 1, "PUBLICACCESSIBLE") {
                    let flag = sharingFlag(at: index + 2)
                    guard let value = flag.value else {
                        refuseSyntax(at: flag.next)
                        return
                    }
                    changes.append(["action": "set", "publicly_accessible": value])
                    setsPublic = true
                    index = flag.next
                } else if !setsNew, statement.isWord(index + 1, "INCLUDENEW") {
                    let flag = sharingFlag(at: index + 2)
                    guard let value = flag.value else {
                        refuseSyntax(at: flag.next)
                        return
                    }
                    guard statement.isWord(flag.next, "FOR") else {
                        refuseSyntax(at: flag.next)
                        return
                    }
                    guard statement.isWord(flag.next + 1, "SCHEMA") else {
                        refuseSyntax(at: flag.next + 1)
                        return
                    }
                    guard let schema = sharingName(flag.next + 2) else {
                        refuseSyntax(at: flag.next + 2)
                        return
                    }
                    changes.append(["action": "set", "include_new": value, "schema": schema])
                    setsNew = true
                    index = flag.next + 3
                } else {
                    refuseSyntax(at: index + 1)
                    return
                }
            }
        }
        runSharingBlock(changes.map { Self.perform("alter_datashare", [Self.value(share), Self.json($0)]) }, tag: "ALTER DATASHARE", rule: Rules.alterDatashare)
    }

    private mutating func planDropDatashare() {
        guard let share = sharingName(2) else {
            refuseSyntax(at: 2)
            return
        }
        if statement.count > 3 {
            refuseSyntax(at: 3)
            return
        }
        runSharingBlock([Self.perform("drop_datashare", [Self.value(share)])], tag: "DROP DATASHARE", rule: Rules.dropDatashare)
    }

    // MARK: Datashare grants

    /// Whether a GRANT or REVOKE is the sharing area's: DATASHARE comes right after ON, TO or FROM, outside brackets.
    /// Every other GRANT and REVOKE, CREATE, ALTER and DROP DATASHARE granted to a role among them, is the access area's.
    private func isDatashareGrant() -> Bool {
        var index = 1
        while index < statement.count {
            if statement.isPunctuation(index, "("), let close = statement.closing(index) {
                index = close + 1
                continue
            }
            if statement.isWord(index, "DATASHARE"), statement.isWord(index - 1, oneOf: ["ON", "TO", "FROM"]) { return true }
            index += 1
        }
        return false
    }

    private mutating func planDatashareGrant() {
        let isGrant = statement.isWord(0, "GRANT")
        guard let on = statement.firstWord("ON", from: 1) else {
            // GRANT … TO DATASHARE without ON.
            refuseSyntax(at: 1)
            return
        }
        var privileges: [(name: String, index: Int)] = []
        for piece in statement.commaSeparated(from: 1, before: on) {
            guard !piece.isEmpty, statement.token(piece.lowerBound)?.kind == .word else {
                refuseSyntax(at: piece.lowerBound)
                return
            }
            let word = statement.keyword(piece.lowerBound)
            let length = word == "ALL" && statement.isWord(piece.lowerBound + 1, "PRIVILEGES") ? 2 : 1
            guard piece.count == length else {
                refuseSyntax(at: piece.lowerBound + length)
                return
            }
            privileges.append((word, piece.lowerBound))
        }
        if privileges.isEmpty {
            refuseSyntax(at: 1)
            return
        }
        if statement.isWord(on + 1, "DATASHARE") {
            planDatasharePermissions(privileges, on: on, isGrant: isGrant)
        } else if statement.isWord(on + 1, "PROCEDURE") {
            planDatashareProcedure(privileges, on: on, isGrant: isGrant)
        } else {
            // Only stored procedures are granted to a datashare; functions go in with ALTER DATASHARE.
            refuseSyntax(at: on + 1)
        }
    }

    /// GRANT { ALTER | SHARE } … TO users, roles, groups or PUBLIC; GRANT USAGE … TO NAMESPACE or ACCOUNT; and their
    /// REVOKEs.
    private mutating func planDatasharePermissions(_ privileges: [(name: String, index: Int)], on: Int, isGrant: Bool) {
        guard let share = sharingName(on + 2) else {
            refuseSyntax(at: on + 2)
            return
        }
        let direction = on + 3
        guard statement.isWord(direction, isGrant ? "TO" : "FROM") else {
            refuseSyntax(at: direction)
            return
        }
        var grantees: [(kind: String, name: String, index: Int)] = []
        var viaDataCatalog: Int?
        let pieces = statement.commaSeparated(from: direction + 1, before: statement.count)
        if pieces.isEmpty {
            refuseSyntax(at: direction + 1)
            return
        }
        for piece in pieces {
            let first = piece.lowerBound
            guard !piece.isEmpty else {
                refuseSyntax(at: first)
                return
            }
            let length: Int
            if statement.isWord(first, "NAMESPACE") || statement.isWord(first, "ACCOUNT") {
                guard let target = statement.stringValue(first + 1) else {
                    refuseSyntax(at: first + 1)
                    return
                }
                length = statement.isWord(first, "ACCOUNT") && statement.isWord(first + 2, "VIA") ? 5 : 2
                if length == 5 {
                    guard statement.isWord(first + 3, "DATA") else {
                        refuseSyntax(at: first + 3)
                        return
                    }
                    guard statement.isWord(first + 4, "CATALOG") else {
                        refuseSyntax(at: first + 4)
                        return
                    }
                    viaDataCatalog = viaDataCatalog ?? first + 2
                }
                grantees.append((statement.keyword(first).lowercased(), target, first))
            } else if statement.isWord(first, "ROLE") || statement.isWord(first, "GROUP") {
                guard let name = principalName(first + 1) else {
                    refuseSyntax(at: first + 1)
                    return
                }
                length = 2
                grantees.append((statement.keyword(first).lowercased(), name, first))
            } else if statement.isWord(first, "PUBLIC") {
                length = 1
                grantees.append(("public", "", first))
            } else {
                guard let name = principalName(first) else {
                    refuseSyntax(at: first)
                    return
                }
                // WITH GRANT OPTION is taken and not kept.
                length = statement.isWord(first + 1, "WITH") && statement.isWord(first + 2, "GRANT") && statement.isWord(first + 3, "OPTION") ? 4 : 1
                grantees.append(("user", name, first))
            }
            guard piece.count == length else {
                refuseSyntax(at: first + length)
                return
            }
        }
        let isConsumer = { (kind: String) in kind == "namespace" || kind == "account" }
        if let mixed = grantees.first(where: { isConsumer($0.kind) != isConsumer(grantees[0].kind) }) {
            // A namespace or an account in a list of users, or the other way round.
            refuseSyntax(at: mixed.index)
            return
        }
        let consumers = grantees.filter { isConsumer($0.kind) }
        if isGrant, consumers.count > 1 {
            // GRANT USAGE names one consumer; REVOKE takes a list.
            refuseSyntax(at: consumers[1].index - 1)
            return
        }
        let allowed: Set<String> = consumers.isEmpty ? ["ALTER", "SHARE"] : ["USAGE"]
        if let wrong = privileges.first(where: { !allowed.contains($0.name) }) {
            refuse(Rules.datasharePrivilege, ["privilege": wrong.name], at: wrong.index)
            return
        }
        if let viaDataCatalog {
            gap("datashares granted to AWS Lake Formation (VIA DATA CATALOG)", rule: Rules.datashareGap, at: viaDataCatalog)
            return
        }
        var body: [String] = []
        for privilege in privileges {
            for grantee in grantees {
                body.append(Self.perform("grant_datashare", [Self.value(share), Self.value(privilege.name), Self.value(grantee.kind), Self.value(grantee.name),
                                                             isGrant ? "true" : "false"]))
            }
        }
        runSharingBlock(body, tag: isGrant ? "GRANT" : "REVOKE", rule: Rules.datashareGrant)
    }

    /// GRANT EXECUTE ON PROCEDURE … TO DATASHARE and REVOKE EXECUTE ON PROCEDURE … FROM DATASHARE: a stored procedure
    /// goes into a datashare or comes out of it.
    private mutating func planDatashareProcedure(_ privileges: [(name: String, index: Int)], on: Int, isGrant: Bool) {
        guard privileges.count == 1, privileges[0].name == "EXECUTE" else {
            refuseSyntax(at: privileges.first { $0.name != "EXECUTE" }?.index ?? privileges[1].index)
            return
        }
        guard let routine = routineSignature(at: on + 2) else { return }
        guard statement.isWord(routine.end, isGrant ? "TO" : "FROM") else {
            refuseSyntax(at: routine.end)
            return
        }
        guard statement.isWord(routine.end + 1, "DATASHARE") else {
            refuseSyntax(at: routine.end + 1)
            return
        }
        guard let share = sharingName(routine.end + 2) else {
            refuseSyntax(at: routine.end + 2)
            return
        }
        if routine.end + 3 < statement.count {
            refuseSyntax(at: routine.end + 3)
            return
        }
        let change: [String: Any?] = ["action": isGrant ? "add" : "remove", "object_type": "procedure", "objects": [routine.signature] as [Any?]]
        runSharingBlock([Self.perform("alter_datashare", [Self.value(share), Self.json(change)])], tag: isGrant ? "GRANT" : "REVOKE",
                        rule: Rules.datashareGrant)
    }

    // MARK: Databases made from datashares

    /// For CREATE DATABASE name [WITH PERMISSIONS] FROM DATASHARE …, the index of FROM; nil for any other CREATE DATABASE.
    private func datashareDatabaseFrom() -> Int? {
        var index = 3
        if statement.isWord(index, "WITH"), statement.isWord(index + 1, "PERMISSIONS") { index += 2 }
        return statement.isWord(index, "FROM") && statement.isWord(index + 1, "DATASHARE") ? index : nil
    }

    private mutating func planCreateDatashareDatabase(from: Int, context: RedshiftStandInRewriteContext) {
        guard let database = sharingName(2) else {
            refuseSyntax(at: 2)
            return
        }
        guard let share = sharingName(from + 2) else {
            refuseSyntax(at: from + 2)
            return
        }
        var index = from + 3
        guard statement.isWord(index, "OF") else {
            refuseSyntax(at: index)
            return
        }
        index += 1
        var account: String?
        if statement.isWord(index, "ACCOUNT") {
            guard let value = statement.stringValue(index + 1) else {
                refuseSyntax(at: index + 1)
                return
            }
            account = value
            index += 2
        }
        guard statement.isWord(index, "NAMESPACE") else {
            refuseSyntax(at: index)
            return
        }
        guard let namespace = statement.stringValue(index + 1) else {
            refuseSyntax(at: index + 1)
            return
        }
        if index + 2 < statement.count {
            refuseSyntax(at: index + 2)
            return
        }
        if context.isInBlock {
            refuse(Rules.runAlone, ["command": "CREATE DATABASE"], at: 0)
            return
        }
        let withPermissions = from == 5
        runSharingBlock([Self.perform("create_datashare_database", [Self.value(database), Self.value(share), account.map(Self.value) ?? "NULL",
                                                                    Self.value(namespace), withPermissions ? "true" : "false"])],
                        tag: "CREATE DATABASE", rule: Rules.datashareDatabase)
        // CREATE DATABASE runs only on its own, so the front makes the database once the record is in, as a shared one
        // (dg/r_SVV_REDSHIFT_DATABASES.html).
        plan.effects.append(.superuserSQL("CREATE DATABASE " + RedshiftStandInSQLText.quotedName(database) + " OWNER "
            + RedshiftStandInSQLText.quotedName(session.user)))
        plan.effects.append(.superuserSQL("SELECT pg_standin.set_database_setting(" + Self.value(database) + ", 'database_type', 'shared')"))
    }

    // MARK: External schemas

    private mutating func planCreateExternalSchema() {
        var index = 3
        var ifNotExists = false
        if statement.isWord(index, "IF") {
            guard statement.isWord(index + 1, "NOT") else {
                refuseSyntax(at: index + 1)
                return
            }
            guard statement.isWord(index + 2, "EXISTS") else {
                refuseSyntax(at: index + 2)
                return
            }
            ifNotExists = true
            index += 3
        }
        guard let schema = sharingName(index) else {
            refuseSyntax(at: index)
            return
        }
        index += 1
        guard statement.isWord(index, "FROM") else {
            refuseSyntax(at: index)
            return
        }
        index += 1
        // The source: DATA CATALOG when FROM goes straight on to a clause.
        let source: String
        if statement.isWord(index, "DATA"), statement.isWord(index + 1, "CATALOG") {
            source = "DATA CATALOG"
            index += 2
        } else if statement.isWord(index, "HIVE"), statement.isWord(index + 1, "METASTORE") {
            source = "HIVE METASTORE"
            index += 2
        } else if statement.isWord(index, oneOf: ["POSTGRES", "MYSQL", "KINESIS", "MSK", "REDSHIFT", "KAFKA"]) {
            source = statement.keyword(index)
            index += 1
        } else {
            source = "DATA CATALOG"
        }
        var database = ""
        var options: [String: Any?] = [:]
        var clauses: [String: Int] = [:]
        while index < statement.count {
            let word = statement.keyword(index)
            guard clauses[word] == nil else {
                refuseSyntax(at: index)
                return
            }
            clauses[word] = index
            switch word {
            case "DATABASE", "SCHEMA", "REGION", "SECRET_ARN", "AUTHENTICATION_ARN", "CLUSTER_ARN", "CATALOG_ROLE", "CATALOG_ID", "URI":
                guard let value = statement.stringValue(index + 1) else {
                    refuseSyntax(at: index + 1)
                    return
                }
                if word == "DATABASE" { database = value } else { options[word] = value }
                index += 2
                if word == "URI", statement.isWord(index, "PORT") {
                    guard statement.token(index + 1)?.kind == .number, let port = Int(statement.text(index + 1)) else {
                        refuseSyntax(at: index + 1)
                        return
                    }
                    options["PORT"] = port
                    index += 2
                }
            case "IAM_ROLE":
                if statement.isWord(index + 1, "DEFAULT") {
                    options[word] = "default"
                } else if let value = statement.stringValue(index + 1) {
                    options[word] = value
                } else {
                    refuseSyntax(at: index + 1)
                    return
                }
                index += 2
            case "AUTHENTICATION":
                guard statement.isWord(index + 1, oneOf: ["NONE", "IAM", "MTLS"]) else {
                    refuseSyntax(at: index + 1)
                    return
                }
                options[word] = statement.keyword(index + 1).lowercased()
                index += 2
            case "CREATE":
                // CREATE EXTERNAL DATABASE IF NOT EXISTS: the data catalog's database, which the stand-in only names.
                for (offset, expected) in ["EXTERNAL", "DATABASE", "IF", "NOT", "EXISTS"].enumerated() where !statement.isWord(index + 1 + offset, expected) {
                    refuseSyntax(at: index + 1 + offset)
                    return
                }
                index += 6
            default:
                refuseSyntax(at: index)
                return
            }
        }
        // What the page rules out for a source.
        var ruledOut: [(clause: String, index: Int)] = []
        if source == "MYSQL", let at = clauses["SCHEMA"] { ruledOut.append(("SCHEMA", at)) }
        if source == "HIVE METASTORE", let at = clauses["CREATE"] { ruledOut.append(("CREATE EXTERNAL DATABASE IF NOT EXISTS", at)) }
        if source != "DATA CATALOG" {
            for role in ["IAM_ROLE", "CATALOG_ROLE"] {
                if let at = clauses[role], (options[role] as? String)?.uppercased() == "SESSION" { ruledOut.append(("\(role) 'SESSION'", at)) }
            }
        }
        if let first = ruledOut.min(by: { $0.index < $1.index }) {
            refuse(Rules.externalSchemaClause, ["clause": first.clause, "source": source], at: first.index)
            return
        }
        if let kind = Rules.externalSchemaKinds[source] { options["eskind"] = kind }
        let quoted = RedshiftStandInSQLText.quotedName(schema)
        let register = Self.perform("register_external_schema", [Self.value(schema), Self.value(source), Self.value(database), Self.json(options)])
        let body = ifNotExists
            ? ["IF NOT EXISTS (SELECT FROM pg_catalog.pg_namespace WHERE nspname = \(Self.value(schema))) THEN CREATE SCHEMA \(quoted); \(register)",
               "ELSE CREATE SCHEMA IF NOT EXISTS \(quoted); END IF;"]
            : ["CREATE SCHEMA \(quoted);", register]
        runSharingBlock(body, tag: "CREATE SCHEMA", rule: Rules.externalSchema)
    }

    /// For DROP SCHEMA … DROP EXTERNAL DATABASE …, the index of the clause's DROP; nil without the clause.
    private func externalDatabaseClause() -> Int? {
        var index = 2
        while index + 2 < statement.count {
            if statement.isWord(index, "DROP"), statement.isWord(index + 1, "EXTERNAL"), statement.isWord(index + 2, "DATABASE") { return index }
            index += 1
        }
        return nil
    }

    private mutating func planDropExternalDatabases(clause: Int) {
        var index = 2
        var ifExists = false
        if statement.isWord(index, "IF"), statement.isWord(index + 1, "EXISTS") {
            ifExists = true
            index += 2
        }
        var schemas: [String] = []
        for piece in statement.commaSeparated(from: index, before: clause) {
            guard let schema = sharingName(piece.lowerBound) else {
                refuseSyntax(at: piece.lowerBound)
                return
            }
            guard piece.count == 1 else {
                refuseSyntax(at: piece.lowerBound + 1)
                return
            }
            schemas.append(schema)
        }
        if schemas.isEmpty {
            refuseSyntax(at: index)
            return
        }
        var after = clause + 3
        var behavior = ""
        if statement.isWord(after, "CASCADE") || statement.isWord(after, "RESTRICT") {
            behavior = statement.keyword(after)
            after += 1
        }
        if after < statement.count {
            refuseSyntax(at: after)
            return
        }
        let drop = "DROP SCHEMA " + (ifExists ? "IF EXISTS " : "") + schemas.map(RedshiftStandInSQLText.quotedName).joined(separator: ", ")
            + (behavior.isEmpty ? "" : " " + behavior) + ";"
        runSharingBlock([Self.perform("drop_external_databases", [Self.json(["schemas": schemas.map { $0 as Any? }]), behavior == "CASCADE" ? "true" : "false"]),
                         drop],
                        tag: "DROP SCHEMA", rule: Rules.externalDatabaseDrop)
    }

    // MARK: External tables

    /// A column list between `open` and `close`: `[{"name", "type"}]`, each name with its token, and the token of the
    /// first name without a type. `typed` asks for a type after each name; otherwise a type may follow or not (CREATE
    /// EXTERNAL TABLE AS's partition columns). Refuses the text (and gives nil) when it isn't one.
    private mutating func externalColumns(from open: Int, before close: Int, typed: Bool)
        -> (columns: [Any?], names: [(String, Int)], untyped: Int?)? {
        var columns: [Any?] = []
        var names: [(String, Int)] = []
        var untyped: Int?
        let pieces = sharingPieces(from: open + 1, before: close)
        if pieces.isEmpty {
            refuseSyntax(at: open + 1)
            return nil
        }
        for piece in pieces {
            guard let name = sharingName(piece.lowerBound) else {
                refuseSyntax(at: piece.lowerBound)
                return nil
            }
            if piece.count == 1, typed {
                refuseSyntax(at: piece.upperBound)
                return nil
            }
            if piece.count == 1, untyped == nil { untyped = piece.lowerBound }
            let type = piece.count > 1 ? typeText((piece.lowerBound + 1)..<piece.upperBound) : ""
            columns.append(["name": name, "type": type] as [String: Any?])
            names.append((name, piece.lowerBound))
        }
        return (columns, names, untyped)
    }

    /// The external schema and table of a name of two parts, or three with the session's database first; nil, with the
    /// statement refused, for a name without its schema or with another database's.
    private mutating func externalTableName(_ name: (parts: [Int], end: Int)) -> (schema: String, table: String)? {
        let parts = name.parts
        guard parts.count >= 2 else {
            refuse(Rules.externalTableSchema, ["table": sharingName(parts[0]) ?? statement.text(parts[0])], at: parts[0])
            return nil
        }
        let names = parts.compactMap(sharingName)
        guard names.count == parts.count else {
            refuseSyntax(at: parts[0])
            return nil
        }
        if names.count == 3, names[0] != session.database {
            refuse(Rules.externalTableDatabase, ["name": names.joined(separator: ".")], at: parts[0])
            return nil
        }
        return (names[names.count - 2], names[names.count - 1])
    }

    private mutating func planCreateExternalTable(context: RedshiftStandInRewriteContext) {
        guard let name = statement.qualifiedName(at: 3), name.parts.count <= 3 else {
            refuseSyntax(at: 3)
            return
        }
        var index = name.end
        var columns: [Any?] = []
        var names: [(String, Int)] = []
        if statement.isPunctuation(index, "(") {
            guard let close = statement.closing(index) else {
                refuseSyntax(at: statement.count)
                return
            }
            guard let list = externalColumns(from: index, before: close, typed: true) else { return }
            columns = list.columns
            names = list.names
            index = close + 1
        }
        var partitionColumns: [Any?] = []
        var partitionNames: [(String, Int)] = []
        var partitionUntyped: Int?
        if statement.isWord(index, "PARTITIONED") {
            guard statement.isWord(index + 1, "BY") else {
                refuseSyntax(at: index + 1)
                return
            }
            guard statement.isPunctuation(index + 2, "("), let close = statement.closing(index + 2) else {
                refuseSyntax(at: index + 2)
                return
            }
            guard let list = externalColumns(from: index + 2, before: close, typed: false) else { return }
            partitionColumns = list.columns
            partitionNames = list.names
            partitionUntyped = list.untyped
            index = close + 1
        }
        var serde: String?
        var serdeParameters: [String: Any?] = [:]
        var isDelimited = false
        if statement.isWord(index, "ROW") {
            guard statement.isWord(index + 1, "FORMAT") else {
                refuseSyntax(at: index + 1)
                return
            }
            if statement.isWord(index + 2, "DELIMITED") {
                isDelimited = true
                index += 3
                while statement.isWord(index, "FIELDS") || statement.isWord(index, "LINES") {
                    let key = statement.isWord(index, "FIELDS") ? "field.delim" : "line.delim"
                    guard serdeParameters[key] == nil, statement.isWord(index + 1, "TERMINATED") else {
                        refuseSyntax(at: serdeParameters[key] == nil ? index + 1 : index)
                        return
                    }
                    guard statement.isWord(index + 2, "BY") else {
                        refuseSyntax(at: index + 2)
                        return
                    }
                    guard let delimiter = statement.stringValue(index + 3) else {
                        refuseSyntax(at: index + 3)
                        return
                    }
                    serdeParameters[key] = delimiter
                    index += 4
                }
            } else if statement.isWord(index + 2, "SERDE") {
                guard let name = statement.stringValue(index + 3) else {
                    refuseSyntax(at: index + 3)
                    return
                }
                serde = name
                index += 4
                if statement.isWord(index, "WITH") {
                    guard statement.isWord(index + 1, "SERDEPROPERTIES") else {
                        refuseSyntax(at: index + 1)
                        return
                    }
                    guard let properties = sharingProperties(at: index + 2) else { return }
                    serdeParameters = properties.pairs
                    index = properties.end
                }
            } else {
                refuseSyntax(at: index + 2)
                return
            }
        }
        guard statement.isWord(index, "STORED") else {
            refuseSyntax(at: index)
            return
        }
        guard statement.isWord(index + 1, "AS") else {
            refuseSyntax(at: index + 1)
            return
        }
        index += 2
        let formats: (input: String, output: String, serde: String)
        if statement.isWord(index, "INPUTFORMAT") {
            guard let input = statement.stringValue(index + 1) else {
                refuseSyntax(at: index + 1)
                return
            }
            guard statement.isWord(index + 2, "OUTPUTFORMAT") else {
                refuseSyntax(at: index + 2)
                return
            }
            guard let output = statement.stringValue(index + 3) else {
                refuseSyntax(at: index + 3)
                return
            }
            formats = (input, output, Rules.delimitedSerDe)
            index += 4
        } else if let known = Rules.externalFileFormats[statement.keyword(index)] {
            formats = known
            index += 1
        } else {
            refuseSyntax(at: index)
            return
        }
        guard statement.isWord(index, "LOCATION") else {
            refuseSyntax(at: index)
            return
        }
        guard let location = statement.stringValue(index + 1) else {
            refuseSyntax(at: index + 1)
            return
        }
        index += 2
        var parameters: [String: Any?] = [:]
        if statement.isWord(index, "TABLE") {
            guard statement.isWord(index + 1, "PROPERTIES") else {
                refuseSyntax(at: index + 1)
                return
            }
            guard let properties = sharingProperties(at: index + 2) else { return }
            parameters = properties.pairs
            index = properties.end
        }
        let isCreateAs = statement.isWord(index, "AS")
        if isCreateAs {
            // The query after AS is CREATE EXTERNAL TABLE AS's, which the stand-in refuses as a whole.
            if index + 1 >= statement.count {
                refuseSyntax(at: index + 1)
                return
            }
        } else if index < statement.count {
            refuseSyntax(at: index)
            return
        } else if columns.isEmpty {
            // Only CREATE EXTERNAL TABLE AS goes without columns.
            refuseSyntax(at: name.end)
            return
        } else if let untyped = partitionUntyped {
            // Only CREATE EXTERNAL TABLE AS's partition columns go without types.
            refuseSyntax(at: untyped + 1)
            return
        }
        if context.isInBlock {
            refuse(Rules.runAlone, ["command": "CREATE EXTERNAL TABLE"], at: 0)
            return
        }
        if isCreateAs {
            gap("CREATE EXTERNAL TABLE AS, which writes its rows to Amazon S3", rule: Rules.externalTableGap, at: 0)
            return
        }
        guard let (schema, table) = externalTableName(name) else { return }
        var seen: Set<String> = []
        for (column, at) in names + partitionNames {
            if Rules.externalPseudocolumns.contains(column) {
                refuse(Rules.externalTablePseudocolumn, ["column": column], at: at)
                return
            }
            if !seen.insert(column).inserted {
                refuse(Rules.externalTableColumn, ["column": column], at: at)
                return
            }
        }
        let definition: [String: Any?] = [
            "columns": columns, "partition_columns": partitionColumns, "location": location, "input_format": formats.input,
            "output_format": formats.output, "serialization_lib": serde ?? (isDelimited ? Rules.delimitedSerDe : formats.serde),
            "serde_parameters": serdeParameters, "parameters": parameters,
        ]
        runSharingBlock([Self.perform("create_external_table", [Self.value(schema), Self.value(table), Self.json(definition)])],
                        tag: "CREATE EXTERNAL TABLE", rule: Rules.externalTable)
    }

    /// Whether ALTER TABLE's clause at `index` is one only an external table takes (dg/r_ALTER_TABLE.html).
    private func isExternalTableClause(at index: Int) -> Bool {
        if statement.isWord(index, "SET") {
            return statement.isWord(index + 1, "LOCATION") || (statement.isWord(index + 1, "FILE") && statement.isWord(index + 2, "FORMAT"))
                || (statement.isWord(index + 1, "TABLE") && statement.isWord(index + 2, "PROPERTIES"))
        }
        if statement.isWord(index, "ADD") {
            return statement.isWord(statement.isWord(index + 1, "IF") ? index + 4 : index + 1, "PARTITION")
        }
        if statement.isWord(index, "DROP") { return statement.isWord(index + 1, "PARTITION") }
        return statement.isWord(index, "PARTITION")
    }

    private mutating func planAlterExternalTable(name: (parts: [Int], end: Int), context: RedshiftStandInRewriteContext) {
        var index = name.end
        var change: [String: Any?] = [:]
        if statement.isWord(index, "SET"), statement.isWord(index + 1, "LOCATION") {
            guard let location = statement.stringValue(index + 2) else {
                refuseSyntax(at: index + 2)
                return
            }
            change["location"] = location
            index += 3
        } else if statement.isWord(index, "SET"), statement.isWord(index + 1, "FILE") {
            let format = statement.keyword(index + 3)
            guard Rules.alterFileFormats.contains(format), let formats = Rules.externalFileFormats[format] else {
                refuseSyntax(at: index + 3)
                return
            }
            change["file_format"] = format
            change["input_format"] = formats.input
            change["output_format"] = formats.output
            change["serialization_lib"] = formats.serde
            index += 4
        } else if statement.isWord(index, "SET") {
            guard let properties = sharingProperties(at: index + 3) else { return }
            change["parameters"] = properties.pairs
            index = properties.end
        } else if statement.isWord(index, "ADD") {
            index += 1
            var ifNotExists = false
            if statement.isWord(index, "IF") {
                guard statement.isWord(index + 1, "NOT") else {
                    refuseSyntax(at: index + 1)
                    return
                }
                guard statement.isWord(index + 2, "EXISTS") else {
                    refuseSyntax(at: index + 2)
                    return
                }
                ifNotExists = true
                index += 3
            }
            var partitions: [Any?] = []
            repeat {
                if !partitions.isEmpty, statement.isPunctuation(index, ",") { index += 1 }
                guard statement.isWord(index, "PARTITION") else {
                    refuseSyntax(at: index)
                    return
                }
                guard let values = partitionValues(at: index + 1) else { return }
                guard statement.isWord(values.end, "LOCATION") else {
                    refuseSyntax(at: values.end)
                    return
                }
                guard let location = statement.stringValue(values.end + 1) else {
                    refuseSyntax(at: values.end + 1)
                    return
                }
                partitions.append(["values": values.values, "location": location] as [String: Any?])
                index = values.end + 2
            } while index < statement.count
            change["add_partitions"] = partitions
            change["if_not_exists"] = ifNotExists
        } else if statement.isWord(index, "DROP") {
            guard let values = partitionValues(at: index + 2) else { return }
            change["drop_partition"] = values.values
            index = values.end
        } else {
            guard let values = partitionValues(at: index + 1) else { return }
            guard statement.isWord(values.end, "SET") else {
                refuseSyntax(at: values.end)
                return
            }
            guard statement.isWord(values.end + 1, "LOCATION") else {
                refuseSyntax(at: values.end + 1)
                return
            }
            guard let location = statement.stringValue(values.end + 2) else {
                refuseSyntax(at: values.end + 2)
                return
            }
            change["partition"] = values.values
            change["partition_location"] = location
            index = values.end + 3
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        if context.isInBlock {
            refuse(Rules.runAlone, ["command": "ALTER EXTERNAL TABLE"], at: 0)
            return
        }
        guard let (schema, table) = externalTableName(name) else { return }
        runSharingBlock([Self.perform("alter_external_table", [Self.value(schema), Self.value(table), Self.json(change)])], tag: "ALTER TABLE",
                        rule: Rules.externalTableAlter)
    }

    /// DROP TABLE naming schema-qualified tables, in one step tagged DROP TABLE: the external tables among them go first
    /// (refused inside a transaction block), then the statement, rebuilt with each name folded as Redshift folds it, drops
    /// what it names as PostgreSQL drops tables. False, for run() to plan, when no name is schema-qualified, the statement
    /// isn't a list of names, or the block has failed already.
    private mutating func planDropTables(context: RedshiftStandInRewriteContext) -> Bool {
        guard !context.inFailedBlock else { return false }
        var index = 2
        var ifExists = false
        if statement.isWord(index, "IF"), statement.isWord(index + 1, "EXISTS") {
            ifExists = true
            index += 2
        }
        var end = statement.count
        var behavior = ""
        if statement.isWord(end - 1, "CASCADE") || statement.isWord(end - 1, "RESTRICT") {
            behavior = " " + statement.keyword(end - 1)
            end -= 1
        }
        var names: [String] = []
        var tables: [Any?] = []
        for piece in statement.commaSeparated(from: index, before: end) {
            guard let name = statement.qualifiedName(at: piece.lowerBound), name.end == piece.upperBound, name.parts.count <= 3,
                  let backend = backendName(name.parts) else { return false }
            names.append(backend)
            if name.parts.count >= 2, let schema = sharingName(name.parts[name.parts.count - 2]),
               let table = sharingName(name.parts[name.parts.count - 1]) {
                tables.append([schema, table] as [Any?])
            }
        }
        guard !tables.isEmpty else { return false }
        let drop = "DROP TABLE " + (ifExists ? "IF EXISTS " : "") + names.joined(separator: ", ") + behavior + ";"
        runSharingBlock([Self.perform("drop_external_tables", [Self.json(["tables": tables]), context.isInBlock ? "true" : "false"]), drop],
                        tag: "DROP TABLE", rule: Rules.externalTableDrop)
        return true
    }
}
