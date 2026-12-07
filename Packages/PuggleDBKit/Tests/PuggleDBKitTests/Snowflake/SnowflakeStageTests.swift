import Foundation
import Testing
@testable import PuggleDBKit

/// Stages: where a stage's files are as SQL names them, LIST's results as folders and files, REMOVE and a directory
/// table's refresh, and the CREATE and ALTER STAGE a stage's form makes.
@Suite("Snowflake stages")
struct SnowflakeStageTests {
    typealias Server = SnowflakeScriptedServer

    static let raw = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW")
    static let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")

    @Test("A stage's locations as SQL writes them: the user's, a table's and a named one, quoted only when a path needs it")
    func locations() {
        #expect(SnowflakeStageLocation(.user).sql == "@~")
        #expect(SnowflakeStageLocation(.user, path: "/staged//a.csv").sql == "@~/staged/a.csv")
        #expect(SnowflakeStageLocation(.table(Self.orders), path: "2024/").sql == "@SHOP.PUBLIC.%ORDERS/2024/")
        #expect(SnowflakeStageLocation(.table(RelationalObjectRef(database: "", schema: "", name: "order lines"))).sql == #"@%"order lines""#)
        #expect(SnowflakeStageLocation.named(Self.raw).at("2024/01/orders.csv.gz").sql == "@SHOP.PUBLIC.RAW/2024/01/orders.csv.gz")
        #expect(SnowflakeStageLocation.named(RelationalObjectRef(database: "SHOP", schema: "my schema", name: "raw")).sql == #"@SHOP."my schema"."raw""#)
        #expect(SnowflakeStageLocation.named(Self.raw).at("my files/it's.csv").sql == #"'@SHOP.PUBLIC.RAW/my files/it''s.csv'"#)
        #expect(SnowflakeStageLocation.named(Self.raw).at("date=2024-01-01/").sql == "'@SHOP.PUBLIC.RAW/date=2024-01-01/'")
        #expect(SnowflakeStageLocation(.table(Self.orders)).displayName == "@%ORDERS" && SnowflakeStageLocation.named(Self.raw).at("a/").displayName == "@RAW/a/")
    }

    @Test("Paths in a stage: folders end with a slash, each has its parent, and the chain runs from the top")
    func paths() {
        let file = SnowflakeStageLocation.named(Self.raw).at("2024/01/orders.csv")
        #expect(!file.isFolder && file.name == "orders.csv" && file.parent?.path == "2024/01/")
        #expect(file.folderChain.map(\.path) == ["", "2024/", "2024/01/"])
        #expect(SnowflakeStageLocation.named(Self.raw).at("2024/").appending("01", isFolder: true).path == "2024/01/")
        #expect(file.appending("other.csv", isFolder: false).path == "2024/01/other.csv")
        #expect(SnowflakeStageLocation.named(Self.raw).parent == nil && SnowflakeStageLocation.named(Self.raw).at("2024/").parent?.path == "")
    }

    @Test("LIST's names become paths in the stage: an internal stage's start with its name, an external one's with its URL")
    func listedPaths() {
        let named = SnowflakeStageLocation.Stage.named(Self.raw)
        #expect(SnowflakeStageFiles.path(ofListed: "raw/2024/a.csv", in: named, url: nil) == "2024/a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "other/a.csv", in: named, url: nil) == "other/a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "s3://bucket/data/2024/a.csv", in: named, url: "s3://bucket/data/") == "2024/a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "s3://bucket/data/a.csv", in: named, url: "s3://bucket/data") == "a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "azure://acct.blob.example/box/in/a.csv", in: named,
                                         url: "azure://ACCT.blob.example/box/in/") == "a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "gcs://other-host/in/b.json", in: named, url: "gcs://bucket/in/") == "b.json")
        #expect(SnowflakeStageFiles.path(ofListed: "staged/a.csv", in: .user, url: nil) == "staged/a.csv")
        #expect(SnowflakeStageFiles.path(ofListed: "a.csv.gz", in: .table(Self.orders), url: nil) == "a.csv.gz")
    }

    @Test("LIST's rows are files with their sizes, hashes and dates; a folder's listing groups what's under it")
    func listing() throws {
        let columns = ["name", "size", "md5", "last_modified"]
        let rows: [RelationalRow] = [
            ["raw/2024/01/a.csv", "100", "aa", "Tue, 21 Jan 2025 08:57:06 GMT"], ["raw/2024/02/b.csv", "50", "bb", "Wed, 22 Jan 2025 09:00:00 GMT"],
            ["raw/readme.txt", "7", "cc", "Mon, 06 Jan 2025 00:00:00 GMT"], ["raw/2024/c.csv", "3", nil, nil],
        ]
        let files = SnowflakeStageFiles.files(columns: columns, rows: rows, stage: .named(Self.raw))
        #expect(files.map(\.path) == ["2024/01/a.csv", "2024/02/b.csv", "readme.txt", "2024/c.csv"])
        #expect(files[0].size == 100 && files[0].md5 == "aa" && files[0].listedName == "raw/2024/01/a.csv" && files[3].lastModified == nil)
        let date = try #require(files[0].lastModified)
        #expect(Int(date.timeIntervalSince1970) == 1_737_449_826)

        let top = SnowflakeStageListing(files: files, in: "")
        #expect(top.folders.map(\.path) == ["2024/"] && top.files.map(\.name) == ["readme.txt"])
        #expect(top.folders[0].fileCount == 3 && top.folders[0].size == 153 && top.folders[0].lastModified == files[1].lastModified)
        #expect(top.totalFiles == 4 && top.totalSize == 160)
        let year = SnowflakeStageListing(files: files, in: "2024")
        #expect(year.folder == "2024/" && year.folders.map(\.name) == ["01", "02"] && year.files.map(\.name) == ["c.csv"])
    }

    @Test("LIST takes a pattern; REMOVE takes a folder whole and files by their exact names, a folder's together")
    func listAndRemoveSQL() {
        let top = SnowflakeStageLocation.named(Self.raw)
        #expect(SnowflakeStageFiles.listSQL(top) == "LIST @SHOP.PUBLIC.RAW")
        #expect(SnowflakeStageFiles.listSQL(top.at("2024/"), pattern: #" .*[.]csv\d "#) == #"LIST @SHOP.PUBLIC.RAW/2024/ PATTERN = '.*[.]csv\\d'"#)
        let files = [SnowflakeStageFile(path: "2024/a.csv", listedName: "raw/2024/a.csv", size: 1), SnowflakeStageFile(path: "2024/b(1).csv", listedName: "raw/2024/b(1).csv", size: 1),
                     SnowflakeStageFile(path: "top.csv", listedName: "raw/top.csv", size: 1)]
        #expect(SnowflakeStageFiles.removeStatements(files: files, folders: ["old"], in: .named(Self.raw)) == [
            "REMOVE @SHOP.PUBLIC.RAW/old/",
            "REMOVE @SHOP.PUBLIC.RAW PATTERN = '^(raw/top[.]csv)$'",
            "REMOVE @SHOP.PUBLIC.RAW/2024/ PATTERN = '^(raw/2024/a[.]csv|raw/2024/b[(]1[)][.]csv)$'",
        ])
        #expect(SnowflakeStageFiles.regexEscaped(#"a^b]c\d"#) == #"a\^b\]c\\d"#)
        #expect(SnowflakeStageFiles.removedCount(columns: ["name", "result"], rows: [["a", "removed"], ["b", "not found"]]) == 1)
    }

    @Test("A directory table's refresh names the folder, and says what it found")
    func directoryRefresh() {
        #expect(SnowflakeStageFiles.refreshSQL(Self.raw) == "ALTER STAGE SHOP.PUBLIC.RAW REFRESH")
        #expect(SnowflakeStageFiles.refreshSQL(Self.raw, subpath: "/2024/") == "ALTER STAGE SHOP.PUBLIC.RAW REFRESH SUBPATH = '2024/'")
        let columns = ["file", "status", "description"]
        #expect(SnowflakeStageFiles.refreshSummary(columns: columns, rows: [["a", "REGISTERED_NEW", ""], ["b", "REGISTERED_NEW", ""], ["c", "UNREGISTERED", ""]])
                == "2 files added and 1 removed.")
        #expect(SnowflakeStageFiles.refreshSummary(columns: columns, rows: [["a", "REGISTERED_UPDATE", ""]]) == "1 file updated.")
        #expect(SnowflakeStageFiles.refreshSummary(columns: columns, rows: []) == "The directory table already listed every file.")
    }

    @Test("SHOW STAGES' rows and DESCRIBE STAGE's properties, grouped as DESCRIBE groups them")
    func describedStages() {
        let info = SnowflakeStageInfo(SnowflakeShowRow(["name": "EXPORTS", "type": "EXTERNAL", "url": "s3://bucket/out/", "cloud": "AWS",
                                                        "storage_integration": "OUT_INT", "directory_enabled": "Y", "comment": "c"]),
                                      database: "SHOP", schema: "PUBLIC")
        #expect(info.isExternal && info.url == "s3://bucket/out/" && info.storageIntegration == "OUT_INT" && info.hasDirectoryTable && info.kindName == "External")
        #expect(SnowflakeStageInfo(explorerValues: ["name": "TMP", "type": "INTERNAL TEMPORARY"], ref: Self.raw).kindName == "Temporary internal")
        let properties = SnowflakeStages.properties(columns: ["parent_property", "property", "property_type", "property_value", "property_default"], rows: [
            ["STAGE_FILE_FORMAT", "FIELD_DELIMITER", "String", "|", ","], ["STAGE_FILE_FORMAT", "NULL_IF", "List", #"[\\N, NULL]"#, #"[\\N]"#],
            ["STAGE_COPY_OPTIONS", "ON_ERROR", "String", "CONTINUE", "ABORT_STATEMENT"], ["DIRECTORY", "ENABLE", "Boolean", "true", "false"],
        ])
        #expect(properties.map(\.id) == ["STAGE_FILE_FORMAT.FIELD_DELIMITER", "STAGE_FILE_FORMAT.NULL_IF", "STAGE_COPY_OPTIONS.ON_ERROR", "DIRECTORY.ENABLE"])
        #expect(properties[1].listItems == [#"\\N"#, "NULL"] && !properties[0].isDefault)
        #expect(SnowflakeStageProperty.groupTitle("STAGE_COPY_OPTIONS") == "Copy options" && SnowflakeStageProperty.groupTitle("DIRECTORY") == "Directory table")
    }

    @Test("CREATE STAGE for an internal stage with a directory table, its own CSV options and copy options")
    func createInternal() {
        var draft = SnowflakeStageDraft(ref: Self.raw)
        draft.encryptionType = "SNOWFLAKE_SSE"
        draft.directoryEnabled = true
        draft.fileFormat = .inline(SnowflakeFileFormatSettings(type: .csv, values: ["FIELD_DELIMITER": "|", "SKIP_HEADER": "1", "NULL_IF": #"\\N, NULL"#]))
        draft.copyOptions = ["ON_ERROR": "skip_file_10%", "PURGE": "true", "FORCE": "false"]
        draft.comment = "Raw drops"
        #expect(draft.problem() == nil)
        #expect(draft.createSQL == """
            CREATE STAGE SHOP.PUBLIC.RAW
              ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')
              DIRECTORY = (ENABLE = TRUE)
              FILE_FORMAT = (TYPE = CSV FIELD_DELIMITER = '|' SKIP_HEADER = 1 NULL_IF = ('\\\\N', 'NULL'))
              COPY_OPTIONS = (ON_ERROR = 'SKIP_FILE_10%' PURGE = TRUE)
              COMMENT = 'Raw drops'
            """)
    }

    @Test("CREATE STAGE for external stages: a URL with an integration or credentials, encryption with its key, a named file format")
    func createExternal() {
        var draft = SnowflakeStageDraft(ref: Self.raw, isExternal: true)
        draft.url = " s3://bucket/in/ "
        draft.storageIntegration = "in_int"
        draft.encryptionType = "AWS_SSE_KMS"
        draft.encryptionKey = "key-1"
        draft.directoryEnabled = true
        draft.directoryAutoRefresh = true
        draft.fileFormat = .named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT"))
        #expect(draft.problem() == nil && draft.storage == .s3)
        #expect(draft.createSQL == """
            CREATE STAGE SHOP.PUBLIC.RAW
              URL = 's3://bucket/in/'
              STORAGE_INTEGRATION = "in_int"
              ENCRYPTION = (TYPE = 'AWS_SSE_KMS' KMS_KEY_ID = 'key-1')
              DIRECTORY = (ENABLE = TRUE AUTO_REFRESH = TRUE)
              FILE_FORMAT = (FORMAT_NAME = 'SHOP.PUBLIC.CSV_FORMAT')
            """)
        var keyed = SnowflakeStageDraft(ref: Self.raw, isExternal: true)
        keyed.url = "azure://acct.blob.example/box/"
        keyed.credentials = ["AZURE_SAS_TOKEN": "?sv=it's", "AWS_KEY_ID": "ignored"]
        keyed.encryptionType = "AZURE_CSE"
        #expect(keyed.problem() == "AZURE_CSE encryption needs the master key the files are encrypted with.")
        keyed.encryptionKey = "k"
        #expect(keyed.createSQL.contains("CREDENTIALS = (AZURE_SAS_TOKEN = '?sv=it''s')") && keyed.createSQL.contains("ENCRYPTION = (TYPE = 'AZURE_CSE' MASTER_KEY = 'k')"))
        #expect(keyed.redacted(keyed.createSQL).contains("CREDENTIALS = (AZURE_SAS_TOKEN = '••••••••')")
                && keyed.redacted(keyed.createSQL).contains("MASTER_KEY = '••••••••'") && !keyed.redacted(keyed.createSQL).contains("it''s"))
        var gcs = SnowflakeStageDraft(ref: Self.raw, isExternal: true)
        gcs.url = "gcs://bucket/"
        #expect(gcs.problem() == "A gcs:// stage reaches its files through a storage integration: name one.")
        gcs.url = "ftp://x/"
        #expect(gcs.problem() == "The URL starts with s3://, azure:// or gcs://.")
        #expect(SnowflakeStageDraft(ref: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: " ")).problem() == "Type a name for the stage.")
    }

    @Test("A stage read back from SHOW and DESCRIBE, changed: one ALTER STAGE … SET with what changed, the directory table, then the rename")
    func alterStage() {
        let info = SnowflakeStageInfo(ref: Self.raw, isExternal: true, url: "s3://bucket/in/", storageIntegration: "IN_INT", comment: "old")
        let properties = [
            SnowflakeStageProperty(group: "STAGE_FILE_FORMAT", name: "TYPE", value: "CSV", defaultValue: "CSV"),
            SnowflakeStageProperty(group: "STAGE_FILE_FORMAT", name: "FIELD_DELIMITER", value: "|", defaultValue: ","),
            SnowflakeStageProperty(group: "STAGE_FILE_FORMAT", name: "SKIP_HEADER", value: "1", defaultValue: "0"),
            SnowflakeStageProperty(group: "STAGE_COPY_OPTIONS", name: "ON_ERROR", value: "CONTINUE", defaultValue: "ABORT_STATEMENT"),
            SnowflakeStageProperty(group: "STAGE_COPY_OPTIONS", name: "PURGE", type: "Boolean", value: "false", defaultValue: "false"),
            SnowflakeStageProperty(group: "DIRECTORY", name: "ENABLE", type: "Boolean", value: "false", defaultValue: "false"),
        ]
        let original = SnowflakeStageDraft(info: info, properties: properties)
        #expect(original.url == "s3://bucket/in/" && original.storageIntegration == "IN_INT" && original.copyOptions["ON_ERROR"] == "CONTINUE")
        guard case .inline(let settings) = original.fileFormat else {
            Issue.record("the stage's own CSV options")
            return
        }
        #expect(settings.values["FIELD_DELIMITER"] == "|" && settings.values["SKIP_HEADER"] == "1")
        #expect(original.alterStatements(from: original).isEmpty)

        var changed = original
        changed.copyOptions["PURGE"] = "true"
        changed.comment = ""
        changed.directoryEnabled = true
        changed.ref.name = "RAW_FILES"
        if case .inline(var settings) = changed.fileFormat {
            settings.values["SKIP_HEADER"] = "2"
            changed.fileFormat = .inline(settings)
        }
        #expect(changed.alterStatements(from: original) == [
            "ALTER STAGE SHOP.PUBLIC.RAW SET FILE_FORMAT = (TYPE = CSV FIELD_DELIMITER = '|' SKIP_HEADER = 2) COPY_OPTIONS = (ON_ERROR = CONTINUE PURGE = TRUE) COMMENT = ''",
            "ALTER STAGE SHOP.PUBLIC.RAW SET DIRECTORY = (ENABLE = TRUE)",
            "ALTER STAGE SHOP.PUBLIC.RAW RENAME TO SHOP.PUBLIC.RAW_FILES",
        ])
        var moved = original
        moved.url = "s3://bucket/in2/"
        moved.credentials = ["AWS_ROLE": "arn:role"]
        moved.storageIntegration = ""
        moved.fileFormat = .named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "my format"))
        #expect(moved.alterStatements(from: original) == [
            #"ALTER STAGE SHOP.PUBLIC.RAW SET URL = 's3://bucket/in2/' CREDENTIALS = (AWS_ROLE = 'arn:role') FILE_FORMAT = (FORMAT_NAME = 'SHOP.PUBLIC."my format"')"#,
        ])
    }

    @Test("A stage whose file format is a named one reads it back as that format")
    func namedFormatReadBack() {
        let properties = [SnowflakeStageProperty(group: "STAGE_FILE_FORMAT", name: "FORMAT_NAME", value: #"SHOP.PUBLIC."my format""#, defaultValue: "")]
        let draft = SnowflakeStageDraft(info: SnowflakeStageInfo(ref: Self.raw), properties: properties)
        #expect(draft.fileFormat == .named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "my format")))
        #expect(SnowflakeStageDraft.objectRef("CSV_FORMAT", database: "SHOP", schema: "PUBLIC") == RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT"))
    }

    @Test("The stage browser's reads: SHOW STAGES for the stage's URL, then LIST, with no warehouse in the session")
    func scriptedList() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("USE DATABASE ") {
                return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4310,
                                   extra: ["finalDatabaseName": "SHOP"])
            }
            if sql.hasPrefix("SHOW STAGES") {
                return Server.rows(["created_on", "name", "database_name", "schema_name", "url", "type", "directory_enabled"].map { Server.column($0, "text") },
                                   [["2025-01-01", "EXPORTS", "SHOP", "PUBLIC", "s3://bucket/out/", "EXTERNAL", "N"]], type: 0x4000)
            }
            if sql.hasPrefix("LIST") {
                return Server.rows([Server.column("name", "text"), Server.column("size", "fixed", precision: 38, scale: 0), Server.column("md5", "text"),
                                    Server.column("last_modified", "text")],
                                   [["s3://bucket/out/2024/a.csv", "10", "e1", "Tue, 21 Jan 2025 08:57:06 GMT"], ["s3://bucket/out/b.csv", "5", "e2", nil]],
                                   type: 0x4000)
            }
            return Server.failure("002003", "SQL compilation error: unexpected statement")
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let ref = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "EXPORTS")
        let info = try #require(try await SnowflakeStages.info(ref, session: session))
        #expect(info.isExternal && info.url == "s3://bucket/out/")
        let (files, isPartial) = try await SnowflakeStageFiles.list(.named(ref), url: info.url, pattern: ".*[.]csv", session: session, database: "SHOP")
        #expect(files.map(\.path) == ["2024/a.csv", "b.csv"] && !isPartial)
        #expect(server.statements.filter { !$0.hasPrefix("USE ") } == ["SHOW STAGES LIKE 'EXPORTS' IN SCHEMA SHOP.PUBLIC", "LIST @SHOP.PUBLIC.EXPORTS PATTERN = '.*[.]csv'"])
        await session.disconnect()
    }
}
