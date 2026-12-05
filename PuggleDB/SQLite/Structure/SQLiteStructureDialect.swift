import Foundation
import PuggleDBKit

/// What SQLite adds to the shared structure area (`RelationalStructureDialect`): a table's edits planned by the Kit
/// (`SQLiteDialect.plan(_:for:session:)`: ALTER TABLE where SQLite can, else the rebuild SQLite documents, as one script
/// with its own PRAGMAs, BEGIN and COMMIT, shown in the review before it runs), changes run on a connection of their own
/// so a rebuild's PRAGMAs never stay with a pooled one, a table's storage facts (how its rows are kept, STRICT, its next
/// AUTOINCREMENT number), an index's facts, templates for triggers and views, and diagrams.
///
/// SQLite keeps no statistics objects (ANALYZE's are Table ▸ Analyze Table…'s), can't turn a trigger off, and has no
/// sequences, synonyms or types.
nonisolated extension SQLiteDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        try await plan(edits, for: table, session: session)
    }

    /// On a connection of its own: statements that change rows together run in one transaction, and anything holding its
    /// own transaction (a rebuild's script) runs as it is, never inside another.
    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        let trimmed = statements.map(Self.withoutClosingSemicolons).filter { !$0.isEmpty }
        let isScript = trimmed.contains { self.statements(in: $0).count > 1 }
        var change = RelationalChange(statements: trimmed, mode: together && !isScript ? .together : .eachOnItsOwn, database: database)
        change.usesOwnConnection = true
        return change
    }

    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        guard table.viewDefinition == nil else { return RelationalStructureSettings() }
        let ref = table.object.ref
        let row = try await session.query("SELECT ncol, wr, strict FROM pragma_table_list WHERE schema = ?1 AND name = ?2",
                                          parameters: [RelationalParameter(value: ref.database), RelationalParameter(value: ref.name)], in: ref.database).rows.first
        guard let row else { return RelationalStructureSettings() }
        func flag(_ index: Int) -> Bool { index < row.count && row[index] == "1" }
        var storage: [RelationalStructureFact] = []
        if flag(1) {
            storage.append(RelationalStructureFact(group: "Storage", title: "Rows kept by", value: "Their primary key (WITHOUT ROWID)",
                                                   help: "The table is stored in its primary key’s order, with no rowid."))
        } else {
            let alias = table.rowIDName == nil ? table.rowIdentity.first : nil
            storage.append(RelationalStructureFact(group: "Storage", title: "Rows kept by", value: alias.map { "rowid, as \($0) (its INTEGER PRIMARY KEY)" } ?? "rowid",
                                                   help: "Each row has a 64-bit number SQLite keeps it by."))
        }
        storage.append(RelationalStructureFact(group: "Storage", title: "Types", value: flag(2) ? "STRICT: each value must be its column’s type"
                                                   : "Flexible: a column’s type is the affinity its values lean to"))
        if let columns = row.first ?? nil { storage.append(RelationalStructureFact(group: "Storage", title: "Columns", value: columns)) }
        let sequence = try? await session.query("SELECT seq FROM " + quoteIdentifier(ref.database) + ".sqlite_sequence WHERE name = ?1",
                                                parameters: [RelationalParameter(value: ref.name)], in: ref.database).rows.first?.first ?? nil
        if let sequence, let last = Int64(sequence) {
            storage.append(RelationalStructureFact(group: "Storage", title: "Next AUTOINCREMENT number", value: String(last + 1),
                                                   help: "AUTOINCREMENT never gives a number again, even after its row is deleted."))
        }
        return RelationalStructureSettings(storage: storage)
    }

    var structureHasStatistics: Bool { false }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] { [] }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        throw RelationalStructureError("SQLite keeps no statistics objects. Its statistics are made with Table ▸ Analyze Table….")
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] { [] }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        let ref = table.object.ref
        let row = try await session.query("SELECT origin, partial FROM pragma_index_list(?1, ?2) WHERE name = ?3",
                                          parameters: [RelationalParameter(value: ref.name), RelationalParameter(value: ref.database),
                                                       RelationalParameter(value: index.name)], in: ref.database).rows.first
        guard let row, row.count > 1 else { return RelationalStructureSettings() }
        let origin = switch row[0] {
        case "u": "A UNIQUE constraint (SQLite made it)"
        case "pk": "The PRIMARY KEY (SQLite made it)"
        default: "CREATE INDEX"
        }
        return RelationalStructureSettings(storage: [
            RelationalStructureFact(group: "Index", title: "Made by", value: origin),
            RelationalStructureFact(group: "Index", title: "Partial", value: row[1] == "1" ? "Yes: it holds only the rows its WHERE takes" : "No"),
        ])
    }

    /// SQLite can't turn a trigger off: drop it, or make its body do nothing.
    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? { nil }

    var structureNewObjectKinds: Set<String> { [] }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        throw RelationalStructureError("SQLite has no sequences, synonyms or types of its own: an INTEGER PRIMARY KEY numbers a table’s rows, and a view gives a table another name.")
    }

    /// Templates for a trigger (on the table, when there's one) and a view, in a console; SQLite has no procedures or
    /// functions.
    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        let database = table.map { quoteIdentifier($0.database) + "." } ?? ""
        switch kind {
        case "trigger":
            let on = table.map { quoteIdentifier($0.name) } ?? "<table_name, , orders>"
            return """
                CREATE TRIGGER \(database)<trigger_name, , orders_touch>
                AFTER <event, , UPDATE> ON \(on)
                FOR EACH ROW
                BEGIN
                    <statement, , SELECT 1>;
                END;
                """
        case "view":
            return """
                CREATE VIEW \(database)<view_name, , open_orders> AS
                SELECT <columns, , *>
                FROM <table_name, , orders>
                WHERE <condition, , 1 = 1>;
                """
        default:
            return nil
        }
    }

    /// Scripts are written for the SQLite PuggleDB includes.
    var structureScriptTargets: [RelationalScriptTarget] { [] }

    /// Each table's details, read in turn: SQLite reads its catalog from the file at once.
    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        let objects = try await catalog.allObjects(in: database, session: session).filter { object in
            object.kind == .table && object.traits.isDisjoint(with: [.system, .virtual, .shadow])
        }
        var details: [RelationalTableDetails] = []
        for object in objects.prefix(Self.diagramTableLimit) {
            try Task.checkCancellation()
            details.append(try await catalog.details(of: object.ref, session: session))
        }
        return RelationalDiagramData.from(details, database: database, schema: schema)
    }
}

extension RelationalStructureFormWords {
    /// SQLite's: a generated column, VIRTUAL or STORED, has a type of its own; a NOT NULL column needs a default for the
    /// rows already there; nothing is added unchecked (a rebuild copies every row into the new table); a foreign key can
    /// set its columns to their defaults; and the numbered column is the INTEGER PRIMARY KEY AUTOINCREMENT.
    static let sqlite = RelationalStructureFormWords(
        type: "TEXT", defaultValue: "A value or an expression, such as 0, 'new' or CURRENT_TIMESTAMP", computed: "Generated from an expression",
        stored: "Store its values (STORED rather than VIRTUAL)", expressionMissing: "Enter the expression the column is generated from.",
        computedColumn: "generated", storedColumn: "generated, stored", numberedColumn: "AUTOINCREMENT", computedColumnsHaveTypes: true, needsDefault: true,
        uncheckedKinds: [], unchecked: "", uncheckedKey: "", setsDefaults: true)
}

nonisolated extension SQLiteDialect {
    /// The most tables a diagram draws, as the shared area's own reader does.
    static let diagramTableLimit = 200

    /// A statement without the white space and semicolons it ends with.
    static func withoutClosingSemicolons(_ statement: String) -> String {
        var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Whether a table's CREATE statement, as SQLite keeps it, ends with WITHOUT ROWID or STRICT: what's written after its
    /// list of columns.
    static func tableOptions(of definition: String?) -> (withoutRowID: Bool, isStrict: Bool) {
        guard let definition, let close = definition.lastIndex(of: ")") else { return (false, false) }
        let tail = definition[definition.index(after: close)...].uppercased()
        return (tail.contains("WITHOUT ROWID"), tail.contains("STRICT"))
    }
}
