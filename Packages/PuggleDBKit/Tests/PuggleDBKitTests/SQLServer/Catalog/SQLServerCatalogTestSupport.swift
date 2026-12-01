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

/// The objects the live catalog suites read, made in a scratch database: every kind of table (temporal with its
/// history, graph node and edge with an edge constraint, append-only ledger, memory-optimized, partitioned with a
/// columnstore index), views (one schema-bound, one encrypted), a procedure with defaults, functions, types, a
/// sequence, a synonym, an XML schema collection, a partition function and scheme, statistics, a bound default, a user,
/// a role, a database trigger, a plan guide and a description.
enum LiveCatalogFixture {
    static let batches = [
        "CREATE SCHEMA sales AUTHORIZATION dbo",
        """
        CREATE TYPE dbo.Phone FROM nvarchar(20) NOT NULL;
        CREATE TYPE dbo.OrderLines AS TABLE (line int NOT NULL PRIMARY KEY, qty int NOT NULL CHECK (qty > 0), note nvarchar(50) NULL DEFAULT N'');
        CREATE XML SCHEMA COLLECTION dbo.InvoiceSchema AS N'<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="invoice" type="xs:string"/></xs:schema>';
        CREATE SEQUENCE dbo.seq_orders AS bigint START WITH 1 INCREMENT BY 1 CACHE 50;
        CREATE PARTITION FUNCTION pf_years (date) AS RANGE RIGHT FOR VALUES ('2024-01-01', '2025-01-01');
        CREATE PARTITION SCHEME ps_years AS PARTITION pf_years ALL TO ([PRIMARY]);
        """,
        "CREATE DEFAULT dbo.zero AS 0",
        """
        CREATE TABLE dbo.Customers (
            id int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Customers PRIMARY KEY,
            name nvarchar(100) NOT NULL,
            phone dbo.Phone NULL,
            email nvarchar(200) MASKED WITH (FUNCTION = 'email()') NULL,
            legacy int NULL,
            created datetime2(3) NOT NULL CONSTRAINT DF_Customers_created DEFAULT (sysutcdatetime())
        );
        EXEC sp_bindefault 'dbo.zero', 'dbo.Customers.legacy';
        CREATE TABLE dbo.Orders (
            id int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Orders PRIMARY KEY CLUSTERED,
            customer_id int NOT NULL CONSTRAINT FK_Orders_Customers REFERENCES dbo.Customers (id) ON DELETE CASCADE,
            code nvarchar(20) NOT NULL CONSTRAINT UQ_Orders_code UNIQUE,
            total money NOT NULL CONSTRAINT DF_Orders_total DEFAULT (0) CONSTRAINT CK_Orders_total CHECK (total >= 0),
            status tinyint NOT NULL DEFAULT 1,
            qty int NOT NULL DEFAULT 1,
            price money NOT NULL DEFAULT 0,
            amount AS (qty * price) PERSISTED,
            version rowversion,
            doc xml(dbo.InvoiceSchema) NULL,
            valid_from datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
            valid_to datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
            PERIOD FOR SYSTEM_TIME (valid_from, valid_to)
        ) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dbo.OrdersHistory));
        CREATE NONCLUSTERED INDEX IX_Orders_open ON dbo.Orders (customer_id DESC) INCLUDE (total) WHERE status = 1 WITH (FILLFACTOR = 90);
        CREATE STATISTICS st_orders_status ON dbo.Orders (status, customer_id) WHERE status = 1 WITH NORECOMPUTE;
        """,
        "CREATE TRIGGER dbo.tr_orders_audit ON dbo.Orders AFTER INSERT, UPDATE AS SET NOCOUNT ON;",
        "CREATE VIEW dbo.v_orders WITH SCHEMABINDING AS SELECT o.id, o.total, o.customer_id FROM dbo.Orders AS o;",
        "CREATE VIEW dbo.v_secret WITH ENCRYPTION AS SELECT 1 AS x;",
        """
        CREATE PROCEDURE dbo.usp_orders @customer int = 1, @total money OUTPUT, @lines dbo.OrderLines READONLY, @since date = NULL AS
            SELECT @total = SUM(total) FROM dbo.Orders WHERE customer_id = @customer;
        """,
        "CREATE FUNCTION dbo.fn_tax (@amount money) RETURNS money AS BEGIN RETURN @amount * 0.2 END;",
        "CREATE FUNCTION dbo.tvf_open (@customer int) RETURNS TABLE AS RETURN SELECT id, total FROM dbo.Orders WHERE customer_id = @customer AND status = 1;",
        """
        CREATE SYNONYM dbo.syn_orders FOR dbo.Orders;
        CREATE TABLE dbo.Person (id int PRIMARY KEY, name nvarchar(50)) AS NODE;
        CREATE TABLE dbo.Knows (since date, CONSTRAINT EC_Knows CONNECTION (dbo.Person TO dbo.Person)) AS EDGE;
        CREATE TABLE dbo.Audit (id int NOT NULL, what nvarchar(100) NOT NULL) WITH (LEDGER = ON (APPEND_ONLY = ON));
        CREATE TABLE dbo.Facts (id int NOT NULL, d date NOT NULL, v int NULL) ON ps_years (d);
        CREATE NONCLUSTERED COLUMNSTORE INDEX CS_Facts ON dbo.Facts (v);
        CREATE USER app_user WITHOUT LOGIN WITH DEFAULT_SCHEMA = sales;
        CREATE ROLE readers AUTHORIZATION dbo;
        ALTER ROLE readers ADD MEMBER app_user;
        """,
        "ALTER DATABASE CURRENT ADD FILEGROUP mo CONTAINS MEMORY_OPTIMIZED_DATA",
        """
        DECLARE @path nvarchar(400) = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(400)) + DB_NAME() + N'_mo';
        EXEC (N'ALTER DATABASE CURRENT ADD FILE (NAME = N''mo'', FILENAME = N''' + @path + N''') TO FILEGROUP mo');
        """,
        """
        CREATE TABLE dbo.Hot (id int NOT NULL PRIMARY KEY NONCLUSTERED HASH WITH (BUCKET_COUNT = 1024), v int NULL)
        WITH (MEMORY_OPTIMIZED = ON, DURABILITY = SCHEMA_AND_DATA);
        """,
        "CREATE TRIGGER tr_ddl ON DATABASE FOR CREATE_SYNONYM AS SET NOCOUNT ON;",
        """
        EXEC sp_create_plan_guide @name = N'pg_objects', @stmt = N'SELECT name FROM sys.objects ORDER BY name', @type = N'SQL', @module_or_batch = NULL,
             @params = NULL, @hints = N'OPTION (MAXDOP 1)';
        INSERT INTO dbo.Customers (name) VALUES (N'Ann'), (N'Bo');
        INSERT INTO dbo.Orders (customer_id, code, total, status) VALUES (1, N'A1', 10, 1), (2, N'B1', 20, 2);
        -- NORECOMPUTE again: an UPDATE STATISTICS without it turns automatic updates back on.
        UPDATE STATISTICS dbo.Orders st_orders_status WITH FULLSCAN, NORECOMPUTE;
        EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'People', @level0type = N'SCHEMA', @level0name = N'dbo',
             @level1type = N'TABLE', @level1name = N'Customers';
        """,
    ]

    /// Makes the objects in `database`.
    static func make(in database: String, session: any SQLServerSession) async throws {
        for batch in batches {
            _ = try await session.execute(batch, in: database)
        }
    }

    /// The batches of a script that `GO` lines separate, for running a definition back.
    static func batches(of script: String) -> [String] {
        script.components(separatedBy: "\nGO\n").map { $0.replacingOccurrences(of: "\nGO", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "GO" }
    }
}
