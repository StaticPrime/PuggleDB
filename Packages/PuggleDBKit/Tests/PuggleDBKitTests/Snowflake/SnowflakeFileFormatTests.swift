import Foundation
import Testing
@testable import PuggleDBKit

/// File formats: each type's options and the values they take, as SQL writes them; CREATE and ALTER FILE FORMAT; and a
/// format read back from DESCRIBE FILE FORMAT.
@Suite("Snowflake file formats")
struct SnowflakeFileFormatTests {
    static let format = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT")

    @Test("Each type has its own options, COMPRESSION's words differing by type")
    func optionsByType() {
        #expect(SnowflakeFileFormatType.allCases.map(\.rawValue) == ["CSV", "JSON", "AVRO", "ORC", "PARQUET", "XML"])
        #expect(SnowflakeFileFormatType.csv.options.map(\.name).prefix(4) == ["COMPRESSION", "FIELD_DELIMITER", "RECORD_DELIMITER", "SKIP_HEADER"])
        #expect(SnowflakeFileFormatType.json.options.contains { $0.name == "STRIP_OUTER_ARRAY" } && !SnowflakeFileFormatType.json.options.contains { $0.name == "SKIP_HEADER" })
        #expect(SnowflakeFileFormatType.orc.options.map(\.name) == ["NULL_IF", "TRIM_SPACE", "REPLACE_INVALID_CHARACTERS"])
        #expect(SnowflakeFileFormatOption.named("compression", of: .parquet)?.sql("snappy") == "SNAPPY")
        #expect(SnowflakeFileFormatOption.named("compression", of: .parquet)?.sql("BZ2") == nil)
        #expect(SnowflakeFileFormatOption.named("COMPRESSION", of: .orc) == nil)
        for type in SnowflakeFileFormatType.allCases { #expect(Set(type.options.map(\.name)).count == type.options.count, "\(type)") }
        #expect(SnowflakeFileFormatType(name: "'parquet'") == .parquet && SnowflakeFileFormatType(name: "CUSTOM") == nil)
        #expect(SnowflakeFileFormatType.csv.canUnload && !SnowflakeFileFormatType.avro.canUnload)
    }

    @Test("Values as SQL writes them: words bare, text in quotes with its escapes kept, lists in parentheses; a wrong one says why")
    func values() throws {
        let delimiter = try #require(SnowflakeFileFormatOption.named("FIELD_DELIMITER", of: .csv))
        #expect(delimiter.sql("|") == "'|'" && delimiter.sql("none") == "NONE" && delimiter.sql(#"\t"#) == #"'\t'"#)
        #expect(SnowflakeFileFormatOption.quoted("it's") == #"'it\'s'"# && SnowflakeFileFormatOption.quoted(#"it\'s"#) == #"'it\'s'"#)
        #expect(SnowflakeFileFormatOption.quoted(#"\"#) == #"'\\'"# && SnowflakeFileFormatOption.quoted(#"\\"#) == #"'\\'"#)
        let nulls = try #require(SnowflakeFileFormatOption.named("NULL_IF", of: .csv))
        #expect(nulls.sql(#"\\N, NULL"#) == #"('\\N', 'NULL')"# && nulls.sql("") == "()" && nulls.defaultValue == #"[\\N]"#)
        #expect(SnowflakeFileFormatOption.named("NULL_IF", of: .json)?.defaultValue == "[]")
        let header = try #require(SnowflakeFileFormatOption.named("SKIP_HEADER", of: .csv))
        #expect(header.sql(" 2 ") == "2" && header.sql("two") == nil && header.problem("two") == "SKIP_HEADER is a whole number.")
        let binary = try #require(SnowflakeFileFormatOption.named("BINARY_FORMAT", of: .csv))
        #expect(binary.problem("octal") == "BINARY_FORMAT is one of HEX, BASE64, UTF8." && binary.problem("base64") == nil)
        #expect(SnowflakeFileFormatOption.named("TRIM_SPACE", of: .csv)?.sql("True") == "TRUE")
        #expect(SnowflakeFileFormatOption.named("DATE_FORMAT", of: .csv)?.sql("auto") == "AUTO")
    }

    @Test("Settings write the type, then only the options away from their defaults")
    func settings() {
        var settings = SnowflakeFileFormatSettings(type: .csv, values: ["FIELD_DELIMITER": ",", "SKIP_HEADER": "1", "TRIM_SPACE": "TRUE", "NULL_IF": #"\\N"#,
                                                                         "STRIP_OUTER_ARRAY": "true"])
        #expect(settings.sql == "TYPE = CSV SKIP_HEADER = 1 TRIM_SPACE = TRUE")
        #expect(settings.problem == nil)
        settings.values["SKIP_HEADER"] = "x"
        #expect(settings.problem == "SKIP_HEADER is a whole number.")
        #expect(SnowflakeFileFormatSettings(type: .json, values: ["STRIP_OUTER_ARRAY": "true"]).sql == "TYPE = JSON STRIP_OUTER_ARRAY = TRUE")
        #expect(SnowflakeFileFormatChoice.inline(SnowflakeFileFormatSettings(type: .parquet)).clause == "FILE_FORMAT = (TYPE = PARQUET)")
        #expect(SnowflakeFileFormatChoice.named(Self.format).clause == "FILE_FORMAT = (FORMAT_NAME = 'SHOP.PUBLIC.CSV_FORMAT')")
        #expect(SnowflakeFileFormatChoice.stageDefault.clause == nil)
    }

    @Test("CREATE FILE FORMAT writes each option set on a line of its own")
    func create() {
        var draft = SnowflakeFileFormatDraft(ref: Self.format, settings: SnowflakeFileFormatSettings(type: .csv, values: [
            "FIELD_DELIMITER": "|", "SKIP_HEADER": "1", "FIELD_OPTIONALLY_ENCLOSED_BY": "\"", "NULL_IF": #"\\N, NULL, "#, "RECORD_DELIMITER": #"\n"#,
        ]), comment: "Pipes")
        #expect(draft.problem == nil)
        #expect(draft.createSQL == #"""
            CREATE FILE FORMAT SHOP.PUBLIC.CSV_FORMAT
              TYPE = CSV
              FIELD_DELIMITER = '|'
              SKIP_HEADER = 1
              FIELD_OPTIONALLY_ENCLOSED_BY = '"'
              NULL_IF = ('\\N', 'NULL')
              COMMENT = 'Pipes'
            """#)
        draft.isTemporary = true
        draft.settings = SnowflakeFileFormatSettings(type: .json, values: ["STRIP_OUTER_ARRAY": "true", "COMPRESSION": "GZIP"])
        draft.comment = ""
        #expect(draft.createSQL == "CREATE TEMPORARY FILE FORMAT SHOP.PUBLIC.CSV_FORMAT\n  TYPE = JSON\n  COMPRESSION = GZIP\n  STRIP_OUTER_ARRAY = TRUE")
        draft.ref.name = ""
        #expect(draft.problem == "Type a name for the file format.")
    }

    @Test("A format read back from DESCRIBE FILE FORMAT, changed: one ALTER … SET with what changed, then the rename; never its type")
    func alter() {
        let properties = SnowflakeStages.properties(columns: ["property", "property_type", "property_value", "property_default"], rows: [
            ["TYPE", "String", "CSV", "CSV"], ["RECORD_DELIMITER", "String", #"\n"#, #"\n"#], ["FIELD_DELIMITER", "String", "|", ","],
            ["SKIP_HEADER", "Integer", "1", "0"], ["NULL_IF", "List", #"[\\N]"#, #"[\\N]"#], ["TRIM_SPACE", "Boolean", "false", "false"],
        ])
        let original = SnowflakeFileFormatDraft(ref: Self.format, properties: properties, comment: "old")
        #expect(original.settings.type == .csv && original.settings.values["FIELD_DELIMITER"] == "|" && original.settings.values["NULL_IF"] == #"\\N"#)
        #expect(original.alterStatements(from: original) == [])
        var changed = original
        changed.settings.values["SKIP_HEADER"] = "0"
        changed.settings.values["TRIM_SPACE"] = "true"
        changed.settings.values["NULL_IF"] = #"\\N, NULL"#
        changed.comment = "new"
        changed.ref.name = "PIPES"
        #expect(changed.alterStatements(from: original) == [
            #"ALTER FILE FORMAT SHOP.PUBLIC.CSV_FORMAT SET SKIP_HEADER = 0 NULL_IF = ('\\N', 'NULL') TRIM_SPACE = TRUE COMMENT = 'new'"#,
            "ALTER FILE FORMAT SHOP.PUBLIC.CSV_FORMAT RENAME TO SHOP.PUBLIC.PIPES",
        ])
        var retyped = original
        retyped.settings.type = .json
        #expect(retyped.alterStatements(from: original) == nil)
        #expect(SnowflakeFileFormats.describeSQL(Self.format) == "DESCRIBE FILE FORMAT SHOP.PUBLIC.CSV_FORMAT")
        #expect(SnowflakeFileFormats.dropSQL(Self.format) == "DROP FILE FORMAT SHOP.PUBLIC.CSV_FORMAT")
    }

    @Test("SHOW FILE FORMATS' rows, a type PuggleDB doesn't know kept by name")
    func shown() {
        let info = SnowflakeFileFormatInfo(SnowflakeShowRow(["name": "MY_FF", "type": "PARQUET", "owner": "SYSADMIN", "comment": "x"]), database: "SHOP",
                                           schema: "PUBLIC")
        #expect(info.type == .parquet && info.ref == RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "MY_FF") && info.comment == "x")
        #expect(SnowflakeFileFormatInfo(ref: Self.format, typeName: "CUSTOM").type == nil)
    }
}
