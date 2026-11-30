import Foundation
import Testing
@testable import PuggleDBKit

/// Table DDL from a table’s definition: columns with every property, keys, indexes of every kind, constraints,
/// storage, partitioning, compression, the temporal, ledger, graph, memory-optimized and external kinds, triggers,
/// extended properties and permissions, across target versions and re-runnable scripts.
@Suite("SQL Server table scripts", .timeLimit(.minutes(1)))
struct SQLServerTableScriptTests {
    typealias Tables = ScriptingTables
    typealias Table = SQLServerTableDefinition

    private func script(_ table: Table, options: RelationalScriptOptions = RelationalScriptOptions(), server: SQLServerServerInfo? = ScriptingServers.sql2022) throws -> String {
        let context = Tables.context(server, options: options)
        var assembler = SQLServerScriptAssembler()
        assembler.add(try SQLServerTableScript.script(table, context: context).batches)
        return SQLServerScriptText.script(assembler.finish())
    }

    // MARK: Columns and keys

    @Test("A table scripts as clean CREATE TABLE: identity, defaults (system names left out), computed, inline key, no dates or noise: catches banners, dates or doubled spaces in a script")
    func plainTable() throws {
        let text = try script(Tables.orders)
        #expect(text == """
            SET ANSI_NULLS ON;
            SET QUOTED_IDENTIFIER ON;
            GO

            CREATE TABLE [dbo].[Orders] (
                [OrderID] int IDENTITY(1, 1) NOT NULL,
                [Note] nvarchar(200) NULL,
                [Created] datetime2(7) CONSTRAINT [DF_Orders_Created] DEFAULT (sysutcdatetime()) NOT NULL,
                [Quantity] int DEFAULT ((1)) NOT NULL,
                [Price] decimal(10, 2) NOT NULL,
                [Total] AS ([Quantity]*[Price]) PERSISTED,
                CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID])
            );
            GO

            """)
    }

    @Test("A column’s collation is written when it isn’t the database’s, or when asked for: catches a case-sensitive column made case-insensitive")
    func collations() throws {
        var table = Tables.orders
        table.columns[1].collation = "Latin1_General_100_CS_AS"
        #expect(try script(table).contains("[Note] nvarchar(200) COLLATE Latin1_General_100_CS_AS NULL,"))
        var plain = Tables.orders
        #expect(!(try script(plain)).contains("COLLATE"))
        plain.columns[1].collation = "SQL_Latin1_General_CP1_CI_AS"
        #expect(try script(plain, options: RelationalScriptOptions(includeCollation: true)).contains("[Note] nvarchar(200) COLLATE SQL_Latin1_General_CP1_CI_AS NULL"))
    }

    @Test("Sparse, column-set, masked, ROWGUIDCOL and Always Encrypted columns keep every property, in the grammar’s order: catches a mask or encryption lost")
    func columnProperties() throws {
        var phone = Tables.column(2, "Phone", "varchar", length: 20, collation: "SQL_Latin1_General_CP1_CI_AS")
        phone.isSparse = true
        phone.maskingFunction = "partial(1,\"XXX\",0)"
        var props = Tables.column(3, "Props", "xml", length: -1)
        props.isColumnSet = true
        var ssn = Tables.column(4, "SSN", "char", length: 11, nullable: false, collation: "Latin1_General_BIN2")
        ssn.encryptionKey = "CEK1"
        ssn.encryptionType = "DETERMINISTIC"
        ssn.encryptionAlgorithm = "AEAD_AES_256_CBC_HMAC_SHA_256"
        var guid = Tables.column(5, "RowGuid", "uniqueidentifier", nullable: false)
        guid.isRowGuidCol = true
        guid.defaultName = "DF_People_RowGuid"
        guid.defaultDefinition = "(newsequentialid())"
        let table = Tables.table("dbo", "People", columns: [Tables.identity(1, "ID"), phone, props, ssn, guid])
        let text = try script(table)
        #expect(text.contains("[Phone] varchar(20) SPARSE MASKED WITH (FUNCTION = 'partial(1,\"XXX\",0)') NULL,"))
        #expect(text.contains("[Props] xml COLUMN_SET FOR ALL_SPARSE_COLUMNS,"))
        #expect(text.contains("[SSN] char(11) COLLATE Latin1_General_BIN2 NOT NULL ENCRYPTED WITH (COLUMN_ENCRYPTION_KEY = [CEK1], ENCRYPTION_TYPE = DETERMINISTIC, ALGORITHM = 'AEAD_AES_256_CBC_HMAC_SHA_256')"))
        #expect(text.contains("[RowGuid] uniqueidentifier CONSTRAINT [DF_People_RowGuid] DEFAULT (newsequentialid()) NOT NULL ROWGUIDCOL"))
    }

    @Test("Key options are written only when they differ from the defaults, newer ones only for targets that have them: catches OPTIMIZE_FOR_SEQUENTIAL_KEY breaking a 2017 script")
    func keyOptions() throws {
        var table = Tables.orders
        table.indexes[0].fillFactor = 90
        table.indexes[0].allowsPageLocks = false
        table.indexes[0].optimizeForSequentialKey = true
        let current = try script(table)
        #expect(current.contains("CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]) WITH (FILLFACTOR = 90, ALLOW_PAGE_LOCKS = OFF, OPTIMIZE_FOR_SEQUENTIAL_KEY = ON)"))
        let old = try script(table, options: RelationalScriptOptions(targetVersion: 14))
        #expect(old.contains("PRIMARY KEY CLUSTERED ([OrderID]) WITH (FILLFACTOR = 90, ALLOW_PAGE_LOCKS = OFF)\n"))
    }

    @Test("A system-named key has no name in the script unless the script must run again: catches PK__Orders__3B75D760 copied into another database")
    func systemNames() throws {
        var table = Tables.orders
        table.indexes[0].isSystemNamed = true
        #expect(try script(table).contains("    PRIMARY KEY CLUSTERED ([OrderID])\n"))
        #expect(try script(table, options: RelationalScriptOptions(checkExistence: true)).contains("CONSTRAINT [PK_Orders] PRIMARY KEY"))
    }

    // MARK: Indexes

    @Test("A nonclustered index keeps its order, INCLUDE, filter and options, and a disabled one is disabled after: catches a filtered index made whole")
    func nonclusteredIndex() throws {
        var table = Tables.orders
        var index = Tables.index(2, "IX_Orders_Created", keys: ["Created"], descending: ["Created"], included: ["Note"])
        index.filter = "([Quantity]>(0))"
        index.fillFactor = 80
        index.isDisabled = true
        table.indexes.append(index)
        let text = try script(table)
        #expect(text.contains("""
            CREATE NONCLUSTERED INDEX [IX_Orders_Created] ON [dbo].[Orders] ([Created] DESC)
            INCLUDE ([Note])
            WHERE ([Quantity]>(0))
            WITH (FILLFACTOR = 80);
            GO

            ALTER INDEX [IX_Orders_Created] ON [dbo].[Orders] DISABLE;
            """))
        let guarded = try script(table, options: RelationalScriptOptions(checkExistence: true))
        #expect(guarded.contains("IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'[dbo].[Orders]') AND name = N'IX_Orders_Created')\n    CREATE NONCLUSTERED INDEX"))
        #expect(!(try script(table, options: RelationalScriptOptions(includeIndexes: false))).contains("IX_Orders_Created"))
    }

    @Test("A clustered index that isn’t a key comes right after its table, before the rows: catches a heap loaded and then sorted")
    func clusteredIndex() throws {
        var table = Tables.orders
        table.indexes = [Tables.index(1, "CIX_Orders_Created", type: 1, keys: ["Created"]),
                         Tables.index(2, "PK_Orders", keys: ["OrderID"], primaryKey: true)]
        let parts = try SQLServerTableScript.script(table, context: Tables.context())
        #expect(parts.create.count == 2 && parts.create[1].sql == "CREATE CLUSTERED INDEX [CIX_Orders_Created] ON [dbo].[Orders] ([Created]);")
        #expect(parts.indexes.isEmpty)
        #expect(parts.create[0].sql.contains("CONSTRAINT [PK_Orders] PRIMARY KEY NONCLUSTERED ([OrderID])"))
    }

    @Test("Columnstore, XML and spatial indexes each script in their own form: catches a columnstore index written as a rowstore one")
    func specialIndexes() throws {
        var table = Tables.table("dbo", "Facts", columns: [Tables.column(1, "ID", "int", nullable: false), Tables.column(2, "Day", "date"),
                                                           Tables.column(3, "Doc", "xml", length: -1), Tables.column(4, "Shape", "geometry", length: -1)])
        var columnstore = Tables.index(1, "CCI_Facts", type: 5, keys: [])
        columnstore.columns = [Table.IndexColumn(name: "Day", keyOrdinal: 0, isDescending: false, isIncluded: false, partitionOrdinal: 0, columnstoreOrder: 1)]
        columnstore.compressionDelay = 10
        var primaryXML = Tables.index(2, "PXML_Doc", type: 3, keys: ["Doc"])
        primaryXML.xmlIndexType = 0
        var pathXML = Tables.index(3, "SXML_Doc", type: 3, keys: ["Doc"])
        pathXML.xmlIndexType = 1
        pathXML.secondaryXMLType = "PATH"
        pathXML.primaryXMLIndex = "PXML_Doc"
        var spatial = Tables.index(4, "SIX_Shape", type: 4, keys: ["Shape"])
        spatial.tessellation = "GEOMETRY_GRID"
        spatial.boundingBox = ["0", "0", "100", "100"]
        spatial.gridLevels = ["MEDIUM", "MEDIUM", "LOW", "HIGH"]
        spatial.cellsPerObject = 16
        table.indexes = [columnstore, primaryXML, pathXML, spatial]
        table.partitions = [Table.Partition(indexID: 1, number: 1, compression: "COLUMNSTORE_ARCHIVE", xmlCompression: nil)]
        let text = try script(table)
        #expect(text.contains("CREATE CLUSTERED COLUMNSTORE INDEX [CCI_Facts] ON [dbo].[Facts]\nORDER ([Day])\nWITH (COMPRESSION_DELAY = 10, DATA_COMPRESSION = COLUMNSTORE_ARCHIVE);"))
        #expect(text.contains("CREATE PRIMARY XML INDEX [PXML_Doc] ON [dbo].[Facts] ([Doc]);"))
        #expect(text.contains("CREATE XML INDEX [SXML_Doc] ON [dbo].[Facts] ([Doc])\nUSING XML INDEX [PXML_Doc] FOR PATH;"))
        #expect(text.contains("CREATE SPATIAL INDEX [SIX_Shape] ON [dbo].[Facts] ([Shape])\nUSING GEOMETRY_GRID\nWITH (BOUNDING_BOX = (0, 0, 100, 100), GRIDS = (LEVEL_1 = MEDIUM, LEVEL_2 = MEDIUM, LEVEL_3 = LOW, LEVEL_4 = HIGH), CELLS_PER_OBJECT = 16);"))
        #expect(!(try script(table, options: RelationalScriptOptions(targetVersion: 15))).contains("ORDER ([Day])"))
    }

    // MARK: Storage

    @Test("A table on a filegroup other than PRIMARY says so, its large values too, and Azure SQL Database targets leave filegroups out: catches ON [Data] failing on Azure")
    func filegroups() throws {
        var table = Tables.orders
        table.dataSpace = "Data"
        table.lobSpace = "Blobs"
        table.indexes[0].dataSpace = "Data"
        let text = try script(table)
        #expect(text.contains("\n) ON [Data] TEXTIMAGE_ON [Blobs];"))
        #expect(!text.contains("PRIMARY KEY CLUSTERED ([OrderID]) ON"))
        let azure = try script(table, options: RelationalScriptOptions(targetVersion: 12))
        #expect(azure.contains("\n);") && !azure.contains("[Data]") && !azure.contains("TEXTIMAGE_ON"))
    }

    @Test("A partitioned table names its scheme and column, and per-partition compression lists its partitions: catches a partitioned table made whole and uncompressed")
    func partitions() throws {
        var table = Tables.orders
        table.dataSpace = "psByDay"
        table.dataSpaceType = "PS"
        table.indexes[0].dataSpace = "psByDay"
        table.indexes[0].dataSpaceType = "PS"
        table.indexes[0].columns.append(Table.IndexColumn(name: "Created", keyOrdinal: 0, isDescending: false, isIncluded: false, partitionOrdinal: 1, columnstoreOrder: 0))
        table.partitions = [Table.Partition(indexID: 1, number: 1, compression: "PAGE", xmlCompression: nil),
                            Table.Partition(indexID: 1, number: 2, compression: "NONE", xmlCompression: nil),
                            Table.Partition(indexID: 1, number: 3, compression: "PAGE", xmlCompression: nil)]
        let text = try script(table)
        #expect(text.contains("CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]) WITH (DATA_COMPRESSION = PAGE ON PARTITIONS (1, 3))"))
        #expect(text.contains("\n) ON [psByDay]([Created]);"))
    }

    @Test("A heap’s compression goes in the table’s WITH, and XML compression only for targets that have it: catches XML_COMPRESSION breaking a 2019 script")
    func heapCompression() throws {
        var table = Tables.table("dbo", "Log", columns: [Tables.column(1, "Line", "nvarchar", length: -1)])
        table.partitions = [Table.Partition(indexID: 0, number: 1, compression: "ROW", xmlCompression: "ON")]
        #expect(try script(table).contains("\n)\nWITH (DATA_COMPRESSION = ROW, XML_COMPRESSION = ON);"))
        #expect(try script(table, options: RelationalScriptOptions(targetVersion: 15)).contains("\n)\nWITH (DATA_COMPRESSION = ROW);"))
    }

    // MARK: Table kinds

    @Test("A system-versioned table keeps its period, history table and retention, and DROP turns versioning off first: catches a temporal table made plain, or a DROP that fails")
    func temporalTable() throws {
        var table = Tables.orders
        var from = Tables.column(7, "ValidFrom", "datetime2", precision: 27, scale: 7, nullable: false)
        from.generatedAlwaysType = 1
        from.isHidden = true
        var to = Tables.column(8, "ValidTo", "datetime2", precision: 27, scale: 7, nullable: false)
        to.generatedAlwaysType = 2
        to.isHidden = true
        table.columns += [from, to]
        table.temporalType = 2
        table.periodStart = "ValidFrom"
        table.periodEnd = "ValidTo"
        table.history = SQLServerQualifiedName(schema: "history", name: "OrdersHistory")
        table.historyRetention = 6
        table.historyRetentionUnit = "MONTH"
        let text = try script(table)
        #expect(text.contains("[ValidFrom] datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,"))
        #expect(text.contains("    PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo])\n)\nWITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [history].[OrdersHistory], HISTORY_RETENTION_PERIOD = 6 MONTHS));"))
        #expect(try script(table, options: RelationalScriptOptions(targetVersion: 13)).contains("WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [history].[OrdersHistory]));"))
        let drop = try SQLServerTableScript.drop(table, context: Tables.context())
        #expect(drop[0] == "ALTER TABLE [dbo].[Orders] SET (SYSTEM_VERSIONING = OFF);" && drop[1] == "DROP TABLE [dbo].[Orders];")
        #expect(drop[2].hasPrefix("-- The history table [history].[OrdersHistory] stays"))
        let guarded = try SQLServerTableScript.drop(table, context: Tables.context(options: RelationalScriptOptions(checkExistence: true)))
        #expect(guarded[0].hasPrefix("IF OBJECT_ID(N'[dbo].[Orders]', N'U') IS NOT NULL\n    ALTER TABLE") && guarded[1] == "DROP TABLE IF EXISTS [dbo].[Orders];")
    }

    @Test("A ledger table keeps its ledger view and columns, newer targets only, and its history can’t be dropped: catches a ledger table made ordinary")
    func ledgerTable() throws {
        var table = Tables.table("dbo", "Accounts", columns: [Tables.column(1, "ID", "int", nullable: false)])
        var start = Tables.column(2, "ledger_start_transaction_id", "bigint", nullable: false)
        start.generatedAlwaysType = 5
        start.isHidden = true
        var sequence = Tables.column(3, "ledger_start_sequence_number", "bigint", nullable: false)
        sequence.generatedAlwaysType = 7
        sequence.isHidden = true
        table.columns += [start, sequence]
        table.ledgerType = 3
        table.ledgerView = SQLServerQualifiedName(schema: "dbo", name: "Accounts_Ledger")
        table.ledgerViewColumns = [1: "ledger_transaction_id", 2: "ledger_sequence_number", 3: "ledger_operation_type", 4: "ledger_operation_type_desc"]
        let text = try script(table)
        #expect(text.contains("[ledger_start_transaction_id] bigint GENERATED ALWAYS AS TRANSACTION_ID START HIDDEN NOT NULL"))
        #expect(text.contains("WITH (LEDGER = ON (APPEND_ONLY = ON, LEDGER_VIEW = [dbo].[Accounts_Ledger] (TRANSACTION_ID_COLUMN_NAME = [ledger_transaction_id], "
                              + "SEQUENCE_NUMBER_COLUMN_NAME = [ledger_sequence_number], OPERATION_TYPE_COLUMN_NAME = [ledger_operation_type], "
                              + "OPERATION_TYPE_DESC_COLUMN_NAME = [ledger_operation_type_desc])));"))
        #expect(!(try script(table, options: RelationalScriptOptions(targetVersion: 15))).contains("LEDGER = ON"))
        let drop = try SQLServerTableScript.drop(table, context: Tables.context())
        #expect(drop[0] == "DROP TABLE [dbo].[Accounts];" && drop.last?.hasPrefix("-- SQL Server keeps a dropped ledger table") == true)
        var history = table
        history.ledgerType = 1
        #expect(throws: SQLServerScriptingError.self) { try SQLServerTableScript.drop(history, context: Tables.context()) }
        var dropped = table
        dropped.isDroppedLedgerTable = true
        #expect(throws: SQLServerScriptingError.self) { try SQLServerTableScript.script(dropped, context: Tables.context()) }
    }

    @Test("A memory-optimized table declares its indexes inline with hash buckets, its durability, and every collation: catches CREATE INDEX on a memory-optimized table")
    func memoryOptimizedTable() throws {
        var table = Tables.table("dbo", "Sessions", columns: [Tables.column(1, "ID", "int", nullable: false),
                                                              Tables.column(2, "Name", "nvarchar", length: 100, nullable: false, collation: "SQL_Latin1_General_CP1_CI_AS")])
        table.isMemoryOptimized = true
        table.durability = "SCHEMA_ONLY"
        table.dataSpace = nil
        var key = Tables.index(2, "PK_Sessions", type: 7, keys: ["ID"], primaryKey: true, dataSpace: nil)
        key.bucketCount = 1024
        table.indexes = [key, Tables.index(3, "IX_Sessions_Name", keys: ["Name"], dataSpace: nil)]
        table.lockEscalation = "AUTO"
        let parts = try SQLServerTableScript.script(table, context: Tables.context())
        #expect(parts.create.count == 1 && parts.indexes.isEmpty)
        #expect(parts.create[0].sql == """
            CREATE TABLE [dbo].[Sessions] (
                [ID] int NOT NULL,
                [Name] nvarchar(50) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
                CONSTRAINT [PK_Sessions] PRIMARY KEY NONCLUSTERED HASH ([ID]) WITH (BUCKET_COUNT = 1024),
                INDEX [IX_Sessions_Name] NONCLUSTERED ([Name])
            )
            WITH (MEMORY_OPTIMIZED = ON, DURABILITY = SCHEMA_ONLY);
            """)
    }

    @Test("Graph tables say AS NODE or AS EDGE, leave their own columns and ID index to the server, and index $from_id by name: catches graph_id_… columns in a script")
    func graphTables() throws {
        func graphColumn(_ id: Int, _ name: String, _ type: Int) -> Table.Column {
            var column = Tables.column(id, name, type == 4 || type == 7 ? "int" : "bigint", nullable: false)
            column.graphType = type
            return column
        }
        var node = Tables.table("dbo", "Person", columns: [graphColumn(1, "graph_id_A1", 1), graphColumn(2, "$node_id_B2", 2), Tables.column(3, "Name", "nvarchar", length: 100)])
        node.isNode = true
        node.indexes = [Tables.index(2, "GRAPH_UNIQUE_INDEX_C3", keys: ["graph_id_A1"], unique: true)]
        let nodeText = try script(node)
        #expect(nodeText.contains("CREATE TABLE [dbo].[Person] (\n    [Name] nvarchar(50) NULL\n) AS NODE;") && !nodeText.contains("GRAPH_UNIQUE_INDEX"))
        var edge = Tables.table("dbo", "Knows", columns: (1...8).map { graphColumn($0, "internal_\($0)", $0) } + [Tables.column(9, "Since", "date")])
        edge.isEdge = true
        edge.indexes = [Tables.index(2, "IX_Knows_Ends", keys: ["internal_3", "internal_4", "internal_6", "internal_7"])]
        let edgeText = try script(edge)
        #expect(edgeText.contains("    [Since] date NULL\n) AS EDGE;"))
        #expect(edgeText.contains("CREATE NONCLUSTERED INDEX [IX_Knows_Ends] ON [dbo].[Knows] ($from_id, $to_id);"))
    }

    @Test("An external table scripts its columns and source, and drops as an external table: catches CREATE TABLE for data that lives outside")
    func externalTable() throws {
        var table = Tables.table("dbo", "Remote", columns: [Tables.column(1, "ID", "int", nullable: false)])
        table.isExternal = true
        table.external = Table.External(dataSource: "Lake", location: "/sales/", fileFormat: "Parquet", rejectType: "VALUE", rejectValue: "0")
        let text = try script(table)
        #expect(text.contains("CREATE EXTERNAL TABLE [dbo].[Remote] (\n    [ID] int NOT NULL\n)\nWITH (LOCATION = N'/sales/', DATA_SOURCE = [Lake], FILE_FORMAT = [Parquet], REJECT_TYPE = VALUE, REJECT_VALUE = 0);"))
        #expect(try SQLServerTableScript.drop(table, context: Tables.context()) == ["DROP EXTERNAL TABLE [dbo].[Remote];"])
    }

    // MARK: Constraints and what follows the table

    @Test("Foreign keys and checks keep their actions, trust and state, and come after the table: catches ON DELETE CASCADE lost or a disabled key enabled")
    func constraints() throws {
        var table = Tables.table("dbo", "OrderLines", columns: [Tables.column(1, "OrderID", "int", nullable: false), Tables.column(2, "Qty", "int", nullable: false)])
        table.foreignKeys = [Table.ForeignKey(objectID: 501, name: "FK_Lines_Orders", isSystemNamed: false, isDisabled: true, isNotTrusted: true,
                                              isNotForReplication: false, deleteAction: 1, updateAction: 0,
                                              referenced: SQLServerQualifiedName(schema: "dbo", name: "Orders"), columns: ["OrderID"], referencedColumns: ["OrderID"])]
        table.checks = [Table.Check(objectID: 502, name: "CK_Lines_Qty", definition: "([Qty]>(0))", isDisabled: false, isNotTrusted: false,
                                    isNotForReplication: false, isSystemNamed: false)]
        let parts = try SQLServerTableScript.script(table, context: Tables.context())
        #expect(parts.constraints == [
            "ALTER TABLE [dbo].[OrderLines] ADD CONSTRAINT [CK_Lines_Qty] CHECK ([Qty]>(0));",
            "ALTER TABLE [dbo].[OrderLines] WITH NOCHECK ADD CONSTRAINT [FK_Lines_Orders] FOREIGN KEY ([OrderID])\n    REFERENCES [dbo].[Orders] ([OrderID])\n    ON DELETE CASCADE;",
            "ALTER TABLE [dbo].[OrderLines] NOCHECK CONSTRAINT [FK_Lines_Orders];",
        ])
        let guarded = try SQLServerTableScript.script(table, context: Tables.context(options: RelationalScriptOptions(checkExistence: true)))
        #expect(guarded.constraints[1].hasPrefix("IF OBJECT_ID(N'[dbo].[FK_Lines_Orders]', N'F') IS NULL\n    ALTER TABLE"))
    }

    @Test("Triggers come with their settings, state and firing order, lock escalation and bound rules after the table: catches a disabled trigger enabled by a script")
    func triggersAndMore() throws {
        var table = Tables.orders
        table.lockEscalation = "AUTO"
        table.columns[3].boundRule = SQLServerQualifiedName(schema: "dbo", name: "PositiveRule")
        table.triggers = [Table.Trigger(objectID: 601, name: "trg_Orders", isDisabled: true, isInsteadOf: false,
                                        definition: "CREATE TRIGGER dbo.trg_Orders ON dbo.Orders AFTER INSERT AS SET NOCOUNT ON;\n",
                                        usesAnsiNulls: true, usesQuotedIdentifier: false, events: [Table.TriggerEvent(type: "INSERT", isFirst: true, isLast: false)])]
        let text = try script(table)
        #expect(text.containsInOrder([
            "CREATE TABLE [dbo].[Orders]",
            "ALTER TABLE [dbo].[Orders] SET (LOCK_ESCALATION = AUTO);\nEXEC sys.sp_bindrule @rulename = N'[dbo].[PositiveRule]', @objname = N'[dbo].[Orders].[Quantity]';",
            "SET QUOTED_IDENTIFIER OFF;\nGO",
            "CREATE TRIGGER dbo.trg_Orders ON dbo.Orders AFTER INSERT AS SET NOCOUNT ON;\nGO",
            "DISABLE TRIGGER [dbo].[trg_Orders] ON [dbo].[Orders];\nEXEC sys.sp_settriggerorder @triggername = N'[dbo].[trg_Orders]', @order = N'First', @stmttype = N'INSERT';",
            "SET QUOTED_IDENTIFIER ON;\nGO\n",
        ]))
        #expect(text.hasSuffix("SET QUOTED_IDENTIFIER ON;\nGO\n"))
        #expect(!(try script(table, options: RelationalScriptOptions(includeTriggers: false))).contains("CREATE TRIGGER"))
    }

    @Test("Extended properties land on the table, its columns, constraints and indexes, and update when the script runs again: catches a column’s comment put on the table")
    func extendedProperties() throws {
        var table = Tables.orders
        table.indexes.append(Tables.index(2, "IX_Orders_Note", keys: ["Note"]))
        table.properties = [
            Table.ExtendedProperty(classCode: 1, majorID: 100, minorID: 0, name: "MS_Description", value: "Customer orders"),
            Table.ExtendedProperty(classCode: 1, majorID: 100, minorID: 2, name: "MS_Description", value: "What the customer wrote"),
            Table.ExtendedProperty(classCode: 1, majorID: 301, minorID: 0, name: "MS_Description", value: "When it came in"),
            Table.ExtendedProperty(classCode: 7, majorID: 100, minorID: 2, name: "Owner", value: "it's ops"),
        ]
        let parts = try SQLServerTableScript.script(table, context: Tables.context())
        #expect(parts.properties == [
            "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Customer orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';",
            "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'What the customer wrote', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders', @level2type = N'COLUMN', @level2name = N'Note';",
            "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'When it came in', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders', @level2type = N'CONSTRAINT', @level2name = N'DF_Orders_Created';",
            "EXEC sys.sp_addextendedproperty @name = N'Owner', @value = N'it''s ops', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders', @level2type = N'INDEX', @level2name = N'IX_Orders_Note';",
        ])
        let rerunnable = try SQLServerTableScript.script(table, context: Tables.context(options: RelationalScriptOptions(checkExistence: true)))
        #expect(rerunnable.properties[0] == """
            IF NOT EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', N'Orders', NULL, NULL))
                EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Customer orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            ELSE
                EXEC sys.sp_updateextendedproperty @name = N'MS_Description', @value = N'Customer orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            """)
        #expect(try SQLServerTableScript.script(table, context: Tables.context(options: RelationalScriptOptions(includeExtendedProperties: false))).properties.isEmpty)
    }

    @Test("Permissions and the owner are scripted when asked, column grants and grant options kept: catches a DENY scripted as a GRANT")
    func permissionsAndOwner() throws {
        var table = Tables.orders
        table.owner = "sales_owner"
        table.permissions = [Table.Permission(state: "G", permission: "SELECT", column: nil, grantee: "reader"),
                             Table.Permission(state: "W", permission: "UPDATE", column: "Note", grantee: "clerk"),
                             Table.Permission(state: "D", permission: "DELETE", column: nil, grantee: "clerk")]
        let parts = try SQLServerTableScript.script(table, context: Tables.context(options: RelationalScriptOptions(includePermissions: true, includeOwner: true)))
        #expect(parts.permissions == ["GRANT SELECT ON [dbo].[Orders] TO [reader];", "GRANT UPDATE ON [dbo].[Orders] ([Note]) TO [clerk] WITH GRANT OPTION;",
                                      "DENY DELETE ON [dbo].[Orders] TO [clerk];"])
        #expect(parts.properties.first == "ALTER AUTHORIZATION ON OBJECT::[dbo].[Orders] TO [sales_owner];")
        #expect(try SQLServerTableScript.script(table, context: Tables.context()).permissions.isEmpty)
    }

    @Test("A script that runs again creates the table only when it’s missing: catches a re-run failing on an existing table")
    func rerunnableTable() throws {
        let create = SQLServerTableScript.createTable(Tables.orders, context: Tables.context(options: RelationalScriptOptions(checkExistence: true)))
        #expect(create.hasPrefix("IF OBJECT_ID(N'[dbo].[Orders]', N'U') IS NULL\nBEGIN\n    CREATE TABLE [dbo].[Orders] (\n        [OrderID] int"))
        #expect(create.hasSuffix("\n    );\nEND;"))
    }
}
