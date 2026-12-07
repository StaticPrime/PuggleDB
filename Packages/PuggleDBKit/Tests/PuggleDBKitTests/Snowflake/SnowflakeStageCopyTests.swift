import Foundation
import Testing
@testable import PuggleDBKit

/// COPY INTO a table from a stage and into a stage from a table or a query, what each returns read as each file's
/// result, and the SELECT that previews a staged file.
@Suite("Snowflake stage copies")
struct SnowflakeStageCopyTests {
    typealias Server = SnowflakeScriptedServer

    static let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
    static let raw = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW")

    @Test("COPY INTO a table names the files or a pattern, the file format, the options given and a check")
    func loadSQL() {
        var copy = SnowflakeCopyIntoTable(table: Self.orders, source: SnowflakeStageLocation.named(Self.raw).at("2024/"))
        #expect(copy.sql == "COPY INTO SHOP.PUBLIC.ORDERS\n  FROM @SHOP.PUBLIC.RAW/2024/")
        copy.files = ["a.csv", "it's.csv"]
        copy.fileFormat = .named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT"))
        copy.options = ["ON_ERROR": "skip_file", "MATCH_BY_COLUMN_NAME": "case_insensitive", "PURGE": "true", "FORCE": "false", "SIZE_LIMIT": ""]
        #expect(copy.problem == nil)
        #expect(copy.sql == """
            COPY INTO SHOP.PUBLIC.ORDERS
              FROM @SHOP.PUBLIC.RAW/2024/
              FILES = ('a.csv', 'it''s.csv')
              FILE_FORMAT = (FORMAT_NAME = 'SHOP.PUBLIC.CSV_FORMAT')
              ON_ERROR = SKIP_FILE MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE PURGE = TRUE FORCE = FALSE
            """)
        copy.validation = .errors
        #expect(copy.problem == "A check loads nothing, so it can’t remove the files it reads (PURGE).")
        copy.options = ["ON_ERROR": "SKIP_FILE_3"]
        copy.files = []
        copy.pattern = #".*[.]csv"#
        copy.fileFormat = .inline(SnowflakeFileFormatSettings(type: .csv, values: ["SKIP_HEADER": "1"]))
        copy.validation = .rows(10)
        #expect(copy.sql == """
            COPY INTO SHOP.PUBLIC.ORDERS
              FROM @SHOP.PUBLIC.RAW/2024/
              PATTERN = '.*[.]csv'
              FILE_FORMAT = (TYPE = CSV SKIP_HEADER = 1)
              ON_ERROR = SKIP_FILE_3
              VALIDATION_MODE = RETURN_10_ROWS
            """)
        copy.options = ["ON_ERROR": "SKIP_FILES"]
        #expect(copy.problem?.hasPrefix("ON_ERROR is") == true)
        copy.options = [:]
        copy.files = Array(repeating: "x.csv", count: 1001)
        #expect(copy.problem == "COPY names at most 1,000 files: choose fewer, or a pattern.")
        #expect(SnowflakeStageDraft.onErrorSQL("'skip_file_5%'") == "'SKIP_FILE_5%'" && SnowflakeStageDraft.onErrorSQL("SKIP_FILE_0") == nil)
    }

    @Test("COPY INTO a stage from a table or a query, partitioned or in one file, always listing each file it writes")
    func unloadSQL() {
        var copy = SnowflakeCopyIntoStage(target: SnowflakeStageLocation.named(Self.raw).at("exports/orders_"), source: .table(Self.orders))
        #expect(copy.sql == "COPY INTO @SHOP.PUBLIC.RAW/exports/orders_\n  FROM SHOP.PUBLIC.ORDERS\n  DETAILED_OUTPUT = TRUE")
        copy.fileFormat = .inline(SnowflakeFileFormatSettings(type: .csv, values: ["COMPRESSION": "GZIP"]))
        copy.header = true
        copy.single = true
        copy.maxFileSize = 104_857_600
        copy.overwrite = true
        #expect(copy.problem == nil)
        #expect(copy.sql == """
            COPY INTO @SHOP.PUBLIC.RAW/exports/orders_
              FROM SHOP.PUBLIC.ORDERS
              FILE_FORMAT = (TYPE = CSV COMPRESSION = GZIP)
              OVERWRITE = TRUE SINGLE = TRUE MAX_FILE_SIZE = 104857600 DETAILED_OUTPUT = TRUE
              HEADER = TRUE
            """)
        copy.partitionBy = "TO_VARCHAR(PLACED, 'YYYY')"
        #expect(copy.problem == "Partitioned rows go in several files, so they can’t go in a single one.")
        copy = SnowflakeCopyIntoStage(target: SnowflakeStageLocation(.user, path: "out/"), source: .query("SELECT * FROM SHOP.PUBLIC.ORDERS;\n"))
        copy.partitionBy = "TO_VARCHAR(PLACED, 'YYYY')"
        copy.fileFormat = .inline(SnowflakeFileFormatSettings(type: .parquet))
        copy.includeQueryID = true
        #expect(copy.sql == """
            COPY INTO @~/out/
              FROM (SELECT * FROM SHOP.PUBLIC.ORDERS)
              PARTITION BY (TO_VARCHAR(PLACED, 'YYYY'))
              FILE_FORMAT = (TYPE = PARQUET)
              INCLUDE_QUERY_ID = TRUE DETAILED_OUTPUT = TRUE
            """)
        copy.fileFormat = .inline(SnowflakeFileFormatSettings(type: .avro))
        #expect(copy.problem == "COPY INTO a stage writes CSV, JSON or Parquet files.")
        copy.source = .query("  ")
        #expect(copy.problem == "Type the query whose rows go in the files.")
    }

    @Test("A load's results: each file's status, rows, errors and its first error, in a sentence too")
    func loadResults() {
        let columns = ["file", "status", "rows_parsed", "rows_loaded", "error_limit", "errors_seen", "first_error", "first_error_line",
                       "first_error_character", "first_error_column_name"]
        let result = SnowflakeCopyResult(columns: columns, rows: [
            ["raw/2024/a.csv", "LOADED", "1000", "1000", "1", "0", nil, nil, nil, nil],
            ["raw/2024/b.csv", "LOAD_FAILED", "12", "0", "1", "1", "Numeric value 'x' is not recognized", "3", "8", #""ORDERS"["TOTAL":3]"#],
            ["raw/2024/c.csv", "PARTIALLY_LOADED", "10", "9", "10", "1", "too long", "2", "1", nil],
        ])
        #expect(result.kind == .load && result.files.count == 3)
        #expect(result.files[1].statusText == "Failed" && result.files[1].firstErrorLine == 3 && result.files[1].firstErrorColumn == #""ORDERS"["TOTAL":3]"#)
        #expect(result.files[2].succeeded && result.files[2].statusText == "Partly loaded" && !result.files[1].succeeded)
        #expect(result.summary == "3 files: 2 loaded (1,009 rows), 1 failed.")
        let none = SnowflakeCopyResult(columns: ["status"], rows: [["Copy executed with 0 files processed."]])
        #expect(none.kind == .message && none.summary == "Copy executed with 0 files processed.")
        #expect(SnowflakeCopyResult(columns: [], rows: []).kind == .message && SnowflakeCopyResult(columns: [], rows: []).summary == "Nothing was copied.")
    }

    @Test("An unload's results list each file written; a check's, its errors or the rows it would load")
    func otherResults() {
        let unload = SnowflakeCopyResult(columns: ["FILE_NAME", "FILE_SIZE", "ROW_COUNT"], rows: [["exports/data_0_0_0.csv.gz", "2048", "100"],
                                                                                                  ["exports/data_0_1_0.csv.gz", "1024", "50"]])
        #expect(unload.kind == .unload && unload.files.map(\.rows) == [100, 50] && unload.files[0].size == 2048 && unload.files[0].statusText == "Written")
        #expect(unload.summary == "2 files written (150 rows, 3 KB).")
        let totals = SnowflakeCopyResult(columns: ["rows_unloaded", "input_bytes", "output_bytes"], rows: [["7", "100", "2048"]])
        #expect(totals.kind == .unload && totals.rowsUnloaded == 7 && totals.summary == "7 rows unloaded, 2 KB.")
        let errors = SnowflakeCopyResult(columns: ["ERROR", "FILE", "LINE", "CHARACTER", "BYTE_OFFSET", "CATEGORY", "CODE", "SQL_STATE", "COLUMN_NAME",
                                                   "ROW_NUMBER", "ROW_START_LINE", "REJECTED_RECORD"],
                                         rows: [["Numeric value 'x' is not recognized", "a.csv", "3", "8", "40", "conversion", "100038", "22018", "TOTAL", "2", "3", "2,x"]])
        #expect(errors.kind == .errors && errors.errors.first?.rejectedRecord == "2,x" && errors.errors.first?.line == 3)
        #expect(errors.summary == "1 error found; nothing was loaded.")
        #expect(SnowflakeCopyResult(columns: ["ERROR", "FILE", "CATEGORY"], rows: []).summary == "No errors found: the files would load.")
        let rows = SnowflakeCopyResult(columns: ["ID", "TOTAL"], rows: [["1", "2.50"]])
        #expect(rows.kind == .rows && rows.summary == "1 row as they would be loaded; nothing was loaded.")
    }

    @Test("A staged file's preview selects its first columns with a named format, or its records whole; a path SQL can't hold goes by a pattern")
    func previewSQL() {
        let file = SnowflakeStageLocation.named(Self.raw).at("2024/a.csv")
        let format = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT")
        #expect(SnowflakeStagePreview.sql(file, format: format, columns: 3) == """
            SELECT METADATA$FILE_ROW_NUMBER AS ROW_NUMBER, $1, $2, $3
            FROM @SHOP.PUBLIC.RAW/2024/a.csv (FILE_FORMAT => 'SHOP.PUBLIC.CSV_FORMAT')
            LIMIT 100
            """)
        #expect(SnowflakeStagePreview.sql(file, format: nil, semiStructured: true, rows: 5)
                == "SELECT METADATA$FILE_ROW_NUMBER AS ROW_NUMBER, $1\nFROM @SHOP.PUBLIC.RAW/2024/a.csv\nLIMIT 5")
        #expect(SnowflakeStagePreview.sql(SnowflakeStageLocation(.user, path: "my files/a b.csv"), format: nil, columns: 1)
                == "SELECT METADATA$FILE_ROW_NUMBER AS ROW_NUMBER, $1\nFROM @~ (PATTERN => '.*my files/a b[.]csv')\nLIMIT 100")
    }

    @Test("A load's results come back from the account as COPY returns them, each file a row")
    func scriptedLoad() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("USE DATABASE ") {
                return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4310,
                                   extra: ["finalDatabaseName": "SHOP"])
            }
            guard sql.hasPrefix("COPY INTO") else { return Server.failure("001003", "SQL compilation error: unexpected statement") }
            let text = ["file", "status", "first_error", "first_error_column_name"]
            let numbers = ["rows_parsed", "rows_loaded", "error_limit", "errors_seen", "first_error_line", "first_error_character"]
            return Server.rows(text.prefix(2).map { Server.column($0, "text") } + numbers.prefix(4).map { Server.column($0, "fixed", precision: 38, scale: 0) }
                + [Server.column("first_error", "text")] + numbers.suffix(2).map { Server.column($0, "fixed", precision: 38, scale: 0) }
                + [Server.column("first_error_column_name", "text")],
                               [["raw/a.csv", "LOADED", "2", "2", "1", "0", nil, nil, nil, nil]], type: 0x3000)
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let copy = SnowflakeCopyIntoTable(table: Self.orders, source: .named(Self.raw))
        let result = try await session.query(copy.sql, in: "SHOP")
        let parsed = SnowflakeCopyResult(columns: result.columns.map(\.name), rows: result.rows)
        #expect(parsed.kind == .load && parsed.files.first?.rows == 2 && parsed.summary == "1 file: 1 loaded (2 rows).")
        await session.disconnect()
    }
}
