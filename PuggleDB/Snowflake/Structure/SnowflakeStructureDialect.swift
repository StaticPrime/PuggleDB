import Foundation
import PuggleDBKit

/// What Snowflake adds to the shared structure area (`RelationalStructureDialect`): a table's edits planned by the Kit
/// (`SnowflakeDialect.plan(_:for:)`: ALTER TABLE where Snowflake can, else a rebuild that copies the rows into a new table
/// and swaps it in, saying what that loses), shown in the review before anything runs; each DDL statement commits on its
/// own, so a change's statements run one at a time. A table's facts are what SHOW TABLES says (its kind, clustering key,
/// Time Travel retention, change tracking).
///
/// Snowflake keeps no statistics objects or triggers, and indexes only on hybrid tables; procedures and functions start
/// from templates in a console, and sequences from a console's template too.
nonisolated extension SnowflakeDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        plan(edits, for: table)
    }

    /// Statements that change rows together run in one transaction; DDL commits on its own, so the dialect runs it
    /// statement by statement.
    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        RelationalChange(dialectStatements: statements, mode: together ? .together : .eachOnItsOwn, database: database, dialect: self)
    }

    /// The table's kind and what SHOW TABLES says about it, read with the table's details (no warehouse needed).
    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        let order = ["Kind", "Clustering Key", "Data Retention (Days)", "Change Tracking", "Target Lag", "Refresh Mode", "Warehouse", "Secure"]
        let facts = order.compactMap { title in
            table.properties[title].map { RelationalStructureFact(group: "Table", title: title, value: $0) }
        }
        return RelationalStructureSettings(storage: facts)
    }

    var structureHasStatistics: Bool { false }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] { [] }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        throw RelationalStructureError("Snowflake keeps no statistics objects: it keeps each micro-partition’s own.")
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] { [] }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        RelationalStructureSettings()
    }

    /// Snowflake has no triggers.
    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? { nil }

    var structureNewObjectKinds: Set<String> { [] }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        throw RelationalStructureError("Snowflake has no synonyms or types of its own. Start a sequence from a console’s template (Create Sequence).")
    }

    /// Templates for a procedure and a function in Snowflake Scripting and SQL, in a console on the database.
    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        let prefix = schema.isEmpty ? "" : quoteIdentifier(schema) + "."
        switch kind {
        case "procedure":
            return """
                CREATE PROCEDURE \(prefix)<procedure_name, , ARCHIVE_ORDERS>(<argument, , DAYS> NUMBER)
                RETURNS VARCHAR
                LANGUAGE SQL
                AS
                $$
                BEGIN
                    <statement, , DELETE FROM ORDERS WHERE CREATED_AT < DATEADD(DAY, -:DAYS, CURRENT_TIMESTAMP())>;
                    RETURN 'Done';
                END;
                $$;
                """
        case "function":
            return """
                CREATE FUNCTION \(prefix)<function_name, , LINE_TOTAL>(<argument, , PRICE> NUMBER, QUANTITY NUMBER)
                RETURNS NUMBER
                AS
                $$
                    <expression, , PRICE * QUANTITY>
                $$;
                """
        default:
            return nil
        }
    }

    /// Scripts are written for the account's Snowflake.
    var structureScriptTargets: [RelationalScriptTarget] { [] }

    /// Each table's details, read in turn with SHOW and DESCRIBE (no warehouse), at most `diagramTableLimit` of them.
    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        let objects = try await catalog.allObjects(in: database, session: session).filter { object in
            object.kind == .table && (schema.map { object.ref.schema == $0 } ?? true)
        }
        var details: [RelationalTableDetails] = []
        for object in objects.prefix(Self.diagramTableLimit) {
            try Task.checkCancellation()
            details.append(try await catalog.details(of: object.ref, session: session))
        }
        return RelationalDiagramData.from(details, database: database, schema: schema)
    }

    /// Diagrams read each table with several SHOWs, so they stop at this many tables.
    static let diagramTableLimit = 100
}

extension RelationalStructureFormWords {
    /// Snowflake's: a NOT NULL column needs a default for the rows already there, AUTOINCREMENT numbers rows, and keys are
    /// kept but not enforced (a hybrid table's are), so nothing is added unchecked.
    static let snowflake = RelationalStructureFormWords(
        type: "VARCHAR", defaultValue: "A value or an expression, such as 0, 'new' or CURRENT_TIMESTAMP()", computed: "Computed from an expression",
        stored: "Store its values", expressionMissing: "Enter the expression the column is computed from.", computedColumn: "computed",
        storedColumn: "computed, stored", numberedColumn: "AUTOINCREMENT", computedColumnsHaveTypes: true, needsDefault: true, uncheckedKinds: [],
        unchecked: "", uncheckedKey: "", setsDefaults: false)
}

/// Snowflake's tables have no triggers, and indexes only when they're hybrid tables, which the explorer doesn't list, so
/// the Drop and Truncate reviews and the Dump sheet don't speak of either. A dropped table comes back with UNDROP TABLE
/// while Time Travel keeps it (its data retention period, a day unless set otherwise), except a hybrid table
/// (docs.snowflake.com/en/sql-reference/sql/undrop-table).
nonisolated extension SnowflakeDialect: RelationalSheetFacts {
    var tablesHaveIndexesAndTriggers: Bool { false }

    var dumpedTablesNote: String { "Their keys come with them." }

    func tableDropUndoSentence(tables: Int) -> String {
        tables == 1 ? "Snowflake can bring it back with UNDROP TABLE while Time Travel keeps it, unless it’s a hybrid table."
            : "Snowflake can bring them back with UNDROP TABLE while Time Travel keeps them, except hybrid tables."
    }
}
