import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server catalog suites; add to it rather than writing another.

/// A scripted SQL Server for catalog tests: it answers the catalog’s feature probe with `features`, and every other
/// batch with the first rule whose marker the SQL contains (in the rule’s database, when it names one). Anything else
/// gets an error message, as a server refusing it would, so a test sees which query it forgot.
enum CatalogFake {
    /// One answer: the events for SQL that contains `marker`, optionally only in `database`.
    struct Rule: Sendable {
        var marker: String
        var database: String?
        var events: @Sendable (_ sql: String, _ parameters: [RelationalParameter], _ database: String) throws -> [RelationalEvent]

        init(_ marker: String, in database: String? = nil, _ events: [RelationalEvent]) {
            self.marker = marker
            self.database = database
            self.events = { _, _, _ in events }
        }

        init(_ marker: String, in database: String? = nil, respond: @escaping @Sendable (_ sql: String, _ parameters: [RelationalParameter], _ database: String) throws
             -> [RelationalEvent]) {
            self.marker = marker
            self.database = database
            events = respond
        }
    }

    /// A session that answers the probe and then `rules`.
    static func session(features: SQLServerCatalogFeatures = .sql2022, defaultDatabase: String = "shop", rules: [Rule]) -> ScriptedRelationalSession {
        ScriptedRelationalSession(defaultDatabase: defaultDatabase) { sql, parameters, database in
            if sql == SQLServerCatalogFeatures.probeSQL { return probe(features) }
            for rule in rules where sql.contains(rule.marker) && (rule.database == nil || rule.database == database) {
                return try rule.events(sql, parameters, database)
            }
            return [.message(Scripted.error("Not scripted: \(sql.prefix(160))"))]
        }
    }

    /// The probe’s answer for a feature set.
    static func probe(_ features: SQLServerCatalogFeatures) -> [RelationalEvent] {
        func flag(_ value: Bool) -> String { value ? "1" : "0" }
        let values: [(String, String?)] = [
            ("ledger", flag(features.ledger)), ("vector_columns", flag(features.vectorColumns)), ("edge_constraints", flag(features.edgeConstraints)),
            ("sequential_key", flag(features.sequentialKey)), ("stats_auto_drop", flag(features.statsAutoDrop)), ("inlineable", flag(features.inlineable)),
            ("external_languages", flag(features.externalLanguages)), ("external_libraries", flag(features.externalLibraries)),
            ("external_models", flag(features.externalModels)), ("json_indexes", flag(features.jsonIndexes)), ("vector_indexes", flag(features.vectorIndexes)),
            ("database_event_sessions", flag(features.databaseEventSessions)), ("stats_histogram", flag(features.statsHistogram)),
            ("database_ledger", flag(features.databaseLedger)), ("ordered_columnstore", flag(features.orderedColumnstore)),
            ("engine_edition", features.engineEdition.map { String($0.rawValue) }), ("major_version", features.majorVersion.map(String.init)),
            ("hadr_enabled", flag(features.isHadrEnabled)),
        ]
        return Scripted.resultSet(values.map(\.0), [values.map(\.1)])
    }

    /// A result set from named columns and rows of text (nil for NULL).
    static func rows(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows)
    }

    /// A result set from rows given as dictionaries, its columns the union of their keys in first-seen order.
    static func table(_ rows: [[String: String?]], columns explicit: [String] = []) -> [RelationalEvent] {
        var columns = explicit
        for row in rows {
            for key in row.keys.sorted() where !columns.contains(key) { columns.append(key) }
        }
        return Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] ?? nil } })
    }

    /// An empty result set with these columns.
    static func empty(_ columns: [String] = ["name"]) -> [RelationalEvent] {
        Scripted.resultSet(columns, [])
    }
}

extension SQLServerCatalogFeatures {
    /// SQL Server 2017’s catalog.
    static let sql2017 = SQLServerCatalogFeatures(externalLibraries: true, statsHistogram: true, engineEdition: .enterprise, majorVersion: 14)

    /// SQL Server 2022’s catalog: ledger, edge constraints and the 2019 additions.
    static let sql2022 = SQLServerCatalogFeatures(ledger: true, edgeConstraints: true, sequentialKey: true, statsAutoDrop: true, inlineable: true,
                                                  externalLanguages: true, externalLibraries: true, statsHistogram: true, databaseLedger: true,
                                                  orderedColumnstore: true, engineEdition: .enterprise, majorVersion: 16)

    /// SQL Server 2025’s catalog: vectors, JSON and vector indexes and external models too.
    static let sql2025 = SQLServerCatalogFeatures(ledger: true, vectorColumns: true, edgeConstraints: true, sequentialKey: true, statsAutoDrop: true,
                                                  inlineable: true, externalLanguages: true, externalLibraries: true, externalModels: true, jsonIndexes: true,
                                                  vectorIndexes: true, statsHistogram: true, databaseLedger: true, orderedColumnstore: true,
                                                  engineEdition: .enterprise, majorVersion: 17)

    /// Azure SQL Database’s catalog.
    static let azure = SQLServerCatalogFeatures(ledger: true, vectorColumns: true, edgeConstraints: true, sequentialKey: true, statsAutoDrop: true,
                                                inlineable: true, externalModels: true, jsonIndexes: true, vectorIndexes: true, databaseEventSessions: true,
                                                statsHistogram: true, databaseLedger: true, orderedColumnstore: true, engineEdition: .sqlDatabase)

    /// The same features with availability groups enabled.
    var withHadr: SQLServerCatalogFeatures {
        var copy = self
        copy.isHadrEnabled = true
        return copy
    }
}

extension SQLServerServerInfo {
    /// SQL Server 2022 Developer Edition on Linux.
    static let sql2022 = SQLServerServerInfo(serverName: "PUG", productVersion: "16.0.4135.4", majorVersion: 16, productLevel: "RTM",
                                             edition: "Developer Edition (64-bit)", engineEdition: .enterprise, login: "sa", hostPlatform: "Linux")

    /// SQL Server 2017 Standard Edition on Windows.
    static let sql2017Windows = SQLServerServerInfo(serverName: "PUG", productVersion: "14.0.3465.1", majorVersion: 14, productLevel: "RTM",
                                                    edition: "Standard Edition (64-bit)", engineEdition: .standard, login: "sa", hostPlatform: "Windows")

    /// SQL Server Express, which has no SQL Server Agent.
    static let express = SQLServerServerInfo(serverName: "PUG", productVersion: "16.0.1000.6", majorVersion: 16, edition: "Express Edition (64-bit)",
                                             engineEdition: .express, hostPlatform: "Windows")

    /// Azure SQL Database.
    static let azure = SQLServerServerInfo(serverName: "pug", productVersion: "12.0.2000.8", majorVersion: 12, edition: "SQL Azure",
                                           engineEdition: .sqlDatabase, login: "pug", defaultDatabase: "shop")

    /// Azure SQL Managed Instance.
    static let managedInstance = SQLServerServerInfo(serverName: "pug", productVersion: "12.0.2000.8", majorVersion: 12, edition: "SQL Azure",
                                                     engineEdition: .managedInstance, hostPlatform: "Linux")
}

extension RelationalExplorerNode {
    /// A child by its kind (and title, when several share one), for walking a scripted tree.
    func child(_ kind: SQLServerExplorerKind, in children: [RelationalExplorerNode], title: String? = nil) -> RelationalExplorerNode? {
        children.first { $0.kind == kind.rawValue && (title == nil || $0.title == title) }
    }
}

/// The columns of `SQLServerCatalogSQL.objects`, for scripted object lists; each row names what it sets.
enum CatalogRows {
    static let objectColumns = ["object_id", "schema_name", "name", "type", "create_date", "modify_date", "owner", "is_ms_shipped", "is_tools_object",
                                "is_memory_optimized", "durability_desc", "temporal_type", "is_external", "is_node", "is_edge", "is_filetable", "ledger_type",
                                "is_dropped_ledger_table", "ledger_view_type", "is_dropped_ledger_view", "history_schema", "history_name",
                                "history_parent_schema", "history_parent_name", "is_encrypted", "is_partitioned", "base_object_name", "sequence_type",
                                "row_count", "total_size", "comment"]

    /// An object row: `name` in `schema`, with `type` (U, V, SN, SO, ET) and the given columns set.
    static func object(_ id: Int, _ schema: String, _ name: String, type: String = "U", _ values: [String: String?] = [:]) -> [String?] {
        var row: [String: String?] = ["object_id": String(id), "schema_name": schema, "name": name, "type": type, "owner": "dbo", "is_ms_shipped": "0",
                                      "is_tools_object": "0", "create_date": "2026-11-29 10:00:00.000", "modify_date": "2026-11-29 11:00:00.000"]
        row.merge(values) { _, new in new }
        return objectColumns.map { row[$0] ?? nil }
    }

    static func objects(_ rows: [[String?]]) -> [RelationalEvent] {
        Scripted.resultSet(objectColumns, rows)
    }

    /// The columns of `SQLServerCatalogSQL.columns`.
    static let columnColumns = ["object_name", "column_id", "name", "type_name", "system_type_name", "type_is_user_defined", "type_is_assembly", "type_is_table",
                                "type_schema", "max_length", "precision", "scale", "vector_dimensions", "vector_base_type", "collation_name", "is_nullable",
                                "is_identity", "is_computed", "is_sparse", "is_column_set", "is_rowguidcol", "is_filestream", "is_xml_document",
                                "xml_collection_schema", "xml_collection", "generated_always_type", "is_hidden", "is_masked", "masking_function",
                                "encryption_type_desc", "encryption_key", "encryption_algorithm_name", "graph_type", "ledger_view_column_type",
                                "is_dropped_ledger_column", "default_name", "default_definition", "bound_default", "bound_default_definition", "bound_rule",
                                "computed_definition", "is_persisted", "identity_seed", "identity_increment", "identity_last_value",
                                "identity_not_for_replication", "comment", "in_primary_key", "in_foreign_key", "referenced_schema", "referenced_table",
                                "referenced_column"]

    /// A column row of `type` (a system type, with its catalog length in bytes), nullable unless `values` says.
    static func column(_ id: Int, _ name: String, type: String = "int", maxLength: Int = 4, precision: Int = 10, scale: Int = 0, object: String = "Orders",
                       _ values: [String: String?] = [:]) -> [String?] {
        var row: [String: String?] = ["object_name": object, "column_id": String(id), "name": name, "type_name": type, "system_type_name": type,
                                      "type_is_user_defined": "0", "type_is_assembly": "0", "type_is_table": "0", "type_schema": "sys",
                                      "max_length": String(maxLength), "precision": String(precision), "scale": String(scale), "is_nullable": "1",
                                      "is_identity": "0", "is_computed": "0", "graph_type": nil, "in_primary_key": "0", "in_foreign_key": "0"]
        row.merge(values) { _, new in new }
        return columnColumns.map { row[$0] ?? nil }
    }

    static func columns(_ rows: [[String?]]) -> [RelationalEvent] {
        Scripted.resultSet(columnColumns, rows)
    }
}
