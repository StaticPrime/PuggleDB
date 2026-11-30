import Foundation

/// One parameter of a template: `<table_name, sysname, orders>` in its text, as Specify Values lists it.
public struct SQLServerTemplateParameter: Hashable, Sendable {
    /// Its name: `table_name`.
    public var name: String
    /// What kind of value it takes, as the template says (`sysname`, `int`); may be empty.
    public var type: String
    /// The value it starts with: `orders`; may be empty.
    public var defaultValue: String
    /// UTF-16 ranges of every place it’s written, the brackets included, in order.
    public var ranges: [NSRange]

    /// Makes a parameter.
    public init(name: String, type: String, defaultValue: String, ranges: [NSRange]) {
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
        self.ranges = ranges
    }
}

/// A script to start from, with parameters to fill in: create a table, a procedure, a login, back up a database…
public struct SQLServerTemplate: Hashable, Sendable, Identifiable {
    /// Where a template’s statements work.
    public enum Availability: Hashable, Sendable {
        /// SQL Server, Azure SQL Database and Azure SQL Managed Instance.
        case everywhere
        /// SQL Server and Managed Instance, not Azure SQL Database (it uses USE, server objects or files).
        case notAzureSQLDatabase
        /// Azure SQL Database, and contained databases elsewhere.
        case azureSQLDatabaseOrContained
    }

    /// A name for code, unique: `create-table`.
    public var id: String
    /// What the browser shows: “Create Table”.
    public var title: String
    /// The folder it’s in: “Table”, “Security”.
    public var folder: String
    /// One sentence about what it makes.
    public var summary: String
    /// Its text, with `<name, type, default>` parameters.
    public var text: String
    /// The oldest SQL Server it works on (a major version: 14 is 2017).
    public var minimumMajorVersion: Int
    public var availability: Availability

    /// Makes a template.
    public init(id: String, title: String, folder: String, summary: String, text: String, minimumMajorVersion: Int = 14, availability: Availability = .everywhere) {
        self.id = id
        self.title = title
        self.folder = folder
        self.summary = summary
        self.text = text
        self.minimumMajorVersion = minimumMajorVersion
        self.availability = availability
    }

    /// Whether it works on a server (true when not connected): its version, and whether it’s Azure SQL Database. A
    /// template for contained databases counts as available everywhere, since whether a database is contained can’t
    /// be told from the server.
    public func isAvailable(on server: SQLServerServerInfo?) -> Bool {
        guard let server else { return true }
        if availability == .notAzureSQLDatabase, server.isAzureSQLDatabase { return false }
        return server.engineEdition.isCloud || server.majorVersion >= minimumMajorVersion
    }

    /// Its parameters, in the order they first appear.
    public var parameters: [SQLServerTemplateParameter] { SQLServerTemplates.parameters(in: text) }
}

/// Template parameters, `<name, type, default>`, found and filled in for Specify Values, and the built-in templates.
///
/// A parameter is written on one line: `<`, its name (letters, digits, spaces, `_`, `-` and `.`), a comma, its type
/// (which may be empty), a comma, its default (anything but `<`, `>` and line breaks, commas included), and `>`. They’re
/// looked for only when Specify Values is asked for, since `<…>` is also how comparisons look; a parameter may be in a
/// string or a comment, and inside a name.
public enum SQLServerTemplates {
    /// The parameters in `text`, one for each name in the order names first appear (a later occurrence with another
    /// type or default counts as the same parameter).
    public static func parameters(in text: String) -> [SQLServerTemplateParameter] {
        var result: [SQLServerTemplateParameter] = []
        var indexByName: [String: Int] = [:]
        for occurrence in occurrences(in: Array(text.utf16)) {
            if let index = indexByName[occurrence.name] {
                result[index].ranges.append(occurrence.range)
            } else {
                indexByName[occurrence.name] = result.count
                result.append(SQLServerTemplateParameter(name: occurrence.name, type: occurrence.type, defaultValue: occurrence.defaultValue, ranges: [occurrence.range]))
            }
        }
        return result
    }

    /// `text` with every parameter replaced by its value in `values` (by name), or by its default when it has none.
    /// Values go in as they are, unquoted.
    public static func replacingParameters(in text: String, values: [String: String]) -> String {
        let units = Array(text.utf16)
        var output: [UInt16] = []
        output.reserveCapacity(units.count)
        var cursor = 0
        for occurrence in occurrences(in: units) {
            output += units[cursor..<occurrence.range.location]
            output += Array((values[occurrence.name] ?? occurrence.defaultValue).utf16)
            cursor = NSMaxRange(occurrence.range)
        }
        output += units[cursor...]
        return String(decoding: output, as: UTF16.self)
    }

    /// Every parameter written in `units`, in order.
    private static func occurrences(in units: [UInt16]) -> [(name: String, type: String, defaultValue: String, range: NSRange)] {
        var result: [(name: String, type: String, defaultValue: String, range: NSRange)] = []
        var index = 0
        while index < units.count {
            guard units[index] == 0x3C else {
                index += 1
                continue
            }
            // `<name, type, default>` on one line.
            var end = index + 1
            var commas: [Int] = []
            var valid = true
            while end < units.count, units[end] != 0x3E {
                let unit = units[end]
                if unit == 0x3C || unit == 0x0A || unit == 0x0D {
                    valid = false
                    break
                }
                if unit == 0x2C, commas.count < 2 { commas.append(end) }
                end += 1
            }
            guard valid, end < units.count, commas.count == 2 else {
                index += 1
                continue
            }
            let name = String(decoding: units[(index + 1)..<commas[0]], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            let type = String(decoding: units[(commas[0] + 1)..<commas[1]], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            let value = String(decoding: units[(commas[1] + 1)..<end], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.contains(where: \.isLetter), name.allSatisfy({ $0.isLetter || $0.isNumber || " _-.".contains($0) }),
                  type.allSatisfy({ $0.isLetter || $0.isNumber || " _()".contains($0) }) else {
                index += 1
                continue
            }
            result.append((name, type, value, NSRange(location: index, length: end + 1 - index)))
            index = end + 1
        }
        return result
    }

    // MARK: Built-in templates

    /// A small set of templates for what people make most, in folders.
    public static let builtIn: [SQLServerTemplate] = [
        SQLServerTemplate(id: "create-database", title: "Create Database", folder: "Database",
                          summary: "Makes a database with the server’s default files, then sets its recovery model.", text: """
            CREATE DATABASE <database_name, sysname, sample_database>;
            GO
            ALTER DATABASE <database_name, sysname, sample_database> SET RECOVERY <recovery_model, , SIMPLE>;
            GO
            """, availability: .notAzureSQLDatabase),
        SQLServerTemplate(id: "create-table", title: "Create Table", folder: "Table",
                          summary: "Makes a table with an identity key, a text column and a creation time.", text: """
            CREATE TABLE <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
            (
                <key_column, sysname, id> int IDENTITY(1, 1) NOT NULL,
                <column_name, sysname, name> nvarchar(<column_length, int, 100>) NOT NULL,
                created_at datetime2(0) NOT NULL CONSTRAINT DF_<table_name, sysname, sample_table>_created_at DEFAULT SYSUTCDATETIME(),
                CONSTRAINT PK_<table_name, sysname, sample_table> PRIMARY KEY CLUSTERED (<key_column, sysname, id>)
            );
            """),
        SQLServerTemplate(id: "add-column", title: "Add Column", folder: "Table", summary: "Adds a column that may be NULL to a table.", text: """
            ALTER TABLE <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
            ADD <column_name, sysname, notes> <column_type, , nvarchar(400)> NULL;
            """),
        SQLServerTemplate(id: "create-temporal-table", title: "Create Temporal Table", folder: "Table",
                          summary: "Makes a table that keeps every earlier version of its rows in a history table.", text: """
            CREATE TABLE <schema_name, sysname, dbo>.<table_name, sysname, sample_versioned>
            (
                id int NOT NULL CONSTRAINT PK_<table_name, sysname, sample_versioned> PRIMARY KEY CLUSTERED,
                name nvarchar(100) NOT NULL,
                valid_from datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
                valid_to datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
                PERIOD FOR SYSTEM_TIME (valid_from, valid_to)
            )
            WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = <schema_name, sysname, dbo>.<history_table, sysname, sample_versioned_history>));
            """),
        SQLServerTemplate(id: "create-ledger-table", title: "Create Ledger Table", folder: "Table",
                          summary: "Makes an updatable ledger table, whose changes can be verified.", text: """
            CREATE TABLE <schema_name, sysname, dbo>.<table_name, sysname, sample_ledger>
            (
                id int NOT NULL CONSTRAINT PK_<table_name, sysname, sample_ledger> PRIMARY KEY,
                amount decimal(18, 2) NOT NULL
            )
            WITH (SYSTEM_VERSIONING = ON, LEDGER = ON);
            """, minimumMajorVersion: 16),
        SQLServerTemplate(id: "create-graph-tables", title: "Create Node and Edge Tables", folder: "Graph",
                          summary: "Makes a node table and an edge table that connects its rows.", text: """
            CREATE TABLE <schema_name, sysname, dbo>.<node_table, sysname, person>
            (
                id int NOT NULL PRIMARY KEY,
                name nvarchar(100) NOT NULL
            ) AS NODE;

            CREATE TABLE <schema_name, sysname, dbo>.<edge_table, sysname, knows>
            (
                since date NULL
            ) AS EDGE;
            """),
        SQLServerTemplate(id: "create-index", title: "Create Index", folder: "Index", summary: "Adds a nonclustered index with included columns.", text: """
            CREATE NONCLUSTERED INDEX <index_name, sysname, IX_sample_table_name>
            ON <schema_name, sysname, dbo>.<table_name, sysname, sample_table> (<key_columns, , name>)
            INCLUDE (<included_columns, , created_at>);
            """),
        SQLServerTemplate(id: "create-filtered-index", title: "Create Filtered Index", folder: "Index",
                          summary: "Adds an index over only the rows a condition picks.", text: """
            CREATE NONCLUSTERED INDEX <index_name, sysname, IX_sample_table_named>
            ON <schema_name, sysname, dbo>.<table_name, sysname, sample_table> (<key_columns, , name>)
            WHERE <filter, , name IS NOT NULL>;
            """),
        SQLServerTemplate(id: "create-columnstore-index", title: "Create Columnstore Index", folder: "Index",
                          summary: "Adds a nonclustered columnstore index for queries that scan many rows.", text: """
            CREATE NONCLUSTERED COLUMNSTORE INDEX <index_name, sysname, NCCI_sample_table>
            ON <schema_name, sysname, dbo>.<table_name, sysname, sample_table> (<columns, , id, name, created_at>);
            """),
        SQLServerTemplate(id: "rebuild-index", title: "Rebuild Indexes", folder: "Index", summary: "Rebuilds a table’s indexes, or one of them.", text: """
            ALTER INDEX <index_name, sysname, ALL> ON <schema_name, sysname, dbo>.<table_name, sysname, sample_table> REBUILD;
            """),
        SQLServerTemplate(id: "update-statistics", title: "Update Statistics", folder: "Statistics",
                          summary: "Updates a table’s statistics from every row.", text: """
            UPDATE STATISTICS <schema_name, sysname, dbo>.<table_name, sysname, sample_table> WITH FULLSCAN;
            """),
        SQLServerTemplate(id: "create-procedure", title: "Create Procedure", folder: "Stored Procedure",
                          summary: "Makes (or changes) a procedure that reads rows by a parameter.", text: """
            CREATE OR ALTER PROCEDURE <schema_name, sysname, dbo>.<procedure_name, sysname, usp_sample>
                @<parameter_name, sysname, id> <parameter_type, , int>
            AS
            BEGIN
                SET NOCOUNT ON;

                SELECT <columns, , *>
                FROM <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
                WHERE <key_column, sysname, id> = @<parameter_name, sysname, id>;
            END;
            """),
        SQLServerTemplate(id: "create-scalar-function", title: "Create Scalar Function", folder: "Function",
                          summary: "Makes (or changes) a function that returns one value.", text: """
            CREATE OR ALTER FUNCTION <schema_name, sysname, dbo>.<function_name, sysname, fn_double>
            (
                @<parameter_name, sysname, value> <parameter_type, , int>
            )
            RETURNS <return_type, , int>
            AS
            BEGIN
                RETURN @<parameter_name, sysname, value> * 2;
            END;
            """),
        SQLServerTemplate(id: "create-inline-function", title: "Create Inline Table Function", folder: "Function",
                          summary: "Makes (or changes) a function that returns a query’s rows.", text: """
            CREATE OR ALTER FUNCTION <schema_name, sysname, dbo>.<function_name, sysname, fn_rows_from>
            (
                @<parameter_name, sysname, minimum> <parameter_type, , int>
            )
            RETURNS TABLE
            AS
            RETURN
            (
                SELECT <columns, , *>
                FROM <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
                WHERE <key_column, sysname, id> >= @<parameter_name, sysname, minimum>
            );
            """),
        SQLServerTemplate(id: "create-table-function", title: "Create Multi-Statement Table Function", folder: "Function",
                          summary: "Makes (or changes) a function that fills a table variable and returns it.", text: """
            CREATE OR ALTER FUNCTION <schema_name, sysname, dbo>.<function_name, sysname, fn_totals>
            (
                @<parameter_name, sysname, minimum> <parameter_type, , int>
            )
            RETURNS @result TABLE
            (
                id int NOT NULL,
                total decimal(18, 2) NULL
            )
            AS
            BEGIN
                INSERT INTO @result (id, total)
                SELECT <key_column, sysname, id>, <total_column, sysname, total>
                FROM <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
                WHERE <key_column, sysname, id> >= @<parameter_name, sysname, minimum>;

                RETURN;
            END;
            """),
        SQLServerTemplate(id: "create-view", title: "Create View", folder: "View", summary: "Makes (or changes) a view over a table.", text: """
            CREATE OR ALTER VIEW <schema_name, sysname, dbo>.<view_name, sysname, v_sample>
            AS
            SELECT <columns, , *>
            FROM <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
            WHERE <condition, , 1 = 1>;
            """),
        SQLServerTemplate(id: "create-dml-trigger", title: "Create Trigger", folder: "Trigger",
                          summary: "Makes (or changes) a trigger that stamps the rows a statement changes.", text: """
            CREATE OR ALTER TRIGGER <schema_name, sysname, dbo>.<trigger_name, sysname, tr_sample_table_modified>
            ON <schema_name, sysname, dbo>.<table_name, sysname, sample_table>
            AFTER INSERT, UPDATE
            AS
            BEGIN
                SET NOCOUNT ON;
                IF NOT EXISTS (SELECT 1 FROM inserted)
                    RETURN;

                UPDATE t
                SET <modified_column, sysname, modified_at> = SYSUTCDATETIME()
                FROM <schema_name, sysname, dbo>.<table_name, sysname, sample_table> AS t
                JOIN inserted AS i ON i.<key_column, sysname, id> = t.<key_column, sysname, id>;
            END;
            """),
        SQLServerTemplate(id: "create-ddl-trigger", title: "Create Database Trigger", folder: "Trigger",
                          summary: "Makes (or changes) a trigger that notes changes to the database’s tables.", text: """
            CREATE OR ALTER TRIGGER <trigger_name, sysname, tr_table_changes>
            ON DATABASE
            FOR <events, , CREATE_TABLE, ALTER_TABLE, DROP_TABLE>
            AS
            BEGIN
                SET NOCOUNT ON;
                DECLARE @event xml = EVENTDATA();
                PRINT CONCAT(N'Changed: ', @event.value(N'(/EVENT_INSTANCE/ObjectName)[1]', N'nvarchar(256)'));
            END;
            """),
        SQLServerTemplate(id: "create-schema", title: "Create Schema", folder: "Schema", summary: "Makes a schema with an owner.", text: """
            CREATE SCHEMA <schema_name, sysname, sales> AUTHORIZATION <owner_name, sysname, dbo>;
            """),
        SQLServerTemplate(id: "create-sequence", title: "Create Sequence", folder: "Sequence", summary: "Makes a sequence of numbers.", text: """
            CREATE SEQUENCE <schema_name, sysname, dbo>.<sequence_name, sysname, sample_sequence>
                AS bigint
                START WITH <start_value, bigint, 1>
                INCREMENT BY <increment, bigint, 1>
                NO CYCLE;
            """),
        SQLServerTemplate(id: "create-synonym", title: "Create Synonym", folder: "Synonym", summary: "Gives an object another name.", text: """
            CREATE SYNONYM <schema_name, sysname, dbo>.<synonym_name, sysname, sample_synonym> FOR <target_object, , dbo.sample_table>;
            """),
        SQLServerTemplate(id: "create-login-and-user", title: "Create Login and User", folder: "Security",
                          summary: "Makes a SQL login, and a user for it in a database.", text: """
            CREATE LOGIN <login_name, sysname, sample_login>
                WITH PASSWORD = N'<password, sysname, Change-This-Passw0rd!>', CHECK_POLICY = ON;
            GO
            USE <database_name, sysname, sample_database>;
            GO
            CREATE USER <user_name, sysname, sample_login> FOR LOGIN <login_name, sysname, sample_login>
                WITH DEFAULT_SCHEMA = <schema_name, sysname, dbo>;
            GO
            """, availability: .notAzureSQLDatabase),
        SQLServerTemplate(id: "create-contained-user", title: "Create User with a Password", folder: "Security",
                          summary: "Makes a user who signs in to the database itself, without a login.", text: """
            CREATE USER <user_name, sysname, sample_user>
                WITH PASSWORD = N'<password, sysname, Change-This-Passw0rd!>', DEFAULT_SCHEMA = <schema_name, sysname, dbo>;
            """, availability: .azureSQLDatabaseOrContained),
        SQLServerTemplate(id: "create-role", title: "Create Role", folder: "Security",
                          summary: "Makes a database role that reads a schema, and adds a member to it.", text: """
            CREATE ROLE <role_name, sysname, sample_readers>;
            GRANT SELECT ON SCHEMA::<schema_name, sysname, dbo> TO <role_name, sysname, sample_readers>;
            ALTER ROLE <role_name, sysname, sample_readers> ADD MEMBER <member_name, sysname, sample_user>;
            """),
        SQLServerTemplate(id: "backup-database", title: "Back Up Database", folder: "Backup",
                          summary: "Makes a full copy-only backup with checksums, to a file on the server.", text: """
            BACKUP DATABASE <database_name, sysname, sample_database>
            TO DISK = N'<backup_file, nvarchar(4000), sample_database.bak>'
            WITH COPY_ONLY, CHECKSUM, STATS = 10;
            """, availability: .notAzureSQLDatabase),
        SQLServerTemplate(id: "restore-database", title: "Restore Database", folder: "Backup",
                          summary: "Restores a backup as a database, moving its files.", text: """
            RESTORE DATABASE <database_name, sysname, sample_database_copy>
            FROM DISK = N'<backup_file, nvarchar(4000), sample_database.bak>'
            WITH MOVE N'<data_file_name, sysname, sample_database>' TO N'<data_file_path, nvarchar(4000), /var/opt/mssql/data/sample_database_copy.mdf>',
                MOVE N'<log_file_name, sysname, sample_database_log>' TO N'<log_file_path, nvarchar(4000), /var/opt/mssql/data/sample_database_copy_log.ldf>',
                RECOVERY, STATS = 10;
            """, availability: .notAzureSQLDatabase),
        SQLServerTemplate(id: "add-description", title: "Add Description", folder: "Extended Property",
                          summary: "Describes a table with an MS_Description extended property.", text: """
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description',
                @value = N'<description, nvarchar(4000), What this table holds.>',
                @level0type = N'SCHEMA', @level0name = N'<schema_name, sysname, dbo>',
                @level1type = N'TABLE', @level1name = N'<table_name, sysname, sample_table>';
            """),
        SQLServerTemplate(id: "turn-on-query-store", title: "Turn On Query Store", folder: "Query Store",
                          summary: "Turns Query Store on for the current database, capturing queries as they run.", text: """
            ALTER DATABASE CURRENT SET QUERY_STORE = ON;
            ALTER DATABASE CURRENT SET QUERY_STORE (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = <capture_mode, , AUTO>);
            """),
    ]
}
