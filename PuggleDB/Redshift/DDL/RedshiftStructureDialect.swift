import Foundation
import PuggleDBKit

/// What Amazon Redshift adds to the shared structure area (`RelationalStructureDialect`): a table's edits planned by the
/// Kit (`RedshiftTablePlanner`: ALTER TABLE where Redshift can, one change to a statement, else a rebuild in one
/// transaction that keeps the rows, the layout, the keys, the owner, the comments, the grants and the views over the
/// table), with what the table's details don't say read from the server first, and shown in the review before anything
/// runs. A VARCHAR made longer runs outside a transaction; so does what `RelationalStatementIsolation` names.
///
/// Storage lists the table's distribution, sort key, encodings and backup, and changes the first three in place; a
/// materialized view's auto refresh is set there too. Redshift keeps no statistics objects (ANALYZE keeps its own), no
/// indexes and no triggers; procedures, functions and views start from templates in a console.
nonisolated extension RedshiftDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        try await RedshiftTablePlanner.plan(edits, for: table, dialect: self, session: session)
    }

    /// Statements that change a table run in one transaction; those Redshift won't run in one (`RelationalStatementIsolation`),
    /// and a plan that says so, each on its own.
    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        RelationalChange(dialectStatements: statements, mode: together ? .together : .eachOnItsOwn, database: database, dialect: self)
    }

    /// The catalog's facts about the table (`RedshiftTableLayout.Property` and the rest of its properties), and settings
    /// that change its distribution, sort key and encodings in place, or a materialized view's auto refresh.
    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        RedshiftStructureStorage(table: table, dialect: self).settings
    }

    var structureHasStatistics: Bool { false }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] { [] }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        throw RelationalStructureError("Redshift keeps no statistics objects: ANALYZE keeps a table’s statistics itself.")
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] { [] }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        RelationalStructureSettings()
    }

    /// Redshift has no triggers.
    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? { nil }

    var structureNewObjectKinds: Set<String> { [] }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        throw RelationalStructureError("Redshift has no sequences, synonyms or types of their own: an IDENTITY column numbers rows.")
    }

    /// Templates for a stored procedure in PL/pgSQL, a SQL function and a view, in a console on the database. Their
    /// parameters' defaults hold no angle brackets, which would end them.
    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        let prefix = schema.isEmpty ? "" : quoteIdentifier(schema) + "."
        switch kind {
        case "procedure":
            return """
                CREATE PROCEDURE \(prefix)<procedure_name, , close_orders>(<argument, , order_status> varchar(20))
                AS $$
                BEGIN
                    <statement, , UPDATE sales.orders SET status = 'closed' WHERE status = order_status>;
                END;
                $$ LANGUAGE plpgsql;
                """
        case "function":
            return """
                CREATE FUNCTION \(prefix)<function_name, , f_line_total>(<first_argument_type, , numeric(12,2)>, <second_argument_type, , integer>)
                RETURNS <return_type, , numeric(12,2)>
                IMMUTABLE
                AS $$
                    SELECT <expression, , $1 * $2>
                $$ LANGUAGE sql;
                """
        case "view":
            let source = table.map { qualifiedName($0) } ?? "<table, , sales.orders>"
            return """
                CREATE VIEW \(prefix)<view_name, , open_orders> AS
                SELECT <columns, , *>
                FROM \(source)
                WHERE <condition, , status = 'open'>;
                """
        default:
            return nil
        }
    }

    /// Scripts are written for the cluster's or workgroup's Redshift.
    var structureScriptTargets: [RelationalScriptTarget] { [] }

    /// Each table's details, read in turn, at most `diagramTableLimit` of them: on Serverless each read is billed.
    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        let objects = try await catalog.allObjects(in: database, session: session).filter { object in
            object.kind == .table && (schema.map { ScalarName.same(object.ref.schema, $0) } ?? true)
        }
        var details: [RelationalTableDetails] = []
        for object in objects.prefix(Self.diagramTableLimit) {
            try Task.checkCancellation()
            details.append(try await catalog.details(of: object.ref, session: session))
        }
        return RelationalDiagramData.from(details, database: database, schema: schema)
    }

    /// Diagrams read each table's details on their own, so they stop at this many tables.
    static let diagramTableLimit = 100
}

/// A Redshift table's Storage section: the catalog's facts (its properties), with those Redshift changes in place shown
/// as settings instead: a table's distribution, sort key, ENCODE AUTO and each column's encoding, and a materialized
/// view's distribution, sort key and auto refresh. Nothing is offered that the table's details don't say: a column
/// whose encoding isn't known gets no setting.
nonisolated struct RedshiftStructureStorage {
    let table: RelationalTableDetails
    let dialect: RedshiftDialect

    typealias Property = RedshiftTableLayout.Property

    /// The catalog's facts in the order they're listed, each in its group; any others follow, by title, under Storage.
    static let facts: [(title: String, group: String)] = [
        (RedshiftTableProperties.kind, "Storage"), (RedshiftTableProperties.origin, "Storage"), (Property.backup, "Storage"),
        (Property.distribution, "Layout"), (Property.sortKey, "Layout"),
        (Property.encoding, "Encodings"), (Property.columnEncodings, "Encodings"),
        (RedshiftTableProperties.refresh, "Materialized View"), (RedshiftTableProperties.autoRefresh, "Materialized View"),
        (RedshiftTableProperties.stale, "Materialized View"),
    ]

    static let help = [
        Property.backup: "No leaves the table out of snapshots on DC2 nodes; RA3 nodes and Serverless keep every table.",
        Property.distribution: "How the rows are spread across the slices. AUTO lets Redshift choose, and change it as the table grows.",
        Property.sortKey: "The order the rows are kept in on disk, which lets a query skip blocks. AUTO lets Redshift choose.",
        Property.encoding: "AUTO lets Redshift choose each column’s compression, and change it as the rows change.",
        RedshiftTableProperties.autoRefresh: "Redshift refreshes the view when its tables change, as it has time.",
    ]

    var settings: RelationalStructureSettings {
        let changes = self.changes
        let shown = Set(changes.map(\.property))
        let properties = table.properties
        let titles = Self.facts.map(\.title).filter { properties[$0] != nil } + properties.keys.filter { key in !Self.facts.contains { $0.title == key } }.sorted()
        let facts = titles.filter { !shown.contains($0) }.compactMap { title in
            properties[title].map { value in
                RelationalStructureFact(group: Self.facts.first { $0.title == title }?.group ?? "Storage", title: title, value: value, help: Self.help[title])
            }
        }
        return RelationalStructureSettings(storage: facts, settings: changes.map(\.setting))
    }

    /// A setting, and the property it shows in a fact's place.
    struct Change {
        var setting: RelationalStructureSetting
        var property: String
    }

    private var kind: RelationalObjectKind { table.object.kind }
    private var isTable: Bool { kind == .table || kind == .partitionedTable }
    private var isTemporary: Bool { table.properties[RedshiftTableProperties.kind] == RedshiftObjectKind.temporaryTable.displayName }
    private var columns: [RelationalColumnInfo] { table.columns.sorted { $0.position < $1.position } }

    /// The settings, with the properties they stand for. None for a view, an external table or a datashare's table, and
    /// none but auto refresh when the layout isn't known.
    var changes: [Change] {
        guard isTable || kind == .materializedView, table.properties[RedshiftTableProperties.origin] == nil else { return [] }
        let alter = RedshiftTableAlter(table.object.ref, kind: isTable ? .table : .materializedView, dialect: dialect)
        var changes: [Change] = []
        if let layout = RedshiftTablePlanner.layout(of: table) {
            changes.append(distribution(layout, alter: alter))
            changes.append(sortKey(layout, alter: alter))
            if isTable {
                changes += encodings(layout, alter: alter)
            }
        }
        if kind == .materializedView, let current = table.properties[RedshiftTableProperties.autoRefresh] {
            let id = current.lowercased() == "yes" ? "yes" : "no"
            changes.append(Change(setting: RelationalStructureSetting(
                id: "auto-refresh", place: .storage, group: "Materialized View", title: RedshiftTableProperties.autoRefresh,
                help: Self.help[RedshiftTableProperties.autoRefresh], current: id,
                choices: [.init(id: "yes", title: "Yes", statements: [alter.autoRefresh(true)]), .init(id: "no", title: "No", statements: [alter.autoRefresh(false)])]),
                property: RedshiftTableProperties.autoRefresh))
        }
        return changes
    }

    /// The table's definition, when its details hold SHOW TABLE's CREATE TABLE.
    private var definition: RedshiftTableDefinition? { table.definition.flatMap { RedshiftTableDefinition($0) } }

    /// AUTO, EVEN, ALL or a column's KEY: those Redshift takes in place, and the one it has, or “Not known” when neither
    /// the catalog nor the definition says.
    private func distribution(_ layout: RedshiftTableLayout, alter: RedshiftTableAlter) -> Change {
        let shown = table.properties[Property.distribution]
        let isKnown = shown != nil || definition.map { $0.distributionStyle != nil || $0.distributionKey != nil } ?? false
        let current = isKnown ? Self.id(of: layout.distribution) : "unknown"
        var choices: [RelationalStructureSetting.Choice] = isKnown ? [] : [.init(id: current, title: "Not known")]
        let styles: [(String, RedshiftDistribution)] = [("AUTO", .auto), ("EVEN", .even), ("ALL", .all)] + columns.map { ("KEY (\($0.name))", .key($0.name)) }
        for (title, distribution) in styles {
            let isCurrent = isKnown && distribution == layout.distribution
            guard isCurrent || layout.problem(distributingBy: distribution, columns: columns, isTemporary: isTemporary) == nil else { continue }
            let named = isCurrent && distribution == .auto ? Self.shownAuto(shown) ?? title : title
            choices.append(.init(id: Self.id(of: distribution), title: named, statements: isCurrent ? [] : [alter.distribution(distribution)]))
        }
        if !choices.contains(where: { $0.id == current }) {
            choices.append(.init(id: current, title: shown ?? layout.distribution.style))
        }
        return Change(setting: RelationalStructureSetting(
            id: "distribution", place: .storage, group: "Layout", title: Property.distribution, help: Self.help[Property.distribution],
            current: current, choices: choices,
            note: "Redshift moves the rows while the table stays readable. A style other than AUTO stops Redshift choosing it."), property: Property.distribution)
    }

    /// AUTO, NONE or one column's compound key: those Redshift takes in place, and the one it has, or “Not known” when
    /// neither the catalog nor the definition says (SHOW TABLE never writes SORTKEY AUTO).
    private func sortKey(_ layout: RedshiftTableLayout, alter: RedshiftTableAlter) -> Change {
        let shown = table.properties[Property.sortKey]
        let isKnown = shown != nil || definition?.sortKey != nil
        let current = isKnown ? Self.id(of: layout.sortKey) : "unknown"
        var choices: [RelationalStructureSetting.Choice] = isKnown ? [] : [.init(id: current, title: "Not known")]
        let keys: [(String, RedshiftSortKey)] = [("AUTO", .auto), ("NONE", RedshiftSortKey.none)] + columns.map { ("COMPOUND (\($0.name))", .compound([$0.name])) }
        for (title, key) in keys {
            let isCurrent = isKnown && key == layout.sortKey
            guard isCurrent || layout.problem(sortingBy: key, columns: columns, isTemporary: isTemporary) == nil, let statement = alter.sortKey(key) else { continue }
            let named = isCurrent && key == .auto ? Self.shownAuto(shown) ?? title : title
            choices.append(.init(id: Self.id(of: key), title: named, statements: isCurrent ? [] : [statement]))
        }
        if !choices.contains(where: { $0.id == current }) {
            let title = switch layout.sortKey {
            case .compound(let keys): "COMPOUND (" + keys.joined(separator: ", ") + ")"
            case .interleaved(let keys): "INTERLEAVED (" + keys.joined(separator: ", ") + ")"
            case .auto: "AUTO"
            case .none: "NONE"
            }
            choices.append(.init(id: current, title: title))
        }
        return Change(setting: RelationalStructureSetting(
            id: "sort-key", place: .storage, group: "Layout", title: Property.sortKey, help: Self.help[Property.sortKey], current: current,
            choices: choices,
            note: "Redshift sorts the rows again while the table stays readable, which can change the encodings of the key’s columns. "
                + "A key of several columns is made in a console with ALTER TABLE … ALTER COMPOUND SORTKEY."), property: Property.sortKey)
    }

    /// ENCODE AUTO, when it's off or not known, and each column's encoding when the details give it: none under an
    /// interleaved sort key, which keeps encodings from changing in place.
    private func encodings(_ layout: RedshiftTableLayout, alter: RedshiftTableAlter) -> [Change] {
        var changes: [Change] = []
        let knowsEncodeAuto = RedshiftTablePlanner.knowsEncodeAuto(table)
        if !knowsEncodeAuto || !layout.encodesAutomatically {
            let current = knowsEncodeAuto ? "columns" : "unknown"
            changes.append(Change(setting: RelationalStructureSetting(
                id: "encode-auto", place: .storage, group: "Encodings", title: Property.encoding,
                help: knowsEncodeAuto ? Self.help[Property.encoding] : "Redshift says whether a table has ENCODE AUTO only to a superuser, and only for a table with rows.",
                current: current, choices: [.init(id: current, title: knowsEncodeAuto ? "By column" : "Not known"),
                                            .init(id: "auto", title: "AUTO", statements: [alter.encodeAutomatically()])],
                note: "Redshift chooses each column’s encoding from now on, and may change them as the rows change."), property: Property.encoding))
        }
        if case .interleaved = layout.sortKey { return changes }
        for column in columns {
            guard let current = layout.encoding(of: column.name) else { continue }
            var encodings = RedshiftEncoding.choices(for: column.type.name)
            if !encodings.contains(current) { encodings.append(current) }
            let choices: [RelationalStructureSetting.Choice] = encodings.compactMap { encoding in
                if encoding == current { return .init(id: encoding.keyword, title: encoding.keyword) }
                guard layout.problem(encoding: column.name, as: encoding, columns: columns) == nil, let statement = alter.encoding(column.name, encoding) else { return nil }
                return .init(id: encoding.keyword, title: encoding.keyword, statements: [statement])
            }
            changes.append(Change(setting: RelationalStructureSetting(
                id: "encoding:" + column.name, place: .storage, group: "Encodings", title: column.name, current: current.keyword, choices: choices,
                note: "The table stays readable while Redshift compresses the column again. Choosing a column’s encoding turns ENCODE AUTO off."),
                property: Property.columnEncodings))
        }
        return changes
    }

    /// “AUTO(KEY(customer_id))”, as the catalog shows what Redshift chose; nil for anything else.
    static func shownAuto(_ shown: String?) -> String? {
        guard let shown, shown.uppercased().hasPrefix("AUTO(") else { return nil }
        return shown
    }

    /// A distribution's choice ID.
    static func id(of distribution: RedshiftDistribution) -> String {
        switch distribution {
        case .auto: "auto"
        case .even: "even"
        case .all: "all"
        case .key(let column): "key:" + column
        }
    }

    /// A sort key's choice ID.
    static func id(of key: RedshiftSortKey) -> String {
        switch key {
        case .auto: "auto"
        case .none: "none"
        case .compound(let columns): "compound:" + columns.joined(separator: ",")
        case .interleaved(let columns): "interleaved:" + columns.joined(separator: ",")
        }
    }
}
