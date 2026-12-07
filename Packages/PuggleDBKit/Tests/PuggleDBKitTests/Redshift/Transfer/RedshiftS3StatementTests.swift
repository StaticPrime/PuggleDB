import Foundation
import Testing
@testable import PuggleDBKit

/// COPY from Amazon S3 and UNLOAD to it: the exact statements, authorized by an IAM role and never by keys, every text a
/// literal of Redshift's, and what Redshift says after them.
@Suite("Redshift COPY and UNLOAD")
struct RedshiftS3StatementTests {
    private static let dialect = RedshiftTransferTest.dialect
    private static let table = RedshiftTransferTest.events
    private static let role = "arn:aws:iam::123456789012:role/RedshiftLoader"

    // MARK: Roles and secrets

    @Test("The role is IAM_ROLE default, one role's ARN or up to ten chained without spaces: catches a chain Redshift reads as one role")
    func roles() {
        #expect(RedshiftIAMRole.default.clause == "IAM_ROLE default")
        #expect(RedshiftIAMRole(text: " Default ") == .default && RedshiftIAMRole(text: "") == .default)
        let chained = RedshiftIAMRole(text: Self.role + ",\n arn:aws-cn:iam::210987654321:role/team/Reader")
        #expect(chained == .chain([Self.role, "arn:aws-cn:iam::210987654321:role/team/Reader"]))
        #expect(chained.clause == "IAM_ROLE 'arn:aws:iam::123456789012:role/RedshiftLoader,arn:aws-cn:iam::210987654321:role/team/Reader'")
        #expect(chained.problem == nil && RedshiftIAMRole(text: chained.text) == chained)
        #expect(RedshiftIAMRole.chain([]).problem == "Choose the IAM role Amazon Redshift works as, or its default role.")
        #expect(RedshiftIAMRole.chain(Array(repeating: Self.role, count: 11)).problem == "Amazon Redshift chains at most 10 IAM roles, and there are 11.")
        for wrong in ["arn:aws:iam::12345678901:role/a", "arn:aws:iam::123456789012:user/a", "arn:aws:s3:::bucket", "arn:aws:iam::123456789012:role/",
                      "arn:aws:iam::123456789012:role/a'b", "role/a"] {
            #expect(RedshiftIAMRole.chain([wrong]).problem?.hasSuffix("isn’t an IAM role’s ARN, which reads arn:aws:iam::123456789012:role/name.") == true, "\(wrong)")
        }
    }

    @Test("Text that looks like an AWS access key, or names a secret key or a session token, is refused wherever it's typed: catches keys reaching a statement, the history or a log")
    func secrets() {
        #expect(RedshiftS3Secrets.problem(in: "AKIAIOSFODNN7EXAMPLE") != nil)
        #expect(RedshiftS3Secrets.problem(in: "s3://bucket/ASIAIOSFODNN7EXAMPLE/") != nil)
        #expect(RedshiftS3Secrets.problem(in: "aws_access_key_id=x;aws_secret_access_key=y") != nil)
        #expect(RedshiftS3Secrets.problem(in: "SESSION_TOKEN 'x'") != nil && RedshiftS3Secrets.problem(in: "master_symmetric_key") != nil)
        #expect(RedshiftS3Secrets.problem(in: "s3://bucket/AKIAIOSFODNN7EXAMPLEX/") == nil)
        #expect(RedshiftS3Secrets.problem(in: "s3://bucket/data/2024/") == nil && RedshiftS3Secrets.problem(in: Self.role) == nil)
        #expect(RedshiftS3Secrets.problem(in: "AKIA") == nil)
        var copy = RedshiftCopyStatement(table: Self.table)
        copy.source = "s3://bucket/data/"
        copy.role = .chain(["AKIAIOSFODNN7EXAMPLE"])
        #expect(copy.problems().first?.hasPrefix("That looks like an AWS key or token. PuggleDB writes COPY and UNLOAD with an IAM role only") == true)
        #expect(throws: TransferError.self) { _ = try copy.sql(dialect: Self.dialect) }
        var unload = RedshiftUnloadStatement(query: "SELECT 1")
        unload.destination = "s3://bucket/out/"
        unload.encryption = .kmsKey("aws_secret_access_key=abc")
        #expect(unload.problems().first?.hasPrefix("That looks like an AWS key or token.") == true)
    }

    // MARK: COPY

    @Test("COPY from CSV: the table and columns, the S3 path and the role, then the format, compression and options, a clause a line")
    func copyCSV() throws {
        var copy = RedshiftCopyStatement(table: Self.table)
        copy.columns = ["id", "note"]
        copy.source = "s3://my-bucket/events/2024/"
        copy.role = .chain([Self.role])
        copy.format = .csv(delimiter: ";", quote: "'")
        copy.compression = .gzip
        copy.region = "us-west-2"
        copy.ignoreHeader = 1
        copy.dateFormat = "auto"
        copy.timeFormat = "YYYY-MM-DD HH:MI:SS"
        copy.nullAs = #"\N"#
        copy.emptyAsNull = true
        copy.invalidCharacterReplacement = "?"
        copy.truncatesColumns = true
        copy.maxErrors = 10
        copy.compressionUpdate = false
        copy.statisticsUpdate = true
        #expect(try copy.sql(dialect: Self.dialect) == "COPY " + RedshiftTransferTest.name(Self.table) + " (" + RedshiftTransferTest.columns("id", "note") + ")\n" + """
            FROM 's3://my-bucket/events/2024/'
            IAM_ROLE 'arn:aws:iam::123456789012:role/RedshiftLoader'
            FORMAT AS CSV QUOTE AS ''''
            DELIMITER ';'
            GZIP
            REGION 'us-west-2'
            IGNOREHEADER 1
            DATEFORMAT 'auto'
            TIMEFORMAT 'YYYY-MM-DD HH:MI:SS'
            NULL AS '\\\\N'
            EMPTYASNULL
            ACCEPTINVCHARS AS '?'
            TRUNCATECOLUMNS
            MAXERROR 10
            COMPUPDATE OFF
            STATUPDATE ON
            """)
    }

    @Test("COPY's other formats: delimited text with a tab, fixed widths, JSON and Avro paths, Parquet and ORC, and a manifest")
    func copyFormats() throws {
        func sql(_ format: RedshiftCopyStatement.Format, configure: (inout RedshiftCopyStatement) -> Void = { _ in }) throws -> String {
            var copy = RedshiftCopyStatement(table: Self.table)
            copy.source = "s3://my-bucket/in/"
            copy.format = format
            configure(&copy)
            return try copy.sql(dialect: Self.dialect)
        }
        let head = "COPY " + RedshiftTransferTest.name(Self.table) + "\nFROM 's3://my-bucket/in/'\nIAM_ROLE default\n"
        #expect(try sql(.csv()) == head + "FORMAT AS CSV")
        #expect(try sql(.delimited("\t"), configure: { $0.escape = true; $0.removesQuotes = true }) == head + "DELIMITER '\\t'\nREMOVEQUOTES\nESCAPE")
        #expect(try sql(.delimited("")) == head + "DELIMITER '|'")
        #expect(try sql(.delimited("\\")) == head + "DELIMITER '\\\\'")
        #expect(try sql(.fixedWidth("id:8,name:20"), configure: { $0.encoding = .utf16LE }) == head + "FIXEDWIDTH 'id:8,name:20'\nENCODING UTF16LE")
        #expect(try sql(.json("auto ignorecase"), configure: { $0.compression = .zstd }) == head + "FORMAT AS JSON 'auto ignorecase'\nZSTD")
        #expect(try sql(.json("s3://my-bucket/paths.json")) == head + "FORMAT AS JSON 's3://my-bucket/paths.json'")
        #expect(try sql(.avro("auto")) == head + "FORMAT AS AVRO 'auto'")
        #expect(try sql(.parquet, configure: { $0.serializesToJSON = true; $0.explicitIDs = true }) == head + "FORMAT AS PARQUET\nEXPLICIT_IDS\nSERIALIZETOJSON")
        #expect(try sql(.orc, configure: { $0.usesManifest = true; $0.source = "s3://my-bucket/in.manifest" })
            == "COPY " + RedshiftTransferTest.name(Self.table) + "\nFROM 's3://my-bucket/in.manifest'\nIAM_ROLE default\nFORMAT AS ORC\nMANIFEST")
        #expect(try sql(.csv(), configure: { $0.noLoad = true; $0.fillRecord = true; $0.trimsBlanks = true; $0.blanksAsNull = true })
            == head + "FORMAT AS CSV\nBLANKSASNULL\nFILLRECORD\nTRIMBLANKS\nNOLOAD")
    }

    @Test("COPY refuses what Redshift would: options a format doesn't take, compression of columnar files, a bad path, region or count")
    func copyProblems() {
        func problems(_ configure: (inout RedshiftCopyStatement) -> Void) -> [String] {
            var copy = RedshiftCopyStatement(table: Self.table)
            copy.source = "s3://my-bucket/in/"
            configure(&copy)
            return copy.problems()
        }
        #expect(problems { _ in }.isEmpty)
        #expect(problems { $0.format = .parquet; $0.ignoreHeader = 1; $0.dateFormat = "auto" } == ["COPY from Parquet takes none of these: IGNOREHEADER, DATEFORMAT."])
        #expect(problems { $0.format = .orc; $0.compression = .gzip } == ["ORC files are compressed inside, so COPY takes no compression for them."])
        #expect(problems { $0.format = .json("auto"); $0.nullAs = ""; $0.fillRecord = true } == ["COPY from JSON takes none of these: NULL AS, FILLRECORD."])
        #expect(problems { $0.format = .csv(); $0.removesQuotes = true } == ["COPY from CSV takes none of these: REMOVEQUOTES."])
        #expect(problems { $0.format = .json("everything") } == ["JSON loads with auto, auto ignorecase, noshred, or a JSONPaths file’s Amazon S3 path."])
        #expect(problems { $0.format = .avro("noshred") } == ["Avro loads with auto, auto ignorecase, or a JSONPaths file’s Amazon S3 path."])
        #expect(problems { $0.format = .csv(delimiter: ",", quote: ",") } == ["A CSV file’s quote and delimiter can’t be the same character."])
        #expect(problems { $0.format = .csv(delimiter: "ab") } == ["A CSV file’s delimiter is one character, such as a comma or a tab."])
        #expect(problems { $0.format = .fixedWidth("id:8,name") } == ["Give each column’s width as name:width, separated by commas: id:8,name:20."])
        #expect(problems { $0.source = "https://my-bucket.example/in/" }.first?.hasPrefix("Give the files’ Amazon S3 path, starting s3://") == true)
        #expect(problems { $0.region = "Mars" } == ["“Mars” isn’t an AWS Region’s name, such as us-east-1."])
        #expect(problems { $0.maxErrors = 100_001 } == ["MAXERROR is from 0 to 100,000."])
        #expect(problems { $0.format = .parquet; $0.encoding = .utf16 } == ["Only text files take an encoding: Parquet files are UTF-8."])
        #expect(problems { $0.serializesToJSON = true } == ["SERIALIZETOJSON is for Parquet and ORC files."])
        #expect(problems { $0.invalidCharacterReplacement = "é" } == ["ACCEPTINVCHARS replaces with one ASCII character, such as ?."])
        #expect(problems { $0.table.name = "" } == ["Choose the table to load."])
    }

    // MARK: UNLOAD

    @Test("UNLOAD's query is one string literal, its quotes and backslashes doubled and its semicolon left off: catches a query that ends the literal early")
    func unloadCSV() throws {
        var unload = RedshiftUnloadStatement(query: #"SELECT * FROM "public"."events" WHERE note = 'it''s' AND path LIKE 'C:\\%';  "#)
        unload.destination = "s3://my-bucket/out/events_"
        unload.role = .chain([Self.role])
        unload.header = true
        unload.delimiter = "|"
        unload.nullAs = "NULL"
        unload.compression = .gzip
        unload.overwrite = .allowOverwrite
        unload.parallel = false
        unload.maxFileSizeMB = 256
        unload.manifest = .verbose
        unload.fileExtension = "csv.gz"
        #expect(try unload.sql(dialect: Self.dialect) == #"""
            UNLOAD ('SELECT * FROM "public"."events" WHERE note = ''it''''s'' AND path LIKE ''C:\\\\%''')
            TO 's3://my-bucket/out/events_'
            IAM_ROLE 'arn:aws:iam::123456789012:role/RedshiftLoader'
            FORMAT AS CSV
            MANIFEST VERBOSE
            HEADER
            DELIMITER AS '|'
            NULL AS 'NULL'
            GZIP
            ALLOWOVERWRITE
            PARALLEL OFF
            MAXFILESIZE 256 MB
            EXTENSION 'csv.gz'
            """#)
    }

    @Test("UNLOAD to Parquet partitioned by columns, cleaning the path first and encrypted with a KMS key; text with quotes and escapes")
    func unloadOthers() throws {
        var parquet = RedshiftUnloadStatement(query: "SELECT day, total FROM sales")
        parquet.destination = "s3://my-bucket/sales/"
        parquet.format = .parquet
        parquet.partitionColumns = ["day"]
        parquet.includesPartitionColumns = true
        parquet.overwrite = .cleanPath
        parquet.encryption = .kmsKey("1234abcd-12ab-34cd-56ef-1234567890ab")
        parquet.region = "eu-west-1"
        #expect(try parquet.sql(dialect: Self.dialect) == """
            UNLOAD ('SELECT day, total FROM sales')
            TO 's3://my-bucket/sales/'
            IAM_ROLE default
            FORMAT AS PARQUET
            PARTITION BY (\(Self.dialect.quoteIdentifier("day"))) INCLUDE
            KMS_KEY_ID '1234abcd-12ab-34cd-56ef-1234567890ab' ENCRYPTED
            CLEANPATH
            REGION 'eu-west-1'
            """)
        var text = RedshiftUnloadStatement(query: "SELECT 1")
        text.destination = "s3://my-bucket/one/"
        text.format = .text
        text.addsQuotes = true
        text.escape = true
        text.delimiter = "\t"
        text.encryption = .bucketKey
        text.compression = .zstd
        #expect(try text.sql(dialect: Self.dialect) == "UNLOAD ('SELECT 1')\nTO 's3://my-bucket/one/'\nIAM_ROLE default\nDELIMITER AS '\\t'\nADDQUOTES\nESCAPE\nENCRYPTED AUTO\nZSTD")
    }

    @Test("UNLOAD refuses what Redshift would: an outer LIMIT, options a format doesn't take, a file size out of range")
    func unloadProblems() {
        func problems(_ query: String = "SELECT 1", _ configure: (inout RedshiftUnloadStatement) -> Void = { _ in }) -> [String] {
            var unload = RedshiftUnloadStatement(query: query)
            unload.destination = "s3://my-bucket/out/"
            configure(&unload)
            return unload.problems()
        }
        #expect(problems().isEmpty)
        #expect(problems("SELECT * FROM t ORDER BY 1 LIMIT 10;") == ["UNLOAD takes no LIMIT on its outer SELECT: put the query in a subquery, as in SELECT * FROM (SELECT … LIMIT 10)."])
        #expect(problems("SELECT * FROM (SELECT * FROM t LIMIT 10)").isEmpty)
        #expect(problems("SELECT 'LIMIT 1', \"limit\" FROM t -- LIMIT 2\n/* LIMIT 3 */").isEmpty)
        #expect(problems(" ;\n") == ["Write the query whose rows go to Amazon S3."])
        #expect(problems { $0.format = .parquet; $0.header = true; $0.compression = .gzip } == ["UNLOAD to Parquet takes none of these: HEADER, GZIP."])
        #expect(problems { $0.format = .json; $0.nullAs = "" } == ["UNLOAD to JSON takes none of these: NULL AS."])
        #expect(problems { $0.format = .csv; $0.addsQuotes = true; $0.escape = true } == ["UNLOAD to CSV takes none of these: ADDQUOTES, ESCAPE."])
        #expect(problems { $0.maxFileSizeMB = 4 } == ["MAXFILESIZE is from 5 MB to 6,200 MB."])
        #expect(problems { $0.encryption = .kmsKey(" ") } == ["Give the AWS KMS key’s ID or ARN."])
        #expect(problems { $0.fileExtension = ".csv" } == ["Give the files’ extension without a dot or a slash: csv, csv.gz."])
        #expect(problems { $0.destination = "my-bucket/out" }.first?.hasPrefix("Give the Amazon S3 path the files go to") == true)
    }

    // MARK: After the run

    @Test("After a COPY, the same connection is asked how many rows went in; a COPY that failed on its data lists the rows it couldn't load")
    func copyOutcomes() async throws {
        let loaded = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            sql == RedshiftS3Runs.lastCopyCountSQL ? Scripted.resultSet(["pg_last_copy_count"], [["1204"]]) : [Scripted.affected(0)]
        }
        let outcome = try await RedshiftS3Runs.copy("COPY …", allowsErrors: false, deployment: .provisioned, on: loaded)
        #expect(outcome == RedshiftS3Outcome(rows: 1204))
        #expect(RedshiftS3Runs.copySummary(outcome, table: Self.table, noLoad: false) == "Amazon Redshift loaded 1,204 rows into public.events.")

        let failed = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            switch sql {
            case RedshiftS3Runs.stlLoadErrorsSQL:
                return Scripted.resultSet(["filename", "line_number", "colname", "type", "position", "err_code", "err_reason", "raw_line", "raw_field_value"],
                                          [["s3://my-bucket/in/part-0", "3", "id", "int8", "0", "1207", "Invalid digit, Value 'x', Pos 0, Type: Long", "x,hello", "x"]])
            case RedshiftS3Runs.lastCopyCountSQL:
                Issue.record("A failed COPY's count isn't asked.")
                return []
            default:
                return [.message(Scripted.error("Load into table 'events' failed. Check 'stl_load_errors' system table for details."))]
            }
        }
        let refused = try await RedshiftS3Runs.copy("COPY …", allowsErrors: false, deployment: .provisioned, on: failed)
        #expect(refused.failure == "Load into table 'events' failed. Check 'stl_load_errors' system table for details." && refused.rows == 0)
        #expect(refused.loadErrors == [RedshiftLoadError(file: "s3://my-bucket/in/part-0", line: 3, column: "id", type: "int8", position: 0, code: 1207,
                                                         message: "Invalid digit, Value 'x', Pos 0, Type: Long", rawLine: "x,hello", rawValue: "x")])
        #expect(RedshiftS3Runs.copySummary(refused, table: Self.table, noLoad: false) == "Amazon Redshift loaded nothing into public.events: the rows it couldn’t load are below.")
    }

    @Test("Serverless's load errors come from SYS_LOAD_ERROR_DETAIL, and a COPY with MAXERROR that ran is asked for the rows it left out")
    func serverlessLoadErrors() async throws {
        let sent = LockedValue<[String]>([])
        let connection = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            sent.withLock { $0.append(sql) }
            switch sql {
            case RedshiftS3Runs.lastCopyCountSQL: return Scripted.resultSet(["pg_last_copy_count"], [["9"]])
            case RedshiftS3Runs.sysLoadErrorsSQL:
                return Scripted.resultSet(["file_name", "line_number", "column_name", "column_type", "position", "error_code", "error_message"],
                                          [["s3://my-bucket/in/part-1", "12", "note", "varchar(5)", "4", "1204", "String length exceeds DDL length"]])
            default: return [Scripted.affected(0)]
            }
        }
        let outcome = try await RedshiftS3Runs.copy("COPY …", allowsErrors: true, deployment: .serverless, on: connection)
        #expect(sent.value == ["COPY …", RedshiftS3Runs.lastCopyCountSQL, RedshiftS3Runs.sysLoadErrorsSQL])
        #expect(outcome.rows == 9 && outcome.loadErrors.first?.message == "String length exceeds DDL length" && outcome.loadErrors.first?.rawLine == nil)
        #expect(RedshiftS3Runs.copySummary(outcome, table: Self.table, noLoad: false)
            == "Amazon Redshift loaded 9 rows into public.events. It left out 1 row it couldn’t load, as MAXERROR allows: they’re below.")
        #expect(RedshiftS3Runs.sysLoadErrorsSQL.contains("session_id = pg_backend_pid()") && RedshiftS3Runs.stlLoadErrorsSQL.contains("query = pg_last_copy_id()"))
    }

    @Test("After an UNLOAD, the same connection is asked how many rows it wrote; a refusal is Redshift's own words")
    func unloadOutcomes() async throws {
        let written = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            sql == RedshiftS3Runs.lastUnloadCountSQL ? Scripted.resultSet(["pg_last_unload_count"], [["1"]]) : [Scripted.affected(0)]
        }
        let outcome = try await RedshiftS3Runs.unload("UNLOAD …", on: written)
        #expect(RedshiftS3Runs.unloadSummary(outcome, destination: "s3://my-bucket/out/") == "Amazon Redshift wrote 1 row to s3://my-bucket/out/.")
        let refusing = ScriptedRelationalConnection(database: "dev") { _, _, _ in
            [.message(Scripted.error("Specified unload destination on S3 is not empty. Consider using a different bucket / prefix, manually removing the target files in S3, or using the ALLOWOVERWRITE option."))]
        }
        let refused = try await RedshiftS3Runs.unload("UNLOAD …", on: refusing)
        #expect(refused.failure?.hasPrefix("Specified unload destination on S3 is not empty.") == true && refused.rows == nil)
        #expect(RedshiftS3Runs.unloadSummary(refused, destination: "s3://my-bucket/out/") == "Amazon Redshift wrote nothing to s3://my-bucket/out/.")
    }
}
