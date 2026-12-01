import Foundation
import PuggleDBKit

/// The structure area’s view of a connected kind: its structure dialect when it has one (`RelationalStructureDialect`),
/// else what the shared dialect alone can do (its own DDL writers, its catalog read table by table, no statistics or
/// settings to change). Made from a connection while it’s connected; read the session from the connection each time.
struct RelationalStructureKind {
    let dialect: any RelationalDialect
    /// The kind’s own structure support, when it has some.
    let structure: (any RelationalStructureDialect)?

    /// Nil when the connection isn’t connected.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.init(dialect: dialect)
    }

    init(dialect: any RelationalDialect) {
        self.dialect = dialect
        structure = dialect as? any RelationalStructureDialect
    }

    /// Script As, Show DDL and dependencies, when the kind scripts objects.
    var scripting: (any RelationalScripting)? { dialect as? any RelationalScripting }

    var capabilities: RelationalCapabilities { dialect.capabilities }

    // MARK: Changes

    /// The statements that make a table’s edits.
    func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalChangePlan {
        if let structure { return try await structure.structurePlan(edits, for: table, session: session) }
        return dialect.plan(edits, for: table)
    }

    /// The statements that make a table’s edits from its details alone, at once: what a form shows while it’s filled
    /// in (a session’s plan may add what the details don’t say).
    func quickPlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        dialect.plan(edits, for: table)
    }

    /// The change that runs statements the kind’s way.
    func change(_ statements: [String], together: Bool = true, database: String) -> RelationalChange {
        if let structure { return structure.structureChange(statements, together: together, database: database) }
        return RelationalChange(statements: statements.map(Self.withoutClosingSemicolon).filter { !$0.isEmpty },
                                mode: together ? .together : .eachOnItsOwn, database: database, dialect: dialect)
    }

    /// The change a plan runs as.
    func change(for plan: RelationalChangePlan, database: String) -> RelationalChange {
        change(plan.statements, together: plan.runsInTransaction, database: database)
    }

    /// A statement without the white space and semicolons it ends with.
    static func withoutClosingSemicolon(_ statement: String) -> String {
        var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    // MARK: Storage and options

    /// What the Storage and Options sections show: the kind’s facts and settings, or the details’ own facts.
    func settings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        if let structure { return try await structure.structureSettings(of: table, session: session) }
        let facts = table.properties.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { RelationalStructureFact(group: "Storage", title: $0.key, value: $0.value) }
        return RelationalStructureSettings(storage: facts)
    }

    /// An index’s facts and settings for its Properties sheet.
    func indexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        if let structure { return try await structure.structureIndexSettings(index, of: table, session: session) }
        return RelationalStructureSettings()
    }

    // MARK: Statistics

    var hasStatistics: Bool { structure?.structureHasStatistics ?? false }

    func statistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] {
        guard let structure, structure.structureHasStatistics else { return [] }
        return try await structure.structureStatistics(of: table, session: session)
    }

    func statistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        guard let structure else { throw RelationalStructureError("This kind of database doesn’t keep statistics PuggleDB can show.") }
        return try await structure.structureStatistic(name, of: table, session: session)
    }

    func statisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] {
        structure?.structureStatisticsStatements(action, on: table) ?? []
    }

    // MARK: Triggers and new objects

    func triggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? {
        structure?.structureTriggerStatements(trigger, of: table, enable: enable)
    }

    /// Whether New Object ▸ can make a kind (`RelationalWindowController.newObjectKinds`’ IDs).
    func makes(_ kind: String) -> Bool {
        switch kind {
        case "index", "schema": true
        case "procedure", "function", "trigger": structure?.structureTemplate(kind, schema: "dbo", table: nil) != nil
        default: structure?.structureNewObjectKinds.contains(kind) ?? false
        }
    }

    func newObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        guard let structure else { throw RelationalStructureError("This kind of database can’t make that kind of object here.") }
        return try structure.structureNewObjectStatements(draft)
    }

    func template(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        structure?.structureTemplate(kind, schema: schema, table: table)
    }

    var scriptTargets: [RelationalScriptTarget] { structure?.structureScriptTargets ?? [] }

    // MARK: Diagrams

    /// A database’s (or schema’s) diagram: the kind’s own reader, else each table’s details read in turn (at most
    /// `RelationalStructureKind.diagramTableLimit` of them).
    func diagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        if let structure { return try await structure.structureDiagram(database: database, schema: schema, session: session) }
        let objects = try await dialect.catalog.allObjects(in: database, session: session).filter { object in
            (object.kind == .table || object.kind == .partitionedTable) && !object.traits.contains(.system)
                && (schema == nil || object.ref.schema.caseInsensitiveCompare(schema ?? "") == .orderedSame)
        }
        var details: [RelationalTableDetails] = []
        for object in objects.prefix(Self.diagramTableLimit) {
            try Task.checkCancellation()
            details.append(try await dialect.catalog.details(of: object.ref, session: session))
        }
        return RelationalDiagramData.from(details, database: database, schema: schema)
    }

    /// The most tables a diagram reads one by one, for a kind without a diagram reader of its own.
    static let diagramTableLimit = 200
}

/// Why the structure area can’t do something, in a sentence.
nonisolated struct RelationalStructureError: LocalizedError, Hashable, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
